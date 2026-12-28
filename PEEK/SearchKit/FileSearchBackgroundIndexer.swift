import Foundation
import Darwin
import OSLog
import UniformTypeIdentifiers

/// `UserDefaults` is process-safe, but is not annotated Sendable in the macOS
/// 13 SDK. Keep every access behind one locked, explicitly Sendable adapter so
/// coordinator and indexer actors never transfer the raw instance.
final class FileSearchIndexDefaultsStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func double(forKey key: String) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return defaults.double(forKey: key)
    }

    func set(_ value: Double, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        defaults.set(value, forKey: key)
    }

    func numericValues(forKey key: String) -> [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = defaults.dictionary(forKey: key) else { return [:] }
        return stored.reduce(into: [:]) { result, element in
            if let timestamp = element.value as? NSNumber {
                result[element.key] = timestamp.doubleValue
            }
        }
    }

    func setNumericValues(
        _ values: [String: Double],
        forKey key: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        defaults.set(values, forKey: key)
    }
}

/// macOS attributes disk I/O to the process, not exclusively to SQLite.
/// Sample only while an index task is active. No idle timer or per-file writes.
struct FileSearchWriteMeter {
    static let warningBytes: UInt64 = 1 << 30
    private static let key = "fileSearch.dailyIndexWrites.v1"
    private var previous: UInt64?
    private var lastSample: TimeInterval = 0
    private(set) var runBytes: UInt64 = 0

    static func processBytes() -> UInt64? {
        var info = rusage_info_v2()
        let code = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
            }
        }
        return code == 0 ? info.ri_diskio_byteswritten : nil
    }

    private static func day(_ date: Date) -> String {
        String(Int64(Calendar.current.startOfDay(for: date).timeIntervalSince1970))
    }

    static func bytes(in defaults: FileSearchIndexDefaultsStore, on date: Date = Date()) -> UInt64 {
        let stored = defaults.numericValues(forKey: key)
        return UInt64(exactly: stored[day(date)] ?? 0) ?? 0
    }

    mutating func begin(bytes: UInt64? = processBytes(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        previous = bytes
        lastSample = uptime
        runBytes = 0
    }

    mutating func sample(_ defaults: FileSearchIndexDefaultsStore?, final: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard final || now - lastSample >= 60 else { return }
        lastSample = now
        if let bytes = Self.processBytes(), record(bytes, in: defaults, date: Date()) {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.shawnshoper.peek", category: "FileSearchIndexer")
                .warning("Daily process writes during indexing reached 1 GiB")
        }
    }

    @discardableResult
    mutating func record(_ bytes: UInt64, in defaults: FileSearchIndexDefaultsStore?, date: Date) -> Bool {
        defer { previous = bytes }
        guard let previous, bytes > previous else { return false }
        let delta = bytes - previous
        runBytes &+= delta
        guard let defaults else { return false }
        let old = Self.bytes(in: defaults, on: date)
        let total = old + delta
        defaults.setNumericValues([Self.day(date): Double(total)], forKey: Self.key)
        return old < Self.warningBytes && total >= Self.warningBytes
    }
}

struct FileSearchApplicationNames: Equatable, Sendable {
    let displayName: String
    let aliases: [String]
}

/// Resolves the name users actually see in Finder/Launchpad for every indexed
/// `.app`. Apple and third-party bundles use a mix of `InfoPlist.loctable`,
/// localized `InfoPlist.strings`, Bundle values and the package name. Preserve
/// Chinese and English variants as aliases so one generic index supports
/// localized names, pinyin, pinyin initials and English fuzzy queries.
enum FileSearchApplicationNameResolver {
    static func resolve(
        url: URL,
        preferredLanguages: [String] = Locale.preferredLanguages,
        fileManager: FileManager = .default
    ) -> FileSearchApplicationNames {
        let packageName = url.deletingPathExtension().lastPathComponent
        let fileManagerName = fileManager.displayName(atPath: url.path)
        let bundle = Bundle(url: url)
        let bundleDisplayName = bundle?.object(
            forInfoDictionaryKey: "CFBundleDisplayName"
        ) as? String
        let bundleName = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String

        let localizedNames = localizedInfoPlistNames(
            bundle: bundle,
            preferredLanguages: preferredLanguages,
            fileManager: fileManager
        )
        let preferredDisplayName = localizedNames.preferred
            ?? nonEmpty(bundleDisplayName)
            ?? nonEmpty(bundleName)
            ?? nonEmpty(fileManagerName)
            ?? packageName

        let localizedAliases = localizedNames.searchAliases.flatMap(chineseScriptVariants)
        let candidates = localizedAliases + [
            fileManagerName,
            packageName,
            bundleDisplayName,
            bundleName
        ].compactMap { $0 }.flatMap(chineseScriptVariants)
        return FileSearchApplicationNames(
            displayName: preferredDisplayName,
            aliases: FileSearchMatcher.uniqueAliases(
                candidates,
                excluding: preferredDisplayName
            )
        )
    }

    private static func localizedInfoPlistNames(
        bundle: Bundle?,
        preferredLanguages: [String],
        fileManager: FileManager
    ) -> (preferred: String?, searchAliases: [String]) {
        guard let resourceURL = bundle?.resourceURL else { return (nil, []) }
        var localizedNames: [String: String] = [:]

        let tableURL = resourceURL.appendingPathComponent("InfoPlist.loctable")
        if let root = propertyListDictionary(at: tableURL) {
            for (localization, rawValues) in root {
                guard localization != "LocProvenance",
                      localization != "none",
                      isSearchLocalization(
                        localization,
                        preferredLanguages: preferredLanguages
                      ),
                      let values = rawValues as? [String: Any],
                      let name = localizedName(in: values) else { continue }
                localizedNames[localization] = name
            }
        }

        // Some third-party apps use the older localized strings layout rather
        // than InfoPlist.loctable. Read only current/Chinese/English resources
        // to avoid indexing dozens of unrelated translations per app.
        let rootStringsURL = resourceURL.appendingPathComponent("InfoPlist.strings")
        if let values = propertyListStringDictionary(at: rootStringsURL),
           let name = localizedName(in: values) {
            localizedNames["none"] = name
        }
        let resourceChildren = (try? fileManager.contentsOfDirectory(
            at: resourceURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for localizationDirectory in resourceChildren where
            localizationDirectory.pathExtension.caseInsensitiveCompare("lproj") == .orderedSame
        {
            let localization = localizationDirectory.deletingPathExtension().lastPathComponent
            guard isSearchLocalization(
                localization,
                preferredLanguages: preferredLanguages
            ) else { continue }
            let stringsURL = localizationDirectory.appendingPathComponent("InfoPlist.strings")
            guard let values = propertyListStringDictionary(at: stringsURL),
                  let name = localizedName(in: values) else { continue }
            localizedNames[localization] = name
        }

        let localizations = localizedNames.keys.filter { $0 != "none" }
        let preferredLocalization = Bundle.preferredLocalizations(
            from: Array(localizations),
            forPreferences: preferredLanguages
        ).first
        let preferredName = preferredLocalization.flatMap { localizedNames[$0] }
            ?? localizedNames["none"]
        return (
            preferredName,
            FileSearchMatcher.uniqueAliases(
                [preferredName].compactMap { $0 } + Array(localizedNames.values),
                excluding: ""
            )
        )
    }

    private static func propertyListDictionary(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let dictionary = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any] else { return nil }
        return dictionary
    }

    private static func propertyListStringDictionary(at url: URL) -> [String: Any]? {
        propertyListDictionary(at: url)
    }

    private static func localizedName(in values: [String: Any]) -> String? {
        nonEmpty(values["CFBundleDisplayName"] as? String)
            ?? nonEmpty(values["CFBundleName"] as? String)
    }

    private static func isSearchLocalization(
        _ localization: String,
        preferredLanguages: [String]
    ) -> Bool {
        let normalized = normalizeLocalization(localization)
        if normalized == "base"
            || normalized == "en"
            || normalized.hasPrefix("en-")
            || normalized == "zh"
            || normalized.hasPrefix("zh-") {
            return true
        }
        return preferredLanguages.contains { preference in
            let preferred = normalizeLocalization(preference)
            return normalized == preferred
                || normalized.hasPrefix(preferred + "-")
                || preferred.hasPrefix(normalized + "-")
        }
    }

    private static func normalizeLocalization(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private static func chineseScriptVariants(_ value: String) -> [String] {
        var variants = [value]
        if let simplified = value.applyingTransform(
            StringTransform("Hant-Hans"),
            reverse: false
        ) {
            variants.append(simplified)
        }
        if let traditional = value.applyingTransform(
            StringTransform("Hans-Hant"),
            reverse: false
        ) {
            variants.append(traditional)
        }
        return variants
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

private struct ProtectedEntriesExceedCapacity: Error {}
private struct InaccessibleChangeTarget: Error {}

private enum FileSearchBackgroundIndexControl: Error {
    case deferred
}

/// A restricted descendant is a local warning, not a failure of its parent.
/// Root-level denial and unexpected I/O failures still abort the generation.
/// Used only by one synchronous FileManager enumeration at a time.
final class FileSearchTraversalIssues {
    private(set) var inaccessiblePaths: Set<String> = []
    private(set) var fatalError: Error?

    init(restoring paths: [String] = []) {
        inaccessiblePaths = Set(paths)
    }

    func continueAfter(_ error: Error, at url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        guard path != rootPath, path.hasPrefix(rootPath == "/" ? "/" : rootPath + "/") else {
            fatalError = error
            return false
        }
        var underlying = error as NSError
        for _ in 0..<8 {
            if (underlying.domain == NSCocoaErrorDomain && underlying.code == CocoaError.fileReadNoPermission.rawValue)
                || (underlying.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(underlying.code)) {
                inaccessiblePaths.insert(path)
                return true
            }
            if (underlying.domain == NSCocoaErrorDomain && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(underlying.code))
                || (underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT)) {
                // A descendant removed during enumeration is not permission
                // loss: allow its old metadata to disappear normally.
                return true
            }
            // A child can disappear, become a link or be evicted by a
            // file provider while its parent is being enumerated. Preserve
            // the committed subtree on ambiguous unavailability, never on
            // explicit device I/O errors or when the root itself is revoked.
            if underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOTDIR) {
                return true
            }
            if let next = underlying.userInfo[NSUnderlyingErrorKey] as? NSError {
                underlying = next
                continue
            }
            // CoreDevice exposes virtual directories that can exist and
            // report metadata but reject enumeration with Cocoa 256/EINVAL.
            // Do not mask invalid arguments on ordinary filesystems.
            let deviceFS = "/Library/Developer/CoreDevice/DeviceFS"
            if underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(EINVAL),
               path.contains(deviceFS + "/") || path.hasSuffix(deviceFS) {
                inaccessiblePaths.insert(path)
                return true
            }
            if (underlying.domain == NSPOSIXErrorDomain &&
                [Int(ELOOP), Int(ENAMETOOLONG), Int(ESTALE)].contains(underlying.code))
                || (underlying.domain == NSCocoaErrorDomain &&
                    [CocoaError.fileReadUnknown.rawValue, CocoaError.fileReadInvalidFileName.rawValue].contains(underlying.code))
                || underlying.domain == "NSFileProviderErrorDomain" {
                inaccessiblePaths.insert(path)
                return true
            }
            break
        }
        fatalError = error
        return false
    }

    // An event target is the top of a partial walk, but it is still a
    // descendant of the authorized root. Only classify filesystem errors
    // here, never errors from staging, SQLite writes or publication.
    static func isInaccessibleChange(_ error: Error, target: URL, owner: URL) -> Bool {
        let issues = FileSearchTraversalIssues()
        return issues.continueAfter(error, at: target, root: owner) && !issues.inaccessiblePaths.isEmpty
    }

    var distinctInaccessiblePaths: [String] {
        inaccessiblePaths.filter { candidate in
            var parent = (candidate as NSString).deletingLastPathComponent
            while parent != "/" && !parent.isEmpty {
                if inaccessiblePaths.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }.sorted()
    }
}

/// Scope the cache to one walk. Always keep per-file names. For a known
/// regular document type, Launch Services can reuse its localized kind.
/// Packages, aliases and unresolved types keep their own labels.
private struct FileSearchTypeLabels {
    private struct Key: Hashable {
        let identifier: String
        let suffix: String
    }

    private var descriptions: [Key: String] = [:]

    mutating func description(for url: URL, values: URLResourceValues, kind: FileSearchItemKind) -> String? {
        func read() -> String? {
            try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription
        }
        guard kind == .file, values.isRegularFile == true, values.isAliasFile == false,
              values.isPackage != true, values.isSymbolicLink != true,
              let type = values.contentType, type.isDeclared, type != .data, type != .item else { return read() }
        let key = Key(identifier: type.identifier, suffix: url.pathExtension)
        if let cached = descriptions[key] { return cached }
        let value = read()
        if descriptions.count < 256, let value { descriptions[key] = value }
        return value
    }
}

private struct FileSearchBackgroundRootScanResult {
    var indexedItems = 0
    var statistics = FileSearchRootCommitStatistics(
        indexedApplications: 0,
        indexedFiles: 0,
        indexedFolders: 0
    )
    var reachedLimit = false
}

struct FileSearchFileSnapshot {
    let kind: FileSearchItemKind
    let size: Int64?
    let created: Date
    let modified: Date
    let accessed: Date
    let changed: Date
    let hiddenFlag: Bool

    init?(url: URL) {
        var info = stat()
        let success = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard success else { return nil }
        let kind: FileSearchItemKind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .folder
        default: return nil
        }
        self.init(kind: kind, size: kind == .file ? info.st_size : nil, flags: info.st_flags,
                  created: info.st_birthtimespec, modified: info.st_mtimespec,
                  changed: info.st_ctimespec, accessed: info.st_atimespec)
    }

    init(kind: FileSearchItemKind, size: Int64?, flags: UInt32, created: timespec,
         modified: timespec, changed: timespec, accessed: timespec) {
        self.kind = kind
        self.size = size
        hiddenFlag = flags & UInt32(UF_HIDDEN) != 0
        // Match CFDate's reference epoch before adding nanoseconds. Adding
        // to Unix seconds first rounds some timestamps a second time.
        func date(_ stamp: timespec) -> Date {
            Date(timeIntervalSinceReferenceDate:
                (Double(stamp.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate)
                + Double(stamp.tv_nsec) * 1e-9)
        }
        self.created = date(created)
        self.modified = date(modified)
        self.accessed = date(accessed)
        self.changed = date(changed)
    }

    func matches(_ previous: FileSearchCachedLabels) -> Bool {
        kind == previous.kind && size == previous.size
            && created.timeIntervalSince1970 == previous.created
            && modified.timeIntervalSince1970 == previous.modified
            && changed.timeIntervalSince1970 <= previous.lastScan
    }
}

/// On comparison scans, fetch names and ordinary file metadata in one pass.
/// A mount point describes the underlying directory, not the mounted root.
/// Let the per-path lookup handle it, firmlinks and special files.
struct FileSearchBulkDirectory {
    private static let request: attrlist = {
        var query = attrlist()
        query.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        query.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(
            ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME |
            ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_FLAGS
        )
        query.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        query.fileattr = UInt32(ATTR_FILE_DATALENGTH)
        return query
    }()

    // Reuse one scratch buffer for the walk. Never keep pointers into it.
    private var scratch = [UInt8]()

    /// Returns false if a complete, trusted listing wasn't possible. The
    /// caller must discard partial results and enumerate again via Foundation.
    mutating func read(_ directory: URL, visit: (String, FileSearchFileSnapshot?) -> Void) throws -> Bool {
        try Task.checkCancellation()
        let fd = try directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            // A folder may have become a link since its classification.
            // Never retry a non-following open through a following API.
            if fd < 0, let code = POSIXErrorCode(rawValue: errno), code == .ENOTDIR || code == .ELOOP {
                throw POSIXError(code)
            }
            return fd
        }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        if scratch.isEmpty { scratch = [UInt8](repeating: 0, count: 64 * 1024) }
        var query = Self.request
        return try scratch.withUnsafeMutableBytes { buffer in
            while true {
                try Task.checkCancellation()
                let count = getattrlistbulk(
                    fd, &query, buffer.baseAddress!, buffer.count, UInt64(FSOPT_PACK_INVAL_ATTRS)
                )
                if count <= 0 { return count == 0 }
                var offset = 0
                for index in 0..<count {
                    if index.isMultiple(of: 128) { try Task.checkCancellation() }
                    guard buffer.count - offset >= MemoryLayout<UInt32>.size else { return false }
                    let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length > 0, length <= buffer.count - offset else { return false }
                    let row = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + length)])
                    guard let item = Self.decode(row) else { return false }
                    // Foundation suppresses AppleDouble sidecar files but can
                    // retain directories with the same prefix. Defer to it.
                    guard !item.name.hasPrefix("._") else { return false }
                    visit(item.name, item.snapshot)
                    offset += length
                }
            }
        }
    }

    // Darwin packs the requested fields in attribute order, on 4-byte
    // boundaries even when the field is a 64-bit timespec or off_t.
    static func decode(_ row: UnsafeRawBufferPointer) -> (name: String, snapshot: FileSearchFileSnapshot?)? {
        var offset = MemoryLayout<UInt32>.size
        func take<T>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard size <= row.count - offset else { return nil }
            defer { offset += size }
            return row.loadUnaligned(fromByteOffset: offset, as: type)
        }
        guard let returned = take(attribute_set_t.self), returned.commonattr == request.commonattr,
              take(UInt32.self) == 0 else { return nil }
        let referenceOffset = offset
        guard let reference = take(attrreference_t.self), let type = take(fsobj_type_t.self),
              let created = take(timespec.self), let modified = take(timespec.self),
              let changed = take(timespec.self), let accessed = take(timespec.self),
              let flags = take(UInt32.self) else { return nil }
        let start = referenceOffset + Int(reference.attr_dataoffset)
        let end = start + Int(reference.attr_length)
        guard start >= offset, end <= row.count, end - start > 1, row[end - 1] == 0 else { return nil }
        let bytes = row[start..<(end - 1)]
        guard !bytes.contains(0), !bytes.contains(47),
              let name = String(bytes: bytes, encoding: .utf8), name != ".", name != ".." else { return nil }
        let kind: FileSearchItemKind
        var size: Int64?
        guard flags & UInt32(SF_FIRMLINK | UF_COMPRESSED | SF_DATALESS) == 0 else { return (name, nil) }
        switch type {
        case VREG.rawValue:
            guard returned.fileattr == request.fileattr, let length = take(off_t.self) else { return (name, nil) }
            kind = .file
            size = length
        case VDIR.rawValue:
            guard returned.dirattr == request.dirattr, take(UInt32.self) == 0 else { return (name, nil) }
            kind = .folder
        default:
            return (name, nil)
        }
        guard start >= offset else { return nil }
        let snapshot = FileSearchFileSnapshot(kind: kind, size: size, flags: flags, created: created,
                                              modified: modified, changed: changed, accessed: accessed)
        return (name, snapshot)
    }
}

/// Keep the directory stack and a bounded set of prefetched URLs or snapshots.
/// Binary component order makes a saved position stable across launches.
/// Reopen ancestors from the authorized root, never from a stored absolute URL.
private struct FileSearchDirectoryWalker {
    // A wide directory stores names, without an inline snapshot per sibling.
    private enum Prefetch {
        case resource(URL)
        indirect case snapshot(FileSearchFileSnapshot)
    }

    private struct Child {
        let name: String
        let prefetched: Prefetch?
    }
    struct Entry {
        let url: URL
        let path: String
        let name: String
        var snapshot: FileSearchFileSnapshot?
    }
    private struct Level {
        let directory: URL
        let prefix: String
        var children: [Child]
    }
    private var levels: [Level] = []
    private let checkpoint: FileSearchScanCheckpoint?
    private let keys: [URLResourceKey]
    private var prefetchedCount = 0
    private var bulk = FileSearchBulkDirectory()

    init(checkpoint: FileSearchScanCheckpoint?, keys: Set<URLResourceKey>) {
        self.checkpoint = checkpoint
        self.keys = Array(keys)
    }

    mutating func descend(into entry: Entry, root: URL, issues: FileSearchTraversalIssues) throws {
        let directory = entry.url
        // Cold scans need Foundation's Finder labels. During comparisons
        // use the same global prefetch bound for native attributes and URLs.
        if keys.isEmpty, prefetchedCount < 1_024 {
            var children: [Child] = []
            var room = 1_024 - prefetchedCount
            let complete = try bulk.read(directory) { name, metadata in
                let cached = room > 0 ? metadata.map(Prefetch.snapshot) : nil
                if cached != nil { room -= 1 }
                children.append(Child(name: name, prefetched: cached))
            }
            if complete {
                push(children, entry: entry, hasPrefetch: true)
                return
            }
        }
        // Discard a partial native read. Retain Foundation's fallback and
        // per-child error classification on unsupported or remote volumes.
        if keys.isEmpty, let names = try? FileManager.default.contentsOfDirectory(atPath: entry.path) {
            try Task.checkCancellation()
            push(names.map { component in
                var name = component
                name.makeContiguousUTF8()
                return Child(name: name, prefetched: nil)
            }, entry: entry, hasPrefetch: false)
            return
        }
        // Let Foundation fetch metadata in bulk. Rebuilding URLs from plain
        // filenames discards the prefetched resource values.
        // Retain only a bounded number of URLs with prefetched values in a
        // wide folder. Sort component names, never a tree of absolute paths.
        var failure: Error?
        guard let entries = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsSubdirectoryDescendants],
            errorHandler: { failedURL, error in
                // A prefetch failure can refer to one child, even when
                // enumerating the authorized root. Preserve its identity.
                if failedURL.standardizedFileURL.path != directory.standardizedFileURL.path,
                   issues.continueAfter(error, at: failedURL, root: root) {
                    return true
                }
                failure = error
                return false
            }
        ) else { throw CocoaError(.fileReadNoPermission) }
        var children: [Child] = []
        while let url = entries.nextObject() as? URL {
            if children.count.isMultiple(of: 128) { try Task.checkCancellation() }
            let keep = prefetchedCount + children.count < 1_024
            var name = url.lastPathComponent
            name.makeContiguousUTF8()
            children.append(Child(name: name, prefetched: keep ? .resource(url) : nil))
        }
        if let failure { throw failure }
        push(children, entry: entry, hasPrefetch: true)
    }

    private mutating func push(_ children: consuming [Child], entry: Entry, hasPrefetch: Bool) {
        children.sort { FileSearchPathOrder.compare($1.name, $0.name) < 0 }
        // Use the same spelling as the authorized, standardized root even
        // when Foundation returns a /private/var URL for a /var directory.
        // Children are single components supplied by the enumerator.
        let prefix = entry.path == "/" ? "/" : entry.path + "/"
        if let checkpoint {
            if checkpoint.lastPath.hasPrefix(prefix) {
                let suffix = checkpoint.lastPath.dropFirst(prefix.count)
                let component = suffix.prefix { $0 != "/" }
                let reopen = component.count < suffix.count || checkpoint.descend
                while let name = children.last?.name,
                      name.utf8.lexicographicallyPrecedes(component.utf8) ||
                      (!reopen && name.utf8.elementsEqual(component.utf8)) {
                    children.removeLast()
                }
            }
        }
        // Bound cached resource payloads across the entire ancestor stack.
        if hasPrefetch {
            prefetchedCount += children.reduce(0) { $0 + ($1.prefetched == nil ? 0 : 1) }
        }
        levels.append(Level(directory: entry.url, prefix: prefix, children: children))
    }

    mutating func next() -> Entry? {
        while let index = levels.indices.last {
            if let child = levels[index].children.popLast() {
                if child.prefetched != nil { prefetchedCount -= 1 }
                let path = levels[index].prefix + child.name
                if case .resource(let url) = child.prefetched {
                    return Entry(url: url, path: path, name: child.name)
                }
                let url = levels[index].directory.appendingPathComponent(child.name, isDirectory: false)
                var entry = Entry(url: url, path: path, name: child.name)
                if case .snapshot(let snapshot) = child.prefetched { entry.snapshot = snapshot }
                return entry
            }
            levels.removeLast()
        }
        return nil
    }

    func isAlreadyStaged(_ path: String) -> Bool {
        guard let last = checkpoint?.lastPath else { return false }
        return last == path || last.hasPrefix(path == "/" ? "/" : path + "/")
    }
}

private struct FileSearchIndexExecutionPolicy: Sendable {
    enum Tier: String, Sendable { case maintenance, recovery, fast }
    let tier: Tier
    let ignoresSystemDeferral: Bool
    let batchSize: Int
    let cpuBudget: FileSearchCPUBudget
    let ioBudget: FileSearchIOBudget

    // Amortize repeated WAL writes to the same B-tree pages during a
    // rebuild. Keep short maintenance passes and their IO budget small.
    var cleanupBatchSize: Int { tier == .maintenance ? 256 : FileSearchCleanup.maximumBatchSize }

    var ignoredActivityBlockers: Set<FileSearchActivityBlocker> {
        // Keyboard and pointer activity must not starve indexing on a machine
        // that is used throughout the day. Both execution profiles may keep
        // advancing under their own CPU and I/O budgets, including while the
        // search panel reads committed SQLite generations. Capture, OCR, file
        // operations and system pressure remain hard blockers.
        [.userActive, .searchPanel]
    }
}

/// Materialize URL paths and priority only once per delivery. A deeper
/// authorization owns its events even when a broader root is also dirty.
struct FileSearchChangeRoots {
    struct Entry {
        let root: FileSearchBackgroundRoot
        let path: String
        let prefix: String
        let priority: Int
    }

    private let entries: [Entry]

    init(_ ordered: [FileSearchBackgroundRoot]) {
        entries = ordered.enumerated().map { index, root in
            let path = root.url.path
            return Entry(root: root, path: path, prefix: path == "/" ? "/" : path + "/", priority: index)
        }.sorted { $0.path.utf8.count > $1.path.utf8.count }
    }

    func owner(of path: String) -> Entry? {
        entries.first { path == $0.path || path.hasPrefix($0.prefix) }
    }
}

/// Performs generation-based root scans. It never serves a query and never
/// runs because a query was opened; only the coordinator invokes it.
actor FileSearchBackgroundIndexer<Sink: FileSearchBackgroundIndexSink> {
    private static var logger: Logger {
        Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.shawnshoper.peek",
            category: "FileSearchIndexer"
        )
    }
    private let sink: Sink
    private let rootProvider: FileSearchBackgroundRootProvider
    private let monitoredAccess: (@Sendable () async -> FileSearchBackgroundRootLease?)?
    private let activityGate: FileSearchActivityGate
    private let cpuWorkMeter: FileSearchCPUWorkMeter
    private let incrementalCPUBudget: FileSearchCPUBudget
    private let fastCPUBudget: FileSearchCPUBudget
    private let recoveryCPUBudget: FileSearchCPUBudget
    private let incrementalIOBudget: FileSearchIOBudget
    private let fastIOBudget: FileSearchIOBudget
    private let configuration: FileSearchBackgroundIndexerConfiguration
    private let systemShouldDefer: @Sendable () -> Bool
    private let initialIndexProgress: FileSearchInitialIndexProgressTracker
    private let defaultsStore: FileSearchIndexDefaultsStore?
    private let activityCheckpointPolicy: FileSearchActivityCheckpointPolicy
    private(set) var queuedFailedRoots = false
    // Remember committed roots only while resuming the same preempted pass.
    // The unfinished root still uses its durable SQLite checkpoint.
    private struct FullPass {
        let id: UUID
        let roots: [FileSearchBackgroundRoot]
        let exclusions: FileSearchExclusionPolicy
        var committed: [FileSearchBackgroundRoot: Int] = [:]
    }
    private var fullPass: FullPass?
    private var writtenThisRun = 0
    private var writeMeter = FileSearchWriteMeter()

    init(
        sink: Sink,
        rootProvider: @escaping FileSearchBackgroundRootProvider,
        monitoredAccess: (@Sendable () async -> FileSearchBackgroundRootLease?)? = nil,
        activityGate: FileSearchActivityGate = .shared,
        configuration: FileSearchBackgroundIndexerConfiguration = .standard,
        defaultsStore: FileSearchIndexDefaultsStore? = nil,
        initialIndexProgress: FileSearchInitialIndexProgressTracker = .shared,
        activityCheckpointPolicy: FileSearchActivityCheckpointPolicy = .standard,
        systemShouldDefer: @escaping @Sendable () -> Bool = { false }
    ) {
        self.sink = sink
        self.rootProvider = rootProvider
        self.monitoredAccess = monitoredAccess
        self.activityGate = activityGate
        self.configuration = configuration
        self.systemShouldDefer = systemShouldDefer
        self.initialIndexProgress = initialIndexProgress
        self.defaultsStore = defaultsStore
        self.activityCheckpointPolicy = activityCheckpointPolicy
        let workMeter = FileSearchCPUWorkMeter()
        cpuWorkMeter = workMeter
        incrementalCPUBudget = FileSearchCPUBudget(
            targetFraction: configuration.targetCPUFraction,
            microBatchSize: configuration.microBatchSize,
            workMeter: workMeter
        )
        fastCPUBudget = FileSearchCPUBudget(
            targetFraction: configuration.initialTargetCPUFraction,
            microBatchSize: configuration.initialMicroBatchSize,
            maximumTargetFraction: 0.25,
            maximumMicroBatchSize: 512,
            workMeter: workMeter
        )
        recoveryCPUBudget = FileSearchCPUBudget(
            targetFraction: configuration.recoveryTargetCPUFraction,
            microBatchSize: configuration.initialMicroBatchSize,
            maximumTargetFraction: 0.25, maximumMicroBatchSize: 512, workMeter: workMeter
        )
        incrementalIOBudget = FileSearchIOBudget(
            maximumEntriesPerSecond: configuration.incrementalMaximumEntriesPerSecond
        )
        fastIOBudget = FileSearchIOBudget(
            maximumEntriesPerSecond: configuration.initialMaximumEntriesPerSecond
        )
    }

    func lastSuccessfulIndexDate() async throws -> Date? {
        try await sink.lastSuccessfulIndexDate()
    }

    func hasReachedLimit() async throws -> Bool {
        try await sink.hasReachedLimit()
    }

    func hasPendingChanges() async throws -> Bool {
        try await !sink.readyDirtyPaths(limit: 1).isEmpty
    }

    func run(
        mode: FileSearchBackgroundIndexMode,
        resourceProfile: FileSearchIndexResourceProfile = .automatic,
        requestedRootPaths: Set<String>? = nil,
        requestedChangePaths: Set<String>? = nil,
        trigger: FileSearchIndexTrigger = .direct,
        fullPassID: UUID? = nil
    ) async -> FileSearchBackgroundIndexRunResult {
        let started = ProcessInfo.processInfo.systemUptime
        writtenThisRun = 0
        queuedFailedRoots = false
        writeMeter.begin()
        var outcome = "deferred"
        var reason = mode == .full ? "full" : "paths"
        var policy = executionPolicy(isFast: resourceProfile == .fast,
                                     recovery: resourceProfile == .automatic && mode == .full)
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let written = writtenThisRun
            let tier = policy.tier.rawValue
            writeMeter.sample(defaultsStore, final: true)
            let bytes = writeMeter.runBytes
            // Includes verified rows. Bytes are measured separately and no
            // queries or personal pathnames enter the system log.
            Self.logger.notice("Index end trigger=\(trigger.rawValue, privacy: .public) mode=\(mode.rawValue, privacy: .public) reason=\(reason, privacy: .public) tier=\(tier, privacy: .public) result=\(outcome, privacy: .public) items=\(written, privacy: .public) seconds=\(elapsed, privacy: .public) processWriteBytes=\(bytes, privacy: .public)")
        }
        do {
            await initialIndexProgress.setCapacityWarning(try await sink.hasReachedLimit())
            await activityGate.setRequiredIdleDuration(
                policy.tier != .maintenance
                    ? configuration.initialUserIdleDuration
                    : configuration.userIdleDuration
            )
            guard try await waitForActivityGate(policy: policy) else {
                return .deferred
            }
            try checkSystemDeferral(policy: policy)
            // Start CPU accounting before bookmark resolution/reconciliation.
            // Search and keyboard/pointer activity are allowed. Capture/OCR,
            // file operations and system pressure still keep the gate closed.
            await policy.cpuBudget.reset()
            await policy.ioBudget.reset()
        } catch {
            if error is CancellationError
                || error is FileSearchBackgroundIndexControl {
                return .deferred
            }
            outcome = "failed"
            await initialIndexProgress.fail(error.localizedDescription)
            return .failed(error.localizedDescription)
        }

        let lease: FileSearchBackgroundRootLease
        do {
            // Root providers may resolve bookmarks and reconcile SQLite, so
            // they must run only after both the idle and CPU-budget checks.
            lease = try await FileSearchCPUWork.$meter.withValue(cpuWorkMeter) {
                // Manual, scheduled and full scans always resolve current
                // grants and reconcile roots independently of the watcher.
                if trigger == .fileEvents, mode == .incremental, let current = await monitoredAccess?() {
                    return current
                }
                return try await rootProvider(mode)
            }
        } catch is CancellationError {
            return .deferred
        } catch {
            outcome = "failed"
            await initialIndexProgress.fail(error.localizedDescription)
            return .failed(error.localizedDescription)
        }

        if let fullPassID, mode == .full {
            let exclusions = await MainActor.run { FileSearchExclusionSettings.shared.policy }
            if fullPass?.id != fullPassID || fullPass?.roots != lease.roots || fullPass?.exclusions != exclusions {
                fullPass = FullPass(id: fullPassID, roots: lease.roots, exclusions: exclusions)
            }
        } else if mode == .full || fullPass?.roots != lease.roots {
            fullPass = nil
        }
        let result: FileSearchBackgroundIndexRunResult
        do {
            var eventTargets: [URL]?
            if policy.tier == .maintenance {
                let unindexed = try await sink.hasUnindexedRoots(lease.roots.map(\.url))
                let rootPaths = Set(lease.roots.map(\.url.path))
                let targets = try await sink.readyDirtyPaths(limit: configuration.dirtyPathLimit)
                let rootRecovery = targets.contains { rootPaths.contains($0.path) }
                // The queue was just read for tier selection. New events carry
                // their own revisions and schedule a later drain.
                if trigger == .fileEvents, mode == .incremental, !unindexed,
                   requestedRootPaths == nil, !rootRecovery { eventTargets = targets }
                if unindexed || rootRecovery {
                    reason = unindexed ? "unindexed" : "rootInvalidation"
                    policy = executionPolicy(isFast: false, recovery: true)
                    await policy.cpuBudget.reset()
                    await policy.ioBudget.reset()
                }
            }
            Self.logger.info("Index start trigger=\(trigger.rawValue, privacy: .public) mode=\(mode.rawValue, privacy: .public) reason=\(reason, privacy: .public) tier=\(policy.tier.rawValue, privacy: .public)")
            result = try await FileSearchCPUWork.$meter.withValue(cpuWorkMeter) {
                if let requestedChangePaths {
                    // A small application event must not wait behind cleanup
                    // or counting of a cancelled, broad file generation.
                    return try await updateChangedPaths(requestedChangePaths.map { URL(fileURLWithPath: $0) },
                        roots: lease.roots, policy: policy)
                }
                if let eventTargets {
                    return try await updateChangedPaths(eventTargets, roots: Self.orderedDistinctRoots(lease.roots),
                                                        policy: policy)
                }
                // Never let a previous aborted generation starve a small
                // file event. The periodic scheduler drains the remainder.
                if trigger != .fileEvents {
                    let bounded = mode == .incremental && (trigger == .startup || trigger == .scheduled)
                    try await purgeOrphanedRows(policy: policy, maxBatches: bounded ? 4 : .max)
                }
                let outcome = try await execute(
                    mode: mode,
                    availableRoots: lease.roots,
                    policy: policy,
                    requestedRootPaths: requestedRootPaths
                )
                // Only returned failures have durable per-root retry markers.
                // A thrown storage/lease failure must allow a fresh full pass.
                if mode == .full, case .failed = outcome { queuedFailedRoots = true }
                return outcome
            }
        } catch is CancellationError {
            result = .deferred
        } catch FileSearchBackgroundIndexControl.deferred {
            result = .deferred
        } catch {
            result = .failed(error.localizedDescription)
        }
        if mode == .full, result != .deferred { fullPass = nil }
        switch result {
        case .failed(let message):
            outcome = "failed"
            await initialIndexProgress.fail(message)
        case .deferred:
            await initialIndexProgress.waitToRetry()
        case .limited:
            outcome = "limited"
            await initialIndexProgress.limitReached()
        case .completed: outcome = "completed"
        case .noChanges: outcome = "noChanges"
        }
        await lease.release()
        return result
    }

    private func executionPolicy(isFast: Bool, recovery: Bool) -> FileSearchIndexExecutionPolicy {
        FileSearchIndexExecutionPolicy(
            tier: isFast ? .fast : (recovery ? .recovery : .maintenance),
            ignoresSystemDeferral: isFast,
            batchSize: isFast || recovery ? configuration.initialMicroBatchSize : configuration.microBatchSize,
            cpuBudget: isFast ? fastCPUBudget : (recovery ? recoveryCPUBudget : incrementalCPUBudget),
            ioBudget: isFast || recovery ? fastIOBudget : incrementalIOBudget
        )
    }

    private func execute(
        mode: FileSearchBackgroundIndexMode,
        availableRoots: [FileSearchBackgroundRoot],
        policy: FileSearchIndexExecutionPolicy,
        requestedRootPaths: Set<String>?,
        finalizeProgress: Bool = true
    ) async throws -> FileSearchBackgroundIndexRunResult {
        let orderedRoots = Self.orderedDistinctRoots(availableRoots)
        // Publish applications before potentially large document roots.
        if mode == .full, requestedRootPaths == nil,
           orderedRoots.contains(where: { $0.scope == .applications }),
           orderedRoots.contains(where: { $0.scope == .files }) {
            var completed = 0
            var items = 0
            var limited = false
            var failures: [String] = []
            for scope in [FileSearchBackgroundRootScope.applications, .files] {
                let result = try await execute(mode: mode, availableRoots: availableRoots, policy: policy,
                    requestedRootPaths: Set(orderedRoots.filter { $0.scope == scope }.map(\.url.path)),
                    finalizeProgress: false)
                switch result {
                case let .completed(_, count, indexed): completed += count; items += indexed
                case let .limited(_, count, indexed): completed += count; items += indexed; limited = true
                case .failed(let message): failures.append(message)
                case .deferred: return .deferred
                case .noChanges: break
                }
            }
            if !failures.isEmpty { return .failed(failures.joined(separator: "\n")) }
            if !limited, completed == orderedRoots.count {
                try await sink.setGlobalLimitReached(false)
                await initialIndexProgress.finish()
                return .completed(mode: mode, roots: completed, items: items)
            }
            await initialIndexProgress.limitReached()
            return .limited(mode: mode, roots: completed, items: items)
        }
        let roots: [FileSearchBackgroundRoot]
        if let requestedRootPaths {
            roots = orderedRoots.filter {
                requestedRootPaths.contains($0.url.standardizedFileURL.path)
            }
        } else { switch mode {
        case .full:
            roots = orderedRoots
        case .incremental:
            var targets = try await sink.readyDirtyPaths(limit: configuration.dirtyPathLimit)
            // A newly authorized root does not invalidate unrelated roots that
            // have ordinary leaf events waiting in the same queue.
            if try await sink.hasUnindexedRoots(orderedRoots.map(\.url)) {
                for root in orderedRoots where try await sink.hasUnindexedRoots([root.url]) {
                    if try await !sink.isRetryDelayed(root.url) { targets.append(root.url) }
                }
            }
            return try await updateChangedPaths(targets, roots: orderedRoots, policy: policy)
        } }

        guard !roots.isEmpty else {
            await initialIndexProgress.clear()
            return .completed(mode: mode, roots: 0, items: 0)
        }

        var completedRoots = 0
        var totalItems = 0
        var reachedGlobalLimit = false
        let everyAvailableRootPath = orderedRoots.map(\.url.path)

        var failures: [String] = []
        await initialIndexProgress.beginIndexing(
            rootCount: roots.count,
            phase: roots.first?.scope == .applications ? .indexingApplications : .indexingFiles
        )
        for root in roots {
            try Task.checkCancellation()
            try checkSystemDeferral(policy: policy)
            guard try await waitForActivityGate(policy: policy) else {
                throw FileSearchBackgroundIndexControl.deferred
            }
            if mode == .full, let indexed = fullPass?.committed[root] {
                completedRoots += 1
                totalItems += indexed
                await initialIndexProgress.recordEncountered(indexed)
                await initialIndexProgress.recordIndexed(indexed)
                await initialIndexProgress.completeRoot()
                continue
            }
            let retained = try await sink.committedItemCount(excludingRootPath: root.url.path)
            let capacity = max(0, configuration.maximumIndexedItems - retained)
            if capacity == 0, root.scope != .applications {
                reachedGlobalLimit = true
                try await sink.setGlobalLimitReached(true)
                break
            }
            await initialIndexProgress.beginRoot(
                named: root.url.path,
                phase: root.scope == .applications ? .indexingApplications : .indexingFiles
            )
            var staging: FileSearchRootGeneration?
            var stage = "begin"
            var committed = false
            do {
                let nested = everyAvailableRootPath.filter {
                    $0 != root.url.path && Self.path($0, isEqualToOrDescendantOf: root.url.path)
                }
                let scan = try await prepareScan(root, owner: root, nested: nested, capacity: capacity)
                let token = scan.token
                staging = token
                stage = "scan"
                let result = try await scanRoot(scan, policy: policy)
                stage = "commit"
                try await sink.commitRootGeneration(
                    token,
                    statistics: result.statistics,
                    reachedLimit: result.reachedLimit
                )
                committed = true
                // Directory mtime also changes on every direct child write.
                // The revision cutoff keeps those child events for a delta
                // pass. Only explicit root invalidations justify another walk.
                await initialIndexProgress.completeRoot()
                stage = "cleanup"
                if token.reuseGeneration == nil {
                    try await purgeObsoleteRows(for: token, policy: policy)
                }
                completedRoots += 1
                totalItems += result.indexedItems
                if mode == .full, !result.reachedLimit {
                    fullPass?.committed[root] = result.indexedItems
                }
                if result.reachedLimit {
                    reachedGlobalLimit = true
                    try await sink.setGlobalLimitReached(true)
                    break
                }
            } catch {
                // Once committed, a maintenance failure must not pretend that
                // the new generation was rolled back.
                if let staging, !committed { await interruptScan(staging, error: error) }
                if error is CancellationError || error is FileSearchBackgroundIndexControl { throw error }
                Self.logFailure(error, stage: stage, scope: root.scope)
                if committed { throw error }
                await initialIndexProgress.completeRoot(failed: true)
                if error is ProtectedEntriesExceedCapacity {
                    // Keep all protected old rows. Report the actual limit,
                    // not a failed scan immediately retried as a full rebuild.
                    try await sink.setGlobalLimitReached(true)
                    try await sink.postponeRetry(root.url)
                    reachedGlobalLimit = true
                    continue
                }
                failures.append(Self.rootFailureMessage(root, error: error))
                try await sink.postponeRetry(root.url)
            }
        }

        let scannedEveryRetainedRoot = completedRoots == orderedRoots.count
            && Set(roots.map { $0.url.standardizedFileURL.path })
                == Set(orderedRoots.map { $0.url.standardizedFileURL.path })
        if !reachedGlobalLimit, scannedEveryRetainedRoot {
            try await sink.setGlobalLimitReached(false)
        }

        guard failures.isEmpty else {
            // Healthy roots are already committed; failed roots retain their
            // old generation and dirty marker for a later/manual retry.
            return .failed(failures.joined(separator: "\n"))
        }
        let storedLimit = try await sink.hasReachedLimit()
        if reachedGlobalLimit || (finalizeProgress && storedLimit) {
            await initialIndexProgress.limitReached()
            return .limited(mode: mode, roots: completedRoots, items: totalItems)
        }
        if finalizeProgress { await initialIndexProgress.finish() }

        return .completed(mode: mode, roots: completedRoots, items: totalItems)
    }

    private struct LeafResult {
        var remaining: [URL] = []
        var handled = 0
        var indexed = 0
    }

    /// Split by owner, not by the tier of the entire delivery. Recovery of
    /// one invalidated root must not force staging on unrelated regular files.
    private func applyFileChanges(
        _ targets: [URL], roots: [FileSearchBackgroundRoot], lookup: FileSearchChangeRoots,
        policy: FileSearchIndexExecutionPolicy
    ) async throws -> LeafResult {
        guard policy.tier != .fast else { return LeafResult(remaining: targets) }
        let maintenance = executionPolicy(isFast: false, recovery: false)
        let keys = Self.resourceKeys
        let exclusions = await MainActor.run { FileSearchExclusionSettings.shared.policy }
        var result = LeafResult()
        var offset = 0
        while offset < targets.count {
            try Task.checkCancellation()
            let target = targets[offset]
            offset += 1
            guard let entry = lookup.owner(of: target.path), entry.root.scope == .files,
                  target.path != entry.path else {
                result.remaining.append(target)
                continue
            }
            let start = offset - 1
            while offset < targets.count, offset - start < maintenance.batchSize,
                  let next = lookup.owner(of: targets[offset].path), next.path == entry.path,
                  targets[offset].path != entry.path {
                offset += 1
            }
            let group = targets[start..<offset]
            guard let snapshot = try await sink.leafSnapshot(group.map(\.path), under: entry.path) else {
                result.remaining.append(contentsOf: group)
                continue
            }
            var changes: [FileSearchLeafChange] = []
            var candidates: [Int] = []
            for index in group.indices {
                try Task.checkCancellation()
                let url = group[index]
                let path = url.path
                guard let revision = snapshot.revisions[index - start],
                      !Self.isExcludedChange(path: path, owner: entry.root, policy: exclusions),
                      !roots.contains(where: { Self.path($0.url.path, isEqualToOrDescendantOf: path) })
                else { continue }
                do {
                    let file = try FileSearchCPUWork.measure { () throws -> FileSearchItem? in
                        let values = try url.resourceValues(forKeys: keys)
                        guard values.isRegularFile == true, values.isSymbolicLink != true,
                              values.isPackage != true else { return nil }
                        return Self.makeItem(url: url, values: values, fileManager: .default, indexedPath: path)
                    }
                    guard let file, file.kind == .file else { continue }
                    changes.append(.init(path: path, revision: revision, item: file))
                } catch {
                    // The subtree path handles permission errors and retries.
                    guard Self.isMissing(error) else { continue }
                    changes.append(.init(path: path, revision: revision, item: nil))
                }
                candidates.append(index)
            }
            guard !changes.isEmpty else {
                result.remaining.append(contentsOf: group)
                continue
            }
            try checkSystemDeferral(policy: maintenance)
            guard try await waitForActivityGate(policy: maintenance) else {
                throw FileSearchBackgroundIndexControl.deferred
            }
            let handled = try await sink.applyLeafBatch(changes, under: entry.path,
                generation: snapshot.generation, maximumIndexedItems: configuration.maximumIndexedItems)
            var consumed = IndexSet()
            var liveFiles = 0
            for slot in handled {
                consumed.insert(candidates[slot])
                if changes[slot].item != nil { liveFiles += 1 }
            }
            result.handled += handled.count
            result.indexed += liveFiles
            for index in group.indices where !consumed.contains(index) {
                result.remaining.append(group[index])
            }
            // Expired notifications do not represent visited filesystem entries.
            if liveFiles > 0 {
                try await throttleAfterWork(processedEntries: liveFiles, policy: maintenance)
            }
        }
        // The budgets share the same CPU meter. Do not charge direct work a
        // second time when resuming the recovery tier.
        if policy.tier == .recovery && result.handled > 0 {
            await policy.cpuBudget.reset()
            await policy.ioBudget.reset()
        }
        return result
    }

    /// A filesystem event replaces only the affected subtree. The staging
    /// generation is never published if a partial scan hits capacity or fails.
    private func updateChangedPaths(
        _ urls: [URL],
        roots: [FileSearchBackgroundRoot],
        policy: FileSearchIndexExecutionPolicy
    ) async throws -> FileSearchBackgroundIndexRunResult {
        let targets = Self.coalescedChangePaths(urls, roots: roots)
        guard !targets.isEmpty else {
            if try await sink.hasReachedLimit() { await initialIndexProgress.limitReached() }
            return .noChanges
        }
        let lookup = FileSearchChangeRoots(roots)
        let direct = try await applyFileChanges(targets, roots: roots, lookup: lookup, policy: policy)
        var completed = direct.handled
        var processed = direct.indexed
        writtenThisRun += direct.indexed
        var limited = false
        var failures: [String] = []
        var restricted = 0
        for target in direct.remaining {
            try Task.checkCancellation()
            guard let owner = lookup.owner(of: target.path)?.root else { continue }
            if target.path == owner.url.path {
                let result = try await execute(
                    mode: .incremental, availableRoots: roots, policy: policy,
                    requestedRootPaths: [owner.url.path]
                )
                switch result {
                case let .completed(_, count, items): completed += count; processed += items
                case let .limited(_, count, items): completed += count; processed += items; limited = true
                case .failed(let message): failures.append(message)
                case .deferred: throw FileSearchBackgroundIndexControl.deferred
                case .noChanges: break
                }
                continue
            }
            // An urgent app update can preempt a different root. If it belongs
            // to a paused walk in the same generation slot, keep the durable
            // event queued instead of destroying that walk's cursor.
            if policy.tier == .fast, target.pathExtension.lowercased() == "app",
               let paused = try await sink.checkpoint(forRoot: owner.url.path),
               paused.target != target.path {
                continue
            }
            let nested = roots.map(\.url.path).filter {
                $0 != owner.url.path && Self.path($0, isEqualToOrDescendantOf: target.path)
            }
            var token: FileSearchRootGeneration?
            do {
                let exclusions = await MainActor.run { FileSearchExclusionSettings.shared.policy }
                let excluded = Self.isExcludedChange(path: target.path, owner: owner, policy: exclusions)
                var missing = false
                do {
                    _ = try FileSearchCPUWork.measure {
                        try target.resourceValues(forKeys: Self.classificationKeys)
                    }
                } catch {
                    if FileSearchTraversalIssues.isInaccessibleChange(error, target: target, owner: owner.url) {
                        throw InaccessibleChangeTarget()
                    }
                    guard Self.isMissing(error) else { throw error }
                    missing = true
                }
                let subtree = FileSearchBackgroundRoot(url: target, scope: owner.scope)
                let oldCount = try await sink.committedItemCount(under: target.path, rootPath: owner.url.path)
                let retained = try await sink.committedItemCount(excludingRootPath: nil) - oldCount
                let capacity = max(0, configuration.maximumIndexedItems - retained)
                await initialIndexProgress.beginIndexing(rootCount: 1,
                    phase: owner.scope == .applications ? .indexingApplications : .indexingFiles)
                await initialIndexProgress.beginRoot(named: target.path)
                let scan = try await prepareScan(subtree, owner: owner, nested: nested,
                                                 capacity: capacity, allowResume: !missing && !excluded)
                let generation = scan.token
                token = generation
                var result = FileSearchBackgroundRootScanResult()
                if missing && !excluded {
                    // The directory may have been recreated before the token
                    // captured its cutoff. Recheck without cached URL values
                    // before allowing an empty replacement to consume events.
                    let current = URL(fileURLWithPath: target.path, isDirectory: false)
                    do {
                        _ = try current.resourceValues(forKeys: Self.classificationKeys)
                        try await sink.abortRootGeneration(generation)
                        token = nil
                        await initialIndexProgress.completeRoot()
                        continue
                    } catch where Self.isMissing(error) {
                        // Only an absence observed after the cutoff is safe.
                    }
                } else if !excluded {
                    result = try await scanRoot(scan, policy: policy)
                }
                guard !result.reachedLimit else {
                    try await sink.abortRootGeneration(generation)
                    token = nil
                    try await sink.setGlobalLimitReached(true)
                    limited = true
                    continue
                }
                try await sink.commitSubtreeGeneration(generation, path: target.path)
                token = nil
                await initialIndexProgress.completeRoot()
                completed += 1
                processed += result.indexedItems
            } catch {
                if let token { await interruptScan(token, error: error) }
                if error is CancellationError || error is FileSearchBackgroundIndexControl { throw error }
                try await sink.postponeRetry(target)
                if error is InaccessibleChangeTarget {
                    // Never publish an empty replacement. Keep the committed
                    // subtree and its durable retry, then process siblings.
                    if token != nil { await initialIndexProgress.completeRoot(failed: true) }
                    restricted += 1
                    continue
                }
                Self.logFailure(error, stage: "subtree", scope: owner.scope)
                if error is ProtectedEntriesExceedCapacity {
                    try await sink.setGlobalLimitReached(true)
                    limited = true
                    continue
                }
                let failed = FileSearchBackgroundRoot(url: target, scope: owner.scope)
                failures.append(Self.rootFailureMessage(failed, error: error))
            }
        }
        if restricted > 0 {
            Self.logger.notice("Index retained restricted changes count=\(restricted, privacy: .public)")
        }
        if !failures.isEmpty { return .failed(failures.joined(separator: "\n")) }
        let storedLimit = try await sink.hasReachedLimit()
        if limited || storedLimit {
            await initialIndexProgress.limitReached()
            return .limited(mode: .incremental, roots: completed, items: processed)
        }
        await initialIndexProgress.finish()
        if completed == 0 && restricted > 0 { return .noChanges }
        return .completed(mode: .incremental, roots: completed, items: processed)
    }

    nonisolated static func coalescedChangePaths(
        _ urls: [URL], roots: [FileSearchBackgroundRoot]
    ) -> [URL] {
        guard !urls.isEmpty else { return [] }
        let lookup = FileSearchChangeRoots(orderedDistinctRoots(roots))
        var paths = Set<String>()
        for url in urls {
            var candidate = url.standardizedFileURL
            // Most paths do not cross an application bundle. Only look
            // for the nearest enclosing bundle when there is a candidate.
            if candidate.path.lowercased().contains(".app/") {
                while candidate.path != "/", candidate.pathExtension.lowercased() != "app" {
                    candidate.deleteLastPathComponent()
                }
                if candidate.path == "/" { candidate = url.standardizedFileURL }
            }
            paths.insert(candidate.path)
        }

        // Walk only the separators of this path, never all previously
        // selected siblings. Stop at the owning root so nested grants stay
        // independent. A folded application promotes its covering ancestor.
        var priorities: [String: Int] = [:]
        for path in paths {
            guard let owner = lookup.owner(of: path) else { continue }
            var covering = path
            var ancestor = path[...]
            while ancestor != owner.path, let slash = ancestor.lastIndex(of: "/") {
                ancestor = ancestor[..<slash]
                let parent = ancestor.isEmpty ? "/" : String(ancestor)
                if paths.contains(parent) { covering = parent }
                if ancestor.isEmpty { break }
            }
            let application = path.lowercased().hasSuffix(".app")
                && URL(fileURLWithPath: path, isDirectory: false).pathExtension.lowercased() == "app"
            let priority = application ? -1 : owner.priority
            priorities[covering] = min(priorities[covering] ?? priority, priority)
        }
        return priorities.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value
        }.map { URL(fileURLWithPath: $0.key) }
    }

    nonisolated static func isExcludedChange(
        path: String, owner: FileSearchBackgroundRoot, policy: FileSearchExclusionPolicy
    ) -> Bool {
        let root = owner.url.path
        guard path != root else { return false }
        // Policy.excludes already checks every prefix of the complete path.
        if owner.scope == .files, policy.excludes(path: path) { return true }
        var candidate = path[...]
        while candidate != root, let slash = candidate.lastIndex(of: "/") {
            let name = candidate[candidate.index(after: slash)...].lowercased()
            if shouldSkipDescendants(name: name, path: String(candidate), rootPath: root) { return true }
            candidate = candidate[..<slash]
        }
        return false
    }

    private nonisolated static func isMissing(_ error: Error) -> Bool {
        let value = error as NSError
        return (value.domain == NSCocoaErrorDomain && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(value.code))
            || (value.domain == NSPOSIXErrorDomain && value.code == Int(ENOENT))
    }

    private static func logFailure(_ error: Error, stage: String, scope: FileSearchBackgroundRootScope) {
        let cause = error as NSError
        let underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError
        let reason: String
        switch error {
        case is ProtectedEntriesExceedCapacity: reason = "protectedCapacity"
        case FileSearchIndexStoreError.sqlite(_, let code): reason = "sqlite-\(code)"
        case FileSearchIndexStoreError.staleGeneration: reason = "staleGeneration"
        default: reason = cause.domain
        }
        // Do not emit localized error text, paths or file names.
        logger.error("Index issue stage=\(stage, privacy: .public) scope=\(scope.rawValue, privacy: .public) reason=\(reason, privacy: .public) code=\(cause.code, privacy: .public) underlying=\(underlying?.code ?? 0, privacy: .public)")
    }

    private static func rootFailureMessage(
        _ root: FileSearchBackgroundRoot,
        error: Error
    ) -> String {
        L10n.tr("无法索引 %@：%@", root.url.path, error.localizedDescription)
    }

    private func purgeObsoleteRows(
        for token: FileSearchRootGeneration,
        policy: FileSearchIndexExecutionPolicy
    ) async throws {
        while true {
            try checkSystemDeferral(policy: policy)
            guard try await waitForActivityGate(policy: policy) else {
                throw FileSearchBackgroundIndexControl.deferred
            }
            await Task.yield()
            let deletedCount = try await sink.purgeObsoleteEntries(
                for: token,
                limit: policy.cleanupBatchSize
            )
            guard deletedCount > 0 else { break }
            writeMeter.sample(defaultsStore)
            try await policy.ioBudget.throttleAfterProcessing(deletedCount)
            try await policy.cpuBudget.throttleAfterBatch()
        }
    }

    private func purgeOrphanedRows(
        policy: FileSearchIndexExecutionPolicy, maxBatches: Int
    ) async throws {
        // Full rebuilds drain invisible generations before staging more data.
        // Scheduled maintenance yields after at most 1,024 old rows.
        for _ in 0..<maxBatches {
            try checkSystemDeferral(policy: policy)
            guard try await waitForActivityGate(policy: policy) else {
                throw FileSearchBackgroundIndexControl.deferred
            }
            await Task.yield()
            let limit = maxBatches == .max ? policy.cleanupBatchSize : 256
            let deletedCount = try await sink.purgeOrphanedEntries(limit: limit)
            guard deletedCount > 0 else { break }
            writeMeter.sample(defaultsStore)
            try await policy.ioBudget.throttleAfterProcessing(deletedCount)
            try await policy.cpuBudget.throttleAfterBatch()
        }
    }

    private struct Scan {
        let root: FileSearchBackgroundRoot
        let token: FileSearchRootGeneration
        let nested: [String]
        let exclusions: FileSearchExclusionPolicy
        let capacity: Int
        let checkpoint: FileSearchScanCheckpoint?
    }

    private func prepareScan(
        _ root: FileSearchBackgroundRoot, owner: FileSearchBackgroundRoot, nested: [String],
        capacity: Int, allowResume: Bool = true
    ) async throws -> Scan {
        let exclusions = root.scope == .files
            ? await MainActor.run { FileSearchExclusionSettings.shared.policy }
            : FileSearchExclusionPolicy(paths: [])
        if allowResume, let saved = try await sink.checkpoint(forRoot: owner.url.path),
           saved.target == root.url.path, saved.scope == root.scope.rawValue,
           saved.excludedSubtrees == nested, saved.exclusions == exclusions,
           saved.indexed <= capacity, Self.path(saved.lastPath, isEqualToOrDescendantOf: root.url.path) {
            Self.logger.notice("Index resume staged=\(saved.indexed, privacy: .public)")
            return Scan(root: root, token: saved.token, nested: nested,
                        exclusions: exclusions, capacity: capacity, checkpoint: saved)
        }
        let token: FileSearchRootGeneration
        if owner.scope == .files && allowResume {
            token = try await sink.beginComparison(rootURL: owner.url)
        } else {
            token = try await sink.beginRootGeneration(rootURL: owner.url)
        }
        return Scan(root: root, token: token, nested: nested, exclusions: exclusions,
                    capacity: capacity, checkpoint: nil)
    }

    private func interruptScan(_ token: FileSearchRootGeneration, error: Error) async {
        do {
            if error is CancellationError || error is FileSearchBackgroundIndexControl,
               let saved = try await sink.checkpoint(forRoot: token.rootPath), saved.token == token {
                return
            }
            try await sink.abortRootGeneration(token)
        } catch {
            Self.logger.error("Cannot discard incomplete generation: \(error.localizedDescription, privacy: .private)")
        }
    }

    private typealias Snapshot = FileSearchFileSnapshot

    private enum PendingItem {
        case ready(FileSearchItem)
        case observed(URL, String, Snapshot)

        var path: String {
            switch self {
            case .ready(let item): return item.id
            case .observed(_, let path, _): return path
            }
        }

        var kind: FileSearchItemKind {
            switch self {
            case .ready(let item): return item.kind
            case .observed(_, _, let snapshot): return snapshot.kind
            }
        }
    }

    private static func materialize(_ item: PendingItem, prior: FileSearchCachedLabels?) -> FileSearchItem {
        switch item {
        case .ready(let ready):
            return ready
        case .observed(let url, let path, let snapshot):
            if let values = try? url.resourceValues(forKeys: Self.resourceKeys),
               let fresh = Self.makeItem(url: url, values: values, fileManager: .default,
                                         kind: snapshot.kind, indexedPath: path) {
                return fresh
            }
            // Do not lose a stat-confirmed entry just because Finder could
            // not provide its labels. A later change carries its own revision.
            let cached = prior.flatMap { $0.kind == snapshot.kind ? $0 : nil }
            return FileSearchItem(
                url: url, displayName: cached?.name ?? url.lastPathComponent, kind: snapshot.kind,
                typeDescription: cached?.type ?? (snapshot.kind == .file ? L10n.tr("文件") : L10n.tr("文件夹")),
                isHidden: snapshot.hiddenFlag || path.contains("/.") || cached?.isHidden == true,
                fileSize: snapshot.size, createdAt: snapshot.created, modifiedAt: snapshot.modified,
                lastOpenedAt: snapshot.accessed, indexedPath: path
            )
        }
    }

    private static func difference(_ item: PendingItem, prior: FileSearchCachedLabels?) -> FileSearchScanChange? {
        if case .observed(let url, let path, let snapshot) = item, let prior,
           snapshot.matches(prior),
           prior.isHidden == (snapshot.hiddenFlag || path.contains("/.")),
           snapshot.kind == .file || prior.name == url.lastPathComponent {
            // Even a changed access date needs neither Finder nor a new
            // search record. The visible metadata remains current.
            guard prior.opened != snapshot.accessed.timeIntervalSince1970 else { return nil }
            return .metadata(.init(path: path, type: prior.type, hidden: prior.isHidden,
                                   size: snapshot.size, created: snapshot.created,
                                   modified: snapshot.modified, opened: snapshot.accessed))
        }
        let fresh = materialize(item, prior: prior)
        guard let prior, prior.kind == fresh.kind, prior.name.utf8.elementsEqual(fresh.displayName.utf8),
              fresh.searchAliases.isEmpty, fresh.applicationVersion == nil else {
            return .replace(fresh)
        }
        if prior.type == fresh.typeDescription, prior.isHidden == fresh.isHidden, prior.size == fresh.fileSize,
           prior.created == fresh.createdAt?.timeIntervalSince1970,
           prior.modified == fresh.modifiedAt?.timeIntervalSince1970,
           prior.opened == fresh.lastOpenedAt?.timeIntervalSince1970 {
            return nil
        }
        return .metadata(.init(path: fresh.id, type: fresh.typeDescription, hidden: fresh.isHidden,
                               size: fresh.fileSize, created: fresh.createdAt, modified: fresh.modifiedAt,
                               opened: fresh.lastOpenedAt))
    }

    private func scanRoot(
        _ scan: Scan, policy: FileSearchIndexExecutionPolicy
    ) async throws -> FileSearchBackgroundRootScanResult {
        let root = scan.root
        let token = scan.token
        let rootPath = root.url.path
        let excludedSubtrees = scan.nested
        let exclusionPolicy = scan.exclusions
        var remainingCapacity = scan.capacity
        let fileManager = FileManager()
        let recoveringFiles = policy.tier == .recovery && root.scope == .files && rootPath == token.rootPath
        // A dirty directory and a full recovery can both compare against
        // published data. Traversal strategy is independent of CPU tier.
        let reuseLabels = root.scope == .files && token.reuseGeneration != nil && policy.tier != .fast
        let coldScan = recoveringFiles && token.reuseGeneration == nil
        var typeLabels = FileSearchTypeLabels()
        let classificationKeys = Self.classificationKeys
        let traversalKeys: Set<URLResourceKey>
        if root.scope == .applications {
            traversalKeys = classificationKeys
        } else if reuseLabels {
            traversalKeys = []
        } else if coldScan {
            traversalKeys = Self.resourceKeys.subtracting([.localizedTypeDescriptionKey])
                .union([.contentTypeKey, .isAliasFileKey])
        } else {
            traversalKeys = Self.resourceKeys
        }
        let issues = FileSearchTraversalIssues(restoring: scan.checkpoint?.inaccessiblePaths ?? [])
        var walker = FileSearchDirectoryWalker(checkpoint: scan.checkpoint, keys: traversalKeys)
        var result = FileSearchBackgroundRootScanResult()
        if let saved = scan.checkpoint {
            result.indexedItems = saved.indexed
            result.statistics = saved.statistics
            await initialIndexProgress.recordEncountered(saved.indexed)
            await initialIndexProgress.recordIndexed(saved.indexed)
        }
        var coverage = scan.checkpoint?.coverage
        var batch: [PendingItem] = []
        batch.reserveCapacity(policy.batchSize)
        var visited = 0
        let fullKeys = Self.resourceKeys
        var current: FileSearchDirectoryWalker.Entry? = .init(
            url: root.url, path: rootPath, name: root.url.lastPathComponent
        )
        while let entry = current {
            let url = entry.url
            let path = entry.path
            try Task.checkCancellation()
            visited += 1
            try await checkActivityAfterVisitIfNeeded(visited, policy: policy)
            var descend = false
            let item: PendingItem? = try FileSearchCPUWork.measure {
                // Charge one synchronous visit, including advancement after
                // descent or a skipped item, without a second timer and lock.
                defer { current = walker.next() }
                let name = entry.name.lowercased()
                let isRoot = path == rootPath
                if !isRoot {
                    if excludedSubtrees.contains(path) { return nil }
                    if Self.shouldSkipDescendants(name: name, path: path, rootPath: rootPath) {
                        result.statistics.skippedGeneratedDirectories += 1
                        return nil
                    }
                    if root.scope == .files, exclusionPolicy.excludes(path: path) { return nil }
                }
                do {
                    let application = name.hasSuffix(".app") && url.pathExtension.lowercased() == "app"
                    if reuseLabels, !isRoot, !application, let snapshot = entry.snapshot ?? Snapshot(url: url) {
                        if snapshot.kind == .file {
                            return walker.isAlreadyStaged(path) ? nil : .observed(url, path, snapshot)
                        }
                        // Finder packages are single files for search. Never
                        // decide whether to descend from a cached directory.
                        let flags = try url.resourceValues(forKeys: classificationKeys)
                        if flags.isDirectory == true, flags.isPackage == false, flags.isSymbolicLink == false {
                            try walker.descend(into: entry, root: root.url, issues: issues)
                            descend = true
                            return walker.isAlreadyStaged(path) ? nil : .observed(url, path, snapshot)
                        }
                    }
                    var values = try url.resourceValues(forKeys: reuseLabels ? fullKeys : traversalKeys)
                    let kind = Self.indexableKind(isApplication: application, values: values, scope: root.scope)
                    if values.isDirectory == true, values.isPackage != true,
                       values.isSymbolicLink != true, kind != .application {
                        try walker.descend(into: entry, root: root.url, issues: issues)
                        descend = true
                    }
                    guard let kind, !walker.isAlreadyStaged(path) else { return nil }
                    if root.scope == .applications {
                        values = try url.resourceValues(forKeys: fullKeys)
                    }
                    let type = coldScan ? typeLabels.description(for: url, values: values, kind: kind) : nil
                    return Self.makeItem(url: url, values: values, fileManager: fileManager, kind: kind, type: type)
                        .map(PendingItem.ready)
                } catch {
                    guard issues.fatalError == nil else { throw error }
                    if isRoot, rootPath != token.rootPath,
                       FileSearchTraversalIssues.isInaccessibleChange(error, target: url,
                           owner: URL(fileURLWithPath: token.rootPath, isDirectory: true)) {
                        throw InaccessibleChangeTarget()
                    }
                    guard issues.continueAfter(error, at: url, root: root.url) else { throw error }
                    return nil
                }
            }
            if let item {
                // Reclaim only as applications are actually encountered. A
                // directory of ordinary files must never evict search results.
                if result.indexedItems >= remainingCapacity, item.kind == .application,
                   root.scope == .applications || root.url.pathExtension.lowercased() == "app" {
                    let freed = try await sink.reclaimFileEntries(excludingRootPath: token.rootPath, limit: 1)
                    remainingCapacity += freed
                    try await throttleAfterWork(processedEntries: freed, policy: policy)
                }
                guard result.indexedItems < remainingCapacity else {
                    result.reachedLimit = true
                    break
                }
                batch.append(item)
                result.indexedItems += 1
                result.statistics.record(item.kind)
            }
            if visited >= policy.batchSize || current == nil {
                // Commit the tail with its cursor too: cancellation can arrive
                // while throttling between the last upsert and publication.
                let multiBatch = scan.checkpoint != nil || visited >= policy.batchSize
                    || result.indexedItems >= policy.batchSize
                // A bounded list permits a safe resume even after unreadable
                // descendants. With more, discard the cursor instead of losing
                // the information needed to preserve a protected subtree.
                // On resume, reopening the ancestor stack may reach the end
                // without visiting a new leaf. Never rewind to that ancestor.
                let previous = walker.isAlreadyStaged(path) ? scan.checkpoint : nil
                let checkpoint = issues.inaccessiblePaths.count <= 128 && multiBatch
                    ? FileSearchScanCheckpoint(
                        token: token, target: rootPath, scope: root.scope.rawValue,
                        excludedSubtrees: excludedSubtrees, exclusions: exclusionPolicy,
                        lastPath: previous?.lastPath ?? path, descend: previous?.descend ?? descend,
                        indexed: result.indexedItems,
                        statistics: result.statistics,
                        inaccessiblePaths: issues.inaccessiblePaths.isEmpty ? nil : Array(issues.inaccessiblePaths)
                    ) : nil
                coverage = try await flush(&batch, token: token, processedEntries: visited, policy: policy,
                                           checkpoint: checkpoint, coverage: coverage, more: current != nil)
                visited = 0
            }
        }

        if !batch.isEmpty || coverage != nil {
            _ = try await flush(&batch, token: token, processedEntries: visited, policy: policy,
                                checkpoint: nil, coverage: coverage, more: false)
        }
        let inaccessiblePaths = issues.distinctInaccessiblePaths
        if !inaccessiblePaths.isEmpty {
            Self.logger.notice("Index retained restricted locations count=\(inaccessiblePaths.count, privacy: .public)")
        }
        result.statistics.inaccessibleLocations += inaccessiblePaths.count
        // Keep only old metadata below unreadable descendants. Never copy an
        // entire old generation, which would resurrect files deleted elsewhere.
        for path in inaccessiblePaths {
            var afterPath: String?
            while true {
                try Task.checkCancellation()
                try checkSystemDeferral(policy: policy)
                guard try await waitForActivityGate(policy: policy) else {
                    throw FileSearchBackgroundIndexControl.deferred
                }
                let preserved = try await sink.preserveCommittedEntries(
                    under: path,
                    excluding: excludedSubtrees + exclusionPolicy.paths,
                    excludeDevelopmentCaches: exclusionPolicy.excludeDevelopmentCaches,
                    in: token,
                    afterPath: afterPath,
                    limit: min(policy.batchSize, max(0, remainingCapacity - result.indexedItems))
                )
                for entry in preserved.entries {
                    result.statistics.record(entry.kind)
                }
                result.indexedItems += preserved.entries.count
                writtenThisRun += preserved.entries.count
                await initialIndexProgress.recordEncountered(preserved.entries.count)
                await initialIndexProgress.recordIndexed(preserved.entries.count)
                try await throttleAfterWork(processedEntries: preserved.entries.count, policy: policy)
                guard preserved.hasMore else { break }
                guard result.indexedItems < remainingCapacity else {
                    // Abort rather than silently dropping protected old rows
                    // or exceeding the global item limit.
                    throw ProtectedEntriesExceedCapacity()
                }
                afterPath = preserved.entries.last?.path
            }
        }
        if rootPath == token.rootPath && result.indexedItems >= remainingCapacity {
            result.reachedLimit = true
        }
        return result
    }

    /// The commit batch can be large during the first index, but explicit PEEK
    /// work must preempt traversal much sooner. This checkpoint observes the
    /// activity gate and accounts for traversal CPU without flushing SQLite.
    private func checkActivityAfterVisitIfNeeded(
        _ visitedCount: Int,
        policy: FileSearchIndexExecutionPolicy
    ) async throws {
        guard activityCheckpointPolicy.shouldCheck(
            afterVisitedEntries: visitedCount
        ) else { return }
        guard try await waitForActivityGate(policy: policy) else {
            throw FileSearchBackgroundIndexControl.deferred
        }
        // The 60-second feedback budget keeps average CPU low, but waiting
        // only after a complete SQLite batch still permits a visible one-second
        // burst during metadata-heavy traversal. Account for CPU every small
        // activity checkpoint as well (16 entries by default). The later batch
        // throttle observes the same baseline, so this does not double-sleep;
        // it simply bounds how much traversal work can run before yielding.
        try await policy.cpuBudget.throttleAfterBatch()
    }

    private func flush(
        _ batch: inout [PendingItem],
        token: FileSearchRootGeneration,
        processedEntries: Int,
        policy: FileSearchIndexExecutionPolicy,
        checkpoint: FileSearchScanCheckpoint?,
        coverage: FileSearchScanSpan?,
        more: Bool
    ) async throws -> FileSearchScanSpan? {
        try checkSystemDeferral(policy: policy)
        guard try await waitForActivityGate(policy: policy) else {
            throw FileSearchBackgroundIndexControl.deferred
        }
        let indexedCount = batch.count
        await initialIndexProgress.recordEncountered(indexedCount)
        await initialIndexProgress.recordPaths(
            batch.suffix(8).map(\.path)
        )
        // Yield before the first SQLite write as well as subsequent batches.
        // The feedback budget remains authoritative, while this prevents a
        // newly-started fast pass from monopolizing its executor immediately.
        await Task.yield()
        var progress = checkpoint
        if token.reuseGeneration != nil, let store = sink as? any FileSearchComparisonSink {
            let paths = FileSearchCPUWork.measure { batch.map(\.path) }
            var window = try await store.scanWindow(paths, token: token, continuing: coverage)
            progress?.hasChangesTable = true
            if more, progress != nil { progress?.coverage = window.spans.popLast() }
            let changes = FileSearchCPUWork.measure {
                zip(batch, window.labels).compactMap { Self.difference($0, prior: $1) }
            }
            try Task.checkCancellation()
            try await store.stageChanges(changes, window: window, checkpoint: progress)
        } else {
            let resolved = FileSearchCPUWork.measure { batch.map { Self.materialize($0, prior: nil) } }
            try await sink.upsert(resolved, in: token, checkpoint: checkpoint)
        }
        writtenThisRun += indexedCount
        writeMeter.sample(defaultsStore)
        await initialIndexProgress.recordIndexed(indexedCount)
        batch.removeAll(keepingCapacity: true)
        try await policy.ioBudget.throttleAfterProcessing(processedEntries)
        try await policy.cpuBudget.throttleAfterBatch()
        return progress?.coverage
    }

    private func throttleAfterWork(
        processedEntries: Int,
        policy: FileSearchIndexExecutionPolicy
    ) async throws {
        try checkSystemDeferral(policy: policy)
        guard try await waitForActivityGate(policy: policy) else {
            throw FileSearchBackgroundIndexControl.deferred
        }
        try await policy.ioBudget.throttleAfterProcessing(processedEntries)
        try await policy.cpuBudget.throttleAfterBatch()
    }

    private func waitForActivityGate(
        policy: FileSearchIndexExecutionPolicy
    ) async throws -> Bool {
        try await activityGate.waitUntilAllowed(
            maximumWait: configuration.maximumActivityPause,
            ignoring: policy.ignoredActivityBlockers
        )
    }

    private func checkSystemDeferral(
        policy: FileSearchIndexExecutionPolicy
    ) throws {
        if !policy.ignoresSystemDeferral, systemShouldDefer() {
            throw FileSearchBackgroundIndexControl.deferred
        }
    }

    private nonisolated static var resourceKeys: Set<URLResourceKey> {
        [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isPackageKey,
            .isRegularFileKey,
            .isHiddenKey,
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey,
            .contentAccessDateKey,
            .localizedNameKey,
            .localizedTypeDescriptionKey
        ]
    }

    private nonisolated static var classificationKeys: Set<URLResourceKey> {
        [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isRegularFileKey]
    }

    nonisolated static func orderedDistinctRoots(
        _ roots: [FileSearchBackgroundRoot]
    ) -> [FileSearchBackgroundRoot] {
        var seen = Set<String>()
        return roots
            .sorted {
                if $0.scope.rawValue != $1.scope.rawValue {
                    return $0.scope.rawValue < $1.scope.rawValue
                }
                if $0.priority != $1.priority {
                    return $0.priority < $1.priority
                }
                let leftDepth = $0.url.pathComponents.count
                let rightDepth = $1.url.pathComponents.count
                if leftDepth != rightDepth { return leftDepth > rightDepth }
                return $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
            }
            .filter { seen.insert($0.url.path).inserted }
    }

    private nonisolated static func shouldSkipDescendants(
        name: String, path: @autoclosure () -> String, rootPath: String
    ) -> Bool {
        if [
            "node_modules", "deriveddata", ".build", "caches",
            ".trash", ".cache"
        ].contains(name) {
            return true
        }
        // The walker always visits parents before descendants. Avoid normalizing
        // and lowercasing two complete URLs for every ordinary leaf.
        if name != "objects" && name != "containers" && name != "group containers" { return false }
        let path = path().lowercased()
        let rootPath = rootPath.lowercased()
        // Skip app-container trees when they are encountered below a broad
        // authorized root. If the user explicitly selected a directory that
        // is already inside a container (also true for sandboxed test roots),
        // honor that narrower authorization instead of rejecting every child.
        let entersContainers = path.hasSuffix("/library/containers")
            && !rootPath.hasSuffix("/library/containers")
        let entersGroupContainers = path.hasSuffix("/library/group containers")
            && !rootPath.hasSuffix("/library/group containers")
        return path.hasSuffix("/.git/objects")
            || path.hasSuffix("/.git/lfs/objects")
            || entersContainers
            || entersGroupContainers
    }

    private nonisolated static func path(
        _ candidate: String,
        isEqualToOrDescendantOf prefix: String
    ) -> Bool {
        candidate == prefix || candidate.hasPrefix(prefix == "/" ? "/" : prefix + "/")
    }

    private nonisolated static func makeItem(
        url: URL,
        values: URLResourceValues,
        fileManager: FileManager,
        kind knownKind: FileSearchItemKind? = nil,
        name: String? = nil, type: String? = nil, indexedPath: String? = nil
    ) -> FileSearchItem? {
        guard let kind = knownKind ?? indexableKind(
            isApplication: url.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
            values: values,
            scope: .files
        ) else { return nil }
        let isApplication = kind == .application

        let displayedName = name ?? values.localizedName ?? fileManager.displayName(atPath: url.path)
        let applicationNames = isApplication
            ? FileSearchApplicationNameResolver.resolve(
                url: url,
                fileManager: fileManager
            )
            : nil
        // Standardized absolute paths contain no "." or ".." components.
        let isHidden = values.isHidden == true || (indexedPath ?? url.path).contains("/.")
        let applicationVersion: String?
        if isApplication, let bundle = Bundle(url: url) {
            applicationVersion = bundle.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String
        } else {
            applicationVersion = nil
        }
        let localizedType = type ?? values.localizedTypeDescription ?? {
            switch kind {
            case .application: return L10n.tr("应用程序")
            case .file: return L10n.tr("文件")
            case .folder: return L10n.tr("文件夹")
            }
        }()

        return FileSearchItem(
            url: url,
            displayName: applicationNames?.displayName
                ?? (displayedName.isEmpty ? url.lastPathComponent : displayedName),
            kind: kind,
            typeDescription: localizedType,
            isHidden: isHidden,
            fileSize: kind == .file ? values.fileSize.map(Int64.init) : nil,
            createdAt: values.creationDate,
            modifiedAt: values.contentModificationDate,
            lastOpenedAt: values.contentAccessDate,
            applicationVersion: applicationVersion,
            searchAliases: applicationNames?.aliases ?? [],
            indexedPath: indexedPath
        )
    }

    private nonisolated static func indexableKind(
        isApplication: Bool,
        values: URLResourceValues,
        scope: FileSearchBackgroundRootScope
    ) -> FileSearchItemKind? {
        let kind: FileSearchItemKind?
        if isApplication {
            kind = .application
        } else if values.isDirectory == true, values.isPackage != true {
            kind = .folder
        } else if values.isRegularFile == true || values.isPackage == true {
            kind = .file
        } else {
            kind = nil
        }
        guard scope != .applications || kind == .application else { return nil }
        return kind
    }
}

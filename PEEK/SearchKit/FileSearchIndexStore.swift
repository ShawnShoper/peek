import Foundation
import SQLite3

struct FileSearchRootGeneration: Hashable, Sendable, Codable {
    let rootPath: String
    let generation: Int64
    let dirtyCutoff: Int64
    // Reused rows remain visible in this generation until publication.
    let reuseGeneration: Int64?

    init(rootPath: String, generation: Int64, dirtyCutoff: Int64, reuseGeneration: Int64? = nil) {
        self.rootPath = rootPath
        self.generation = generation
        self.dirtyCutoff = dirtyCutoff
        self.reuseGeneration = reuseGeneration
    }

    /// Source compatibility for older tests and callers that constructed a
    /// token with the former wall-clock cutoff. Production tokens always use
    /// the monotonic SQLite revision initializer above.
    init(rootPath: String, generation: Int64, dirtyCutoff: TimeInterval) {
        self.init(
            rootPath: rootPath,
            generation: generation,
            dirtyCutoff: Int64(dirtyCutoff)
        )
    }
}

struct FileSearchRootCommitStatistics: Equatable, Sendable, Codable {
    var skippedGeneratedDirectories: Int
    var inaccessibleLocations: Int
    var indexedApplications: Int?
    var indexedFiles: Int?
    var indexedFolders: Int?

    init(
        skippedGeneratedDirectories: Int = 0,
        inaccessibleLocations: Int = 0,
        indexedApplications: Int? = nil,
        indexedFiles: Int? = nil,
        indexedFolders: Int? = nil
    ) {
        self.skippedGeneratedDirectories = skippedGeneratedDirectories
        self.inaccessibleLocations = inaccessibleLocations
        self.indexedApplications = indexedApplications
        self.indexedFiles = indexedFiles
        self.indexedFolders = indexedFolders
    }

    mutating func record(_ kind: FileSearchItemKind) {
        switch kind {
        case .application: indexedApplications = (indexedApplications ?? 0) + 1
        case .file: indexedFiles = (indexedFiles ?? 0) + 1
        case .folder: indexedFolders = (indexedFolders ?? 0) + 1
        }
    }
}

struct FileSearchIndexMetadata: Equatable, Sendable {
    let phase: FileSearchIndexPhase
    let statistics: FileSearchStatistics
    let committedRootCount: Int
    let indexingRootCount: Int
    let dirtyPathCount: Int
    let lastSuccessfulIndexAt: Date?
}

struct FileSearchRootIndexStatus: Equatable, Sendable {
    let rootPath: String
    let hasCommittedGeneration: Bool
    let isIndexing: Bool
    let indexedItemCount: Int
    let lastSuccessfulIndexAt: Date?
    let inaccessibleLocationCount: Int
    var reachedLimit: Bool = false
}

struct FileSearchPreservedEntry: Equatable, Sendable {
    let path: String
    let kind: FileSearchItemKind
}

struct FileSearchPreservedEntryBatch: Sendable {
    var entries: [FileSearchPreservedEntry] = []
    var hasMore = false
}

struct FileSearchIndexQueryResult: Sendable {
    let results: [FileSearchResult]
    let metadata: FileSearchIndexMetadata
    let isQueryPartial: Bool
}

enum FileSearchIndexStoreError: LocalizedError {
    case unavailable(String)
    case sqlite(message: String, code: Int32)
    case staleGeneration

    var errorDescription: String? {
        switch self {
        case let .unavailable(message): return message
        case let .sqlite(message, code): return "SQLite \(code): \(message)"
        case .staleGeneration: return L10n.tr("索引 generation 已失效")
        }
    }
}

/// Persistent search index. Opening and migrating SQLite is deliberately lazy:
/// constructing the app graph never performs disk I/O on AppKit's main actor.
/// Each store instance owns one actor-isolated connection. The search provider
/// and background runtime use separate instances, so WAL readers are not
/// serialized behind generation writes.
actor FileSearchIndexStore: FileSearchComparisonSink {
    private static let schemaVersion: Int64 = 9

    nonisolated static var defaultDatabaseURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("PEEK", isDirectory: true)
            .appendingPathComponent("SearchIndex.sqlite3", isDirectory: false)
    }

    let databaseURL: URL
    private let queryTimeLimit: TimeInterval

    // SQLite is opened FULLMUTEX and every operational access remains actor
    // isolated. The annotation only permits deterministic close from the
    // actor's nonisolated deinitializer under Swift 6.
    nonisolated(unsafe) private var database: OpaquePointer?
    nonisolated(unsafe) private var queryDatabase: OpaquePointer?
    private var lastStartupError: FileSearchIndexStoreError?

    // This writer owns the runtime's grants. A lease already handed to a scan
    // can outlive a removal in Settings. An empty set revokes every root.
    private var reconciledRoots: Set<String>?
    private var authorizationRevision: UInt64 = 0

    private func requireRetainedRoot(_ root: String) throws {
        if let reconciledRoots, !reconciledRoots.contains(root) { throw CancellationError() }
    }

    init(
        databaseURL: URL = FileSearchIndexStore.defaultDatabaseURL,
        queryTimeLimit: TimeInterval = 0.18
    ) {
        self.databaseURL = databaseURL.standardizedFileURL
        self.queryTimeLimit = queryTimeLimit.isFinite
            ? min(max(queryTimeLimit, 0.02), 1)
            : 0.18
    }

    deinit {
        if let queryDatabase { sqlite3_close_v2(queryDatabase) }
        if let database { sqlite3_close_v2(database) }
    }

    /// Closes both SQLite connections after all actor-isolated work has drained.
    ///
    /// The app normally keeps the index store alive for its entire process lifetime,
    /// but an explicit close is useful for deterministic shutdown and for tests that
    /// must remove a temporary WAL database before the owning objects are released.
    func close() {
        if let queryDatabase {
            sqlite3_progress_handler(queryDatabase, 0, nil, nil)
            sqlite3_close_v2(queryDatabase)
            self.queryDatabase = nil
        }
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
        lastStartupError = nil
    }

    func beginRootGeneration(rootURL: URL) throws -> FileSearchRootGeneration {
        try beginGeneration(rootURL, compare: false)
    }

    func beginComparison(rootURL: URL) throws -> FileSearchRootGeneration {
        try beginGeneration(rootURL, compare: true)
    }

    private func beginGeneration(_ rootURL: URL, compare: Bool) throws -> FileSearchRootGeneration {
        let rootPath = rootURL.standardizedFileURL.path
        try requireRetainedRoot(rootPath)
        return try transaction {
            let previousStaging = try scalarInt64(
                "SELECT staging_generation FROM roots WHERE root_path = ?1",
                strings: [rootPath]
            )
            let previousActive = try scalarInt64(
                "SELECT active_generation FROM roots WHERE root_path = ?1",
                strings: [rootPath]
            ) ?? 0
            let previousEntryGeneration = try scalarInt64(
                "SELECT max(generation) FROM entries WHERE root_path = ?1",
                strings: [rootPath]
            ) ?? 0
            // Comparison commits may keep the active generation. Never
            // reissue its staging token after a no-op or a rollback.
            let previousID = try scalarInt64("SELECT int_value FROM index_state WHERE key = 'scan_serial'") ?? 0
            let generation = max(previousID, previousActive, previousStaging ?? 0, previousEntryGeneration) + 1
            try execute("INSERT OR REPLACE INTO index_state VALUES('scan_serial', ?1)", bindings: [.int64(generation)])
            try clearRetainedPaths(rootPath)
            try execute(
                """
                INSERT INTO roots(root_path, staging_generation)
                VALUES(?1, ?2)
                ON CONFLICT(root_path) DO UPDATE SET
                    staging_generation = excluded.staging_generation, scan_checkpoint = NULL
                """,
                bindings: [.text(rootPath), .int64(generation)]
            )
            return FileSearchRootGeneration(
                rootPath: rootPath,
                generation: generation,
                dirtyCutoff: try currentDirtyRevision(),
                reuseGeneration: compare && previousActive != 0 ? previousActive : nil
            )
        }
    }

    func upsert(
        _ items: [FileSearchItem],
        in token: FileSearchRootGeneration
    ) throws {
        try upsert(items, in: token, checkpoint: nil)
    }

    private func clearRetainedPaths(_ root: String) throws {
        try execute("DELETE FROM scan_overrides WHERE root_path = ?1", bindings: [.text(root)])
        try clearRetainedKeys(root, table: "scan_changes")
        try clearRetainedKeys(root, table: "scan_ranges")
        try clearRetainedKeys(root, table: "scan_retained")
    }

    private func clearRetainedKeys(_ root: String, table: String) throws {
        // With foreign keys SQLite materializes the composite keys to delete.
        // Bound that temporary list, but keep all pages in the caller's
        // generation transaction. MAX supplies the last, shorter page.
        let size = FileSearchCleanup.maximumBatchSize
        let db = try requireDatabase()
        let statement = try prepare("""
            DELETE FROM \(table) WHERE root_path = ?1 AND path <= COALESCE(
                (SELECT path FROM \(table) WHERE root_path = ?1 ORDER BY path LIMIT 1 OFFSET ?2),
                (SELECT MAX(path) FROM \(table) WHERE root_path = ?1)
            )
            """)
        defer { sqlite3_finalize(statement) }
        try bind([.text(root), .int64(Int64(size - 1))], to: statement)
        repeat {
            sqlite3_reset(statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
        } while sqlite3_changes(db) >= size
    }

    func dirtyRevision(for path: String) throws -> Int64? {
        try scalarInt64("SELECT revision FROM dirty_paths WHERE path = ?1", strings: [path])
    }

    /// One read snapshot per bounded group. No lock or database transaction
    /// is held across filesystem access.
    func leafSnapshot(_ paths: [String], under root: String) throws -> FileSearchLeafSnapshot? {
        guard !paths.isEmpty else { return nil }
        try requireRetainedRoot(root)
        return try FileSearchCPUWork.measure {
            let slots = paths.indices.map { "(\($0),?\($0 + 2))" }.joined(separator: ",")
            let query = try prepare("""
                WITH requested(slot, path) AS (VALUES \(slots))
                SELECT r.active_generation, requested.slot, d.revision
                FROM roots r CROSS JOIN requested LEFT JOIN dirty_paths d ON d.path = requested.path
                WHERE r.root_path = ?1 AND r.active_generation IS NOT NULL AND r.staging_generation IS NULL
                """)
            defer { sqlite3_finalize(query) }
            try bind([.text(root)], to: query)
            try bind(paths.map(SQLiteBinding.text), to: query, startingAt: 2)
            var generation: Int64?
            var revisions = [Int64?](repeating: nil, count: paths.count)
            while true {
                let status = sqlite3_step(query)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw sqliteError() }
                generation = sqlite3_column_int64(query, 0)
                revisions[Int(sqlite3_column_int64(query, 1))] = optionalInt64(query, index: 2)
            }
            return generation.map { FileSearchLeafSnapshot(generation: $0, revisions: revisions) }
        }
    }

    func applyLeafBatch(_ changes: [FileSearchLeafChange], under root: String,
                        generation: Int64, maximumIndexedItems: Int) throws -> IndexSet {
        try commitLeaves(changes, under: root, generation: generation, maximumIndexedItems: maximumIndexedItems)
    }

    func refreshFile(_ item: FileSearchItem, under root: String, through revision: Int64) throws -> Bool {
        try commitLeaves([.init(path: item.id, revision: revision, item: item)], under: root,
                         mode: .refresh).contains(0)
    }

    func insertNewFile(
        _ item: FileSearchItem, under root: String, through revision: Int64, maximumIndexedItems: Int
    ) throws -> Bool {
        try commitLeaves([.init(path: item.id, revision: revision, item: item)], under: root,
                         maximumIndexedItems: maximumIndexedItems, mode: .insert).contains(0)
    }

    func acknowledgeMissingPath(_ path: String, under root: String, through revision: Int64) throws -> Bool {
        try commitLeaves([.init(path: path, revision: revision, item: nil)], under: root).contains(0)
    }

    private enum LeafMode { case upsert, refresh, insert }

    /// Recheck the active generation and dirty revisions after filesystem
    /// access. One transaction covers all accepted leaves, the root count
    /// delta and acknowledgements. No per-file commit or generation swap.
    private func commitLeaves(
        _ changes: [FileSearchLeafChange], under root: String, generation: Int64? = nil,
        maximumIndexedItems: Int = .max, mode: LeafMode = .upsert
    ) throws -> IndexSet {
        guard !changes.isEmpty else { return [] }
        try requireRetainedRoot(root)
        return try transaction {
            let current = try scalarInt64("""
                SELECT active_generation FROM roots
                WHERE root_path = ?1 AND staging_generation IS NULL
                """, strings: [root])
            if let generation, current != generation { throw FileSearchIndexStoreError.staleGeneration }
            guard let active = current else { return [] }
            // Even an absent parent row can have committed descendants. Such
            // a path must follow the normal subtree replacement protocol.
            let probe = try prepare("""
                SELECT d.revision, e.kind, e.display_name IS ?4,
                       (e.type_description,e.is_hidden,e.file_size,e.created_at,e.modified_at,e.last_opened_at)
                          IS (?5,?6,?7,?8,?9,?10)
                FROM dirty_paths d LEFT JOIN entries e
                  ON e.root_path = ?1 AND e.generation = ?2 AND e.path = ?3
                WHERE d.path = ?3 AND NOT EXISTS (
                    SELECT 1 FROM entries c WHERE c.root_path = ?1 AND c.generation = ?2
                        AND c.path >= ?3 || '/' AND c.path < ?3 || '0'
                )
                """)
            defer { sqlite3_finalize(probe) }
            let acknowledge = try prepare("DELETE FROM dirty_paths WHERE path = ?1 AND revision = ?2")
            defer { sqlite3_finalize(acknowledge) }
            var update: OpaquePointer?, insert: OpaquePointer?, remove: OpaquePointer?
            defer {
                sqlite3_finalize(update)
                sqlite3_finalize(insert)
                sqlite3_finalize(remove)
            }
            let prefix = root == "/" ? root : root + "/"
            let identity: [SQLiteBinding] = [.text(root), .int64(active)]
            try bind(identity, to: probe)
            var handled = IndexSet()
            var countDelta = 0
            var initialCount: Int?
            // Deletions free capacity before additions, regardless of filename order.
            let ordered = changes.indices.filter { changes[$0].item == nil }
                + changes.indices.filter { changes[$0].item != nil }
            for slot in ordered {
                try Task.checkCancellation()
                let change = changes[slot]
                let item = change.item
                guard change.revision > 0, change.path.hasPrefix(prefix), change.path != root else { continue }
                if let item, item.kind != .file || !item.id.utf8.elementsEqual(change.path.utf8) { continue }
                let path = SQLiteBinding.text(change.path)
                let metadata: [SQLiteBinding] = [
                    item.map { .text($0.typeDescription) } ?? .null,
                    .int64(item?.isHidden == true ? 1 : 0),
                    item?.fileSize.map(SQLiteBinding.int64) ?? .null,
                    item?.createdAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                    item?.modifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                    item?.lastOpenedAt.map { .double($0.timeIntervalSince1970) } ?? .null
                ]
                try bind([path, item.map { .text($0.displayName) } ?? .null] + metadata, to: probe, startingAt: 3)
                let status = sqlite3_step(probe)
                if status == SQLITE_DONE { sqlite3_reset(probe); continue }
                guard status == SQLITE_ROW else { throw sqliteError() }
                let pending = sqlite3_column_int64(probe, 0)
                let kind = optionalInt64(probe, index: 1)
                let nameMatches = sqlite3_column_int(probe, 2) != 0
                let unchanged = sqlite3_column_int(probe, 3) != 0
                sqlite3_reset(probe)
                // An intervening event supersedes the captured metadata and
                // remains in the queue. Never stage or publish the old snapshot.
                if generation != nil, pending > change.revision {
                    handled.insert(slot)
                    continue
                }
                guard pending >= change.revision,
                      kind == nil || kind == Int64(FileSearchItemKind.file.rawValue) else { continue }
                if let item {
                    if kind != nil {
                        guard mode != .insert, nameMatches else { continue }
                        if !unchanged {
                            if update == nil {
                                update = try prepare("""
                                    UPDATE entries SET type_description = ?4, is_hidden = ?5, file_size = ?6,
                                        created_at = ?7, modified_at = ?8, last_opened_at = ?9
                                    WHERE root_path = ?1 AND generation = ?2 AND path = ?3
                                    """)
                            }
                            guard let update else { throw sqliteError() }
                            try bind(identity + [path] + metadata, to: update)
                            guard sqlite3_step(update) == SQLITE_DONE,
                                  sqlite3_changes(try requireDatabase()) == 1 else { throw sqliteError() }
                            sqlite3_reset(update)
                        }
                    } else {
                        guard mode != .refresh else { continue }
                        if initialCount == nil { initialCount = try committedItemCount() }
                        guard let initialCount, initialCount + countDelta < maximumIndexedItems else { continue }
                        try insertEntry(item, root: root, generation: active, statement: &insert)
                        countDelta += 1
                    }
                } else if kind != nil, pending == change.revision {
                    if remove == nil {
                        remove = try prepare("DELETE FROM entries WHERE root_path = ?1 AND generation = ?2 AND path = ?3")
                    }
                    guard let remove else { throw sqliteError() }
                    try bind(identity + [path], to: remove)
                    guard sqlite3_step(remove) == SQLITE_DONE,
                          sqlite3_changes(try requireDatabase()) == 1 else { throw sqliteError() }
                    sqlite3_reset(remove)
                    countDelta -= 1
                }
                if pending == change.revision {
                    try bind([path, .int64(change.revision)], to: acknowledge)
                    guard sqlite3_step(acknowledge) == SQLITE_DONE else { throw sqliteError() }
                    sqlite3_reset(acknowledge)
                }
                handled.insert(slot)
            }
            if countDelta != 0 {
                try execute("UPDATE roots SET indexed_files = indexed_files + ?2 WHERE root_path = ?1",
                            bindings: [.text(root), .int64(Int64(countDelta))])
            }
            return handled
        }
    }

    private func saveProgress(_ checkpoint: FileSearchScanCheckpoint?, token: FileSearchRootGeneration) throws {
        if let checkpoint {
            guard checkpoint.token == token else { throw FileSearchIndexStoreError.staleGeneration }
            try writeCheckpoint(checkpoint)
            // Full/manual scans need a durable retry marker too. Never
            // replace a newer event with this generation's older revision.
            try execute("INSERT OR IGNORE INTO dirty_paths(path, revision) VALUES(?1, ?2)",
                        bindings: [.text(checkpoint.target), .int64(token.dirtyCutoff)])
        } else {
            // Partial-access preservation cannot be resumed using an older
            // cursor: those rows do not correspond to the ordinary walk.
            try execute("UPDATE roots SET scan_checkpoint = NULL WHERE root_path = ?1 AND scan_checkpoint IS NOT NULL",
                        bindings: [.text(token.rootPath)])
        }
    }

    private func cachedLabel(_ statement: OpaquePointer) -> FileSearchCachedLabels? {
        guard let kind = FileSearchItemKind(rawValue: Int(sqlite3_column_int64(statement, 7))),
              kind == .folder || (kind == .file && sqlite3_column_type(statement, 3) == SQLITE_INTEGER),
              (Int32(4)...6).allSatisfy({ index in
                  let kind = sqlite3_column_type(statement, index)
                  return kind == SQLITE_FLOAT || kind == SQLITE_INTEGER
              }),
              let name = columnText(statement, index: 1),
              let type = columnText(statement, index: 2) else { return nil }
        return .init(name: name, type: type, size: optionalInt64(statement, index: 3),
            created: sqlite3_column_double(statement, 4), modified: sqlite3_column_double(statement, 5),
            lastScan: sqlite3_column_double(statement, 6), kind: kind,
            isHidden: sqlite3_column_int(statement, 8) != 0,
            opened: optionalDate(statement, index: 9)?.timeIntervalSince1970)
    }

    /// Walk the live primary key once, skipping gaps by seeking rather than
    /// materializing old subtrees. A gap terminates a proof even when both
    /// endpoints were visited (for example "a-b" sorts before "a/child").
    func scanWindow(_ paths: [String], token: FileSearchRootGeneration,
                    continuing span: FileSearchScanSpan? = nil) throws -> FileSearchScanWindow {
        guard let active = token.reuseGeneration else { throw FileSearchIndexStoreError.staleGeneration }
        return try FileSearchCPUWork.measure {
            let order = paths.indices.sorted { FileSearchPathOrder.compare(paths[$0], paths[$1]) < 0 }
            var labels = [FileSearchCachedLabels?](repeating: nil, count: paths.count)
            var spans = span.map { [$0] } ?? []
            if let first = order.first, let last = order.last {
                // A DFS batch may jump backwards in SQLite byte order.
                // Extend the open span only if the very next active row
                // also belongs to this window.
                let continuation = span.flatMap { FileSearchPathOrder.compare($0.last, paths[first]) < 0 ? $0.last : nil }
                let statement = try prepare("""
                    SELECT e.path, e.display_name, e.type_description, e.file_size,
                           e.created_at, e.modified_at, r.last_success, e.kind, e.is_hidden,
                           e.last_opened_at, e.application_version IS NULL AND e.normalized_aliases = ''
                    FROM roots r CROSS JOIN entries e
                    WHERE r.root_path = ?1 AND r.active_generation = ?2 AND r.staging_generation = ?3
                      AND e.root_path = ?1 AND e.generation = ?2 AND e.path >= ?4 AND e.path <= ?5
                    ORDER BY e.path
                    """)
                defer { sqlite3_finalize(statement) }
                try bind([.text(token.rootPath), .int64(active), .int64(token.generation),
                          .text(continuation ?? paths[first]), .text(paths[last])], to: statement)
                var position = 0
                var adjacent = false
                if let continuation {
                    // Consume the endpoint itself. A concurrent foreground
                    // remove may have removed it, in which case seek afresh.
                    let rc = sqlite3_step(statement)
                    guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw sqliteError() }
                    if rc == SQLITE_ROW, let old = columnText(statement, index: 0),
                       FileSearchPathOrder.compare(old, continuation) == 0 {
                        adjacent = true
                    } else {
                        sqlite3_reset(statement)
                        try bind([.text(paths[first])], to: statement, startingAt: 4)
                    }
                }
                while position < order.count {
                    let status = sqlite3_step(statement)
                    if status == SQLITE_DONE { break }
                    guard status == SQLITE_ROW, let key = columnText(statement, index: 0) else { throw sqliteError() }
                    // Requested paths before this old row are new. Gaps in
                    // requested keys do not imply gaps in the active table.
                    while position < order.count,
                          FileSearchPathOrder.compare(paths[order[position]], key) < 0 {
                        position += 1
                    }
                    if position == order.count { break }
                    let slot = order[position]
                    let path = paths[slot]
                    guard FileSearchPathOrder.compare(key, path) == 0 else {
                        adjacent = false
                        sqlite3_reset(statement)
                        try bind([.text(path)], to: statement, startingAt: 4)
                        continue
                    }
                    if adjacent {
                        spans[spans.count - 1].last = path
                    } else {
                        spans.append(.init(first: path, last: path))
                    }
                    adjacent = true
                    position += 1
                    if sqlite3_column_int(statement, 10) != 0 {
                        labels[slot] = cachedLabel(statement)
                    }
                }
            }
            return FileSearchScanWindow(token: token, labels: labels, spans: spans)
        }
    }

    /// The only per-item persistent state for a warm walk is a real change.
    /// Coverage spans and the durable cursor commit together with that delta.
    func stageChanges(_ changes: [FileSearchScanChange], window: FileSearchScanWindow,
                      checkpoint: FileSearchScanCheckpoint?) throws {
        let token = window.token
        try transaction {
            try validate(token)
            try saveProgress(checkpoint, token: token)
            if !window.spans.isEmpty {
                let span = try prepare("""
                    INSERT INTO scan_ranges(root_path,generation,path,last_path) VALUES(?1,?2,?3,?4)
                    ON CONFLICT(root_path,path,generation) DO UPDATE SET last_path=max(last_path,excluded.last_path)
                    """)
                defer { sqlite3_finalize(span) }
                try bind([.text(token.rootPath),.int64(token.generation)], to: span)
                for range in window.spans {
                    sqlite3_reset(span)
                    try bind([.text(range.first),.text(range.last)], to: span, startingAt: 3)
                    guard sqlite3_step(span) == SQLITE_DONE else { throw sqliteError() }
                }
            }
            var metadata: OpaquePointer?
            var replacement: OpaquePointer?
            defer {
                if let metadata { sqlite3_finalize(metadata) }
                if let replacement { sqlite3_finalize(replacement) }
            }
            for change in changes {
                switch change {
                case .replace(let item):
                    try insertEntry(item, root: token.rootPath, generation: token.generation,
                                    statement: &replacement, staging: true)
                case .metadata(let patch):
                    if metadata == nil {
                        metadata = try prepare("""
                            INSERT OR REPLACE INTO scan_changes(root_path,generation,path,type_description,
                                is_hidden,file_size,created_at,modified_at,last_opened_at)
                            VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                            """)
                    }
                    guard let metadata else { throw sqliteError() }
                    sqlite3_reset(metadata)
                    try bind([.text(token.rootPath), .int64(token.generation), .text(patch.path),
                        .text(patch.type), .int64(patch.hidden ? 1 : 0), patch.size.map(SQLiteBinding.int64) ?? .null,
                        patch.created.map { .double($0.timeIntervalSince1970) } ?? .null,
                        patch.modified.map { .double($0.timeIntervalSince1970) } ?? .null,
                        patch.opened.map { .double($0.timeIntervalSince1970) } ?? .null], to: metadata)
                    guard sqlite3_step(metadata) == SQLITE_DONE else { throw sqliteError() }
                }
            }
        }
    }

    private func publishChanges(_ token: FileSearchRootGeneration, active: Int64) throws {
        // Drive the updates from the small set of changes. A correlated
        // UPDATE over the entire active index would scan a million rows.
        let args: [SQLiteBinding] = [.text(token.rootPath), .int64(token.generation), .int64(active)]
        let metadata = try prepare("""
            SELECT path,type_description,is_hidden,file_size,created_at,modified_at,last_opened_at
            FROM scan_changes WHERE root_path = ?1 AND generation = ?2 AND normalized_name IS NULL
            """)
        defer { sqlite3_finalize(metadata) }
        try bind(Array(args.prefix(2)), to: metadata)
        var update: OpaquePointer?
        defer { if let update { sqlite3_finalize(update) } }
        while true {
            let rc = sqlite3_step(metadata)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw sqliteError() }
            if update == nil {
                update = try prepare("""
                    UPDATE entries SET type_description=?4,is_hidden=?5,file_size=?6,
                        created_at=?7,modified_at=?8,last_opened_at=?9
                    WHERE root_path=?1 AND generation=?2 AND path=?3
                    """)
                if let update { try bind([.text(token.rootPath), .int64(active)], to: update) }
            }
            guard let update else { throw sqliteError() }
            sqlite3_reset(update)
            for i: Int32 in 0...6 {
                guard sqlite3_bind_value(update, i+3, sqlite3_column_value(metadata, i)) == SQLITE_OK else {
                    throw sqliteError()
                }
            }
            guard sqlite3_step(update) == SQLITE_DONE else { throw sqliteError() }
        }
        try execute("""
            INSERT OR REPLACE INTO entries(
                root_path,generation,path,display_name,kind,type_description,is_hidden,file_size,
                created_at,modified_at,last_opened_at,application_version,normalized_name,normalized_path,
                compact_pinyin,pinyin_initials,word_initials,normalized_aliases,
                compact_alias_pinyin,alias_pinyin_initials,alias_word_initials)
            SELECT root_path,?3,path,display_name,kind,type_description,is_hidden,file_size,
                created_at,modified_at,last_opened_at,application_version,normalized_name,normalized_path,
                compact_pinyin,pinyin_initials,word_initials,normalized_aliases,
                compact_alias_pinyin,alias_pinyin_initials,alias_word_initials
            FROM scan_changes WHERE root_path = ?1 AND generation = ?2 AND normalized_name IS NOT NULL
            """, bindings: args)
    }


    func cachedLabels(for paths: [String], root: String) throws -> [FileSearchCachedLabels?] {
        guard !paths.isEmpty else { return [] }
        // Bounded to a single micro-batch. The generation and path predicates
        // select the existing primary key, including on a million-item index.
        return try FileSearchCPUWork.measure {
            // Return request slots, not path strings. This also avoids Swift
            // equality coalescing byte-distinct, canonically equivalent names.
            let requests = paths.indices.map { "(\($0),?\($0 + 2))" }.joined(separator: ",")
            let statement = try prepare("""
                WITH requested(slot, path) AS (VALUES \(requests))
                SELECT requested.slot, e.display_name, e.type_description, e.file_size,
                       e.created_at, e.modified_at, r.last_success, e.kind, e.is_hidden, e.last_opened_at
                FROM roots r CROSS JOIN requested CROSS JOIN entries e
                WHERE r.root_path = ?1 AND e.root_path = r.root_path AND e.generation = r.active_generation
                  AND e.path = requested.path AND e.application_version IS NULL AND e.normalized_aliases = ''
                """)
            defer { sqlite3_finalize(statement) }
            try bind([.text(root)], to: statement)
            try bind(paths.map(SQLiteBinding.text), to: statement, startingAt: 2)
            var labels = [FileSearchCachedLabels?](repeating: nil, count: paths.count)
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw sqliteError() }
                let slot = Int(sqlite3_column_int(statement, 0))
                labels[slot] = cachedLabel(statement)
            }
            return labels
        }
    }

    func checkpoint(forRoot path: String) throws -> FileSearchScanCheckpoint? {
        let row = try rows("""
            SELECT scan_checkpoint, staging_generation FROM roots
            WHERE root_path = ?1 AND scan_checkpoint IS NOT NULL
            """, bindings: [.text(path)]).first
        guard let payload = row?[0].text else { return nil }
        // Old delta checkpoints have only individual retained keys.
        let prefix = ["changes:", "ranges:", "delta:"].first(where: payload.hasPrefix) ?? "delta:"
        let isComparison = payload.hasPrefix(prefix)
        let json = isComparison ? payload.dropFirst(prefix.count) : payload[...]
        guard let saved = try? JSONDecoder().decode(FileSearchScanCheckpoint.self, from: Data(json.utf8)),
              (saved.token.reuseGeneration != nil) == isComparison,
              saved.token.rootPath == path, saved.token.generation == row?[1].int64 else { return nil }
        // A later whole-root invalidation (for example lost FSEvents) supersedes
        // the cursor. Later individual file events survive the original cutoff.
        let revision = try scalarInt64(
            "SELECT max(revision) FROM dirty_paths WHERE path IN (?1, ?2)",
            strings: [path, saved.target]
        ) ?? 0
        return revision <= saved.token.dirtyCutoff ? saved : nil
    }

    private func writeCheckpoint(_ checkpoint: FileSearchScanCheckpoint) throws {
        let data = try JSONEncoder().encode(checkpoint)
        // Older builds must restart a walk whose proof or pending changes
        // they cannot read. Previously sealed checkpoints remain compatible.
        let prefix = checkpoint.token.reuseGeneration == nil ? "" :
            (checkpoint.hasChangesTable == true ? "changes:" : "ranges:")
        try execute("UPDATE roots SET scan_checkpoint = ?2 WHERE root_path = ?1",
                    bindings: [.text(checkpoint.token.rootPath), .text(prefix + String(decoding: data, as: UTF8.self))])
    }

    func upsert(
        _ items: [FileSearchItem], in token: FileSearchRootGeneration,
        checkpoint: FileSearchScanCheckpoint?
    ) throws {
        try transaction {
            try validate(token)
            try saveProgress(checkpoint, token: token)
            guard !items.isEmpty else { return }
            // Prepare the insert only for a changed item.
            var insert: OpaquePointer?
            var matches: [String] = []
            defer { if let insert { sqlite3_finalize(insert) } }
            // Record only a path for unchanged documents. Never skip alias
            // generation for app bundles or infer equality from mtime alone.
            let retain = try token.reuseGeneration.map { _ in
                try prepare("""
                    SELECT 1 FROM entries
                    WHERE root_path = ?1 AND generation = ?2 AND path = ?3
                        AND display_name = ?4 AND kind = ?5 AND type_description = ?6
                        AND is_hidden = ?7 AND file_size IS ?8 AND created_at IS ?9
                        AND modified_at IS ?10 AND last_opened_at IS ?11
                        AND application_version IS NULL AND normalized_aliases = ''
                        AND NOT EXISTS (SELECT 1 FROM entries AS staged
                                        WHERE staged.root_path = ?1 AND staged.generation = ?12 AND staged.path = ?3)
                    """)
            }
            defer { if let retain { sqlite3_finalize(retain) } }
            // sqlite3_reset preserves bound values. Root and generations
            // are constant for this entire transaction.
            if let retain, let active = token.reuseGeneration {
                try bind([.text(token.rootPath), .int64(active)], to: retain)
                try bind([.int64(token.generation)], to: retain, startingAt: 12)
            }
            for item in items {
                if let retain, item.kind != .application,
                   item.searchAliases.isEmpty, item.applicationVersion == nil {
                    sqlite3_reset(retain)
                    try bind([
                        .text(item.id), .text(item.displayName),
                        .int64(Int64(item.kind.rawValue)), .text(item.typeDescription),
                        .int64(item.isHidden ? 1 : 0), item.fileSize.map(SQLiteBinding.int64) ?? .null,
                        item.createdAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                        item.modifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                        item.lastOpenedAt.map { .double($0.timeIntervalSince1970) } ?? .null
                    ], to: retain, startingAt: 3)
                    let status = sqlite3_step(retain)
                    if status == SQLITE_ROW {
                        matches.append(item.id)
                        continue
                    }
                    guard status == SQLITE_DONE else { throw sqliteError() }
                }
                try insertEntry(item, root: token.rootPath, generation: token.generation, statement: &insert)
            }
            if let retain { sqlite3_reset(retain) }
            try retainMatches(matches, in: token, compact: checkpoint != nil)
        }
    }

    private func insertEntry(
        _ item: FileSearchItem, root: String, generation: Int64, statement insert: inout OpaquePointer?,
        staging: Bool = false
    ) throws {
        if insert == nil {
            let table = staging ? "scan_changes" : "entries"
            insert = try prepare("""
                INSERT OR REPLACE INTO \(table)(
                    root_path, generation, path, display_name, kind,
                    type_description, is_hidden, file_size, created_at,
                    modified_at, last_opened_at, application_version,
                    normalized_name, normalized_path, compact_pinyin,
                    pinyin_initials, word_initials, normalized_aliases,
                    compact_alias_pinyin, alias_pinyin_initials, alias_word_initials
                ) VALUES(
                    ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9,
                    ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17,
                    ?18, ?19, ?20, ?21
                )
                """)
        }
        guard let statement = insert else { throw sqliteError() }
        let prepared = FileSearchPreparedItem(item: item)
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        try bind([
            .text(root),
            .int64(generation),
            .text(item.id),
            .text(item.displayName),
            .int64(Int64(item.kind.rawValue)),
            .text(item.typeDescription),
            .int64(item.isHidden ? 1 : 0),
            item.fileSize.map(SQLiteBinding.int64) ?? .null,
            item.createdAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            item.modifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            item.lastOpenedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            item.applicationVersion.map(SQLiteBinding.text) ?? .null,
            .text(prepared.normalizedName),
            .text(prepared.normalizedPath),
            .text(prepared.compactPinyin),
            .text(prepared.pinyinInitials),
            .text(prepared.wordInitials),
            .text(prepared.normalizedAliasNames),
            .text(prepared.compactAliasPinyin),
            .text(prepared.aliasPinyinInitials),
            .text(prepared.aliasWordInitials)
        ], to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw sqliteError()
        }
    }

    /// Every key in this batch has already matched an active row. A range
    /// can stand for the exact set only if the keys are distinct and the
    /// database contains no other row between its endpoints. The DFS order
    /// alone cannot prove this (e.g. "a-b" precedes "a/child" in SQLite).
    private func retainMatches(
        _ paths: [String], in token: FileSearchRootGeneration, compact: Bool
    ) throws {
        guard !paths.isEmpty, let active = token.reuseGeneration else { return }
        let minimum = 16
        var single: OpaquePointer?
        var range: OpaquePointer?
        defer {
            if let single { sqlite3_finalize(single) }
            if let range { sqlite3_finalize(range) }
        }
        func save(_ keys: ArraySlice<String>) throws {
            if compact, keys.count >= minimum,
               let first = keys.first, let last = keys.last {
                if range == nil {
                    // Stop after one extra key even if the range has a large
                    // gap. Disjoint intervals permit one predecessor lookup.
                    range = try prepare("""
                        INSERT INTO scan_ranges(root_path, generation, path, last_path)
                        SELECT ?1, ?2, ?3, ?4
                        WHERE (SELECT count(*) FROM (
                            SELECT 1 FROM entries WHERE root_path = ?1 AND generation = ?5
                              AND path BETWEEN ?3 AND ?4 LIMIT ?6 + 1
                        )) = ?6 AND COALESCE((
                            SELECT last_path < ?3 FROM scan_ranges
                            WHERE root_path = ?1 AND generation = ?2 AND path <= ?4
                            ORDER BY path DESC LIMIT 1
                        ), 1)
                        """)
                }
                guard let range else { throw sqliteError() }
                sqlite3_reset(range)
                try bind([.text(token.rootPath), .int64(token.generation), .text(first), .text(last),
                          .int64(active), .int64(Int64(keys.count))], to: range)
                guard sqlite3_step(range) == SQLITE_DONE else { throw sqliteError() }
                if sqlite3_changes(try requireDatabase()) == 1 { return }
                // A deleted or changed item must not invalidate a whole batch.
                let half = keys.count / 2
                try save(keys.prefix(half))
                try save(keys.dropFirst(half))
                return
            }
            if single == nil {
                // A duplicate path may already have been staged with newer
                // metadata later in this same batch.
                single = try prepare("""
                    INSERT OR IGNORE INTO scan_retained(root_path, path)
                    SELECT ?1, ?3 WHERE NOT EXISTS (
                        SELECT 1 FROM entries WHERE root_path = ?1 AND generation = ?2 AND path = ?3
                    )
                    """)
                if let single { try bind([.text(token.rootPath), .int64(token.generation)], to: single) }
            }
            guard let single else { throw sqliteError() }
            for path in keys {
                sqlite3_reset(single)
                try bind([.text(path)], to: single, startingAt: 3)
                guard sqlite3_step(single) == SQLITE_DONE else { throw sqliteError() }
            }
        }
        guard compact, paths.count >= minimum else { return try save(paths[...]) }
        // SQLite uses byte equality, not Swift's Unicode canonical equivalence.
        var ordered = paths.sorted { FileSearchPathOrder.compare($0, $1) < 0 }
        var previous: String?
        ordered.removeAll { key in
            defer { previous = key }
            return previous.map { FileSearchPathOrder.compare($0, key) == 0 } ?? false
        }
        try save(ordered[...])
    }

    /// Use the same membership test for publication, subtree counts and
    /// inaccessible descendants. Parameters are internal SQL aliases only.
    private static func unretained(_ row: String, generation: String) -> String {
        """
        NOT EXISTS (SELECT 1 FROM scan_retained k
                    WHERE k.root_path = \(row).root_path AND k.path = \(row).path)
        AND COALESCE((
            SELECT k.last_path < \(row).path FROM scan_ranges k
            WHERE k.root_path = \(row).root_path AND k.generation = \(generation) AND k.path <= \(row).path
            ORDER BY k.path DESC LIMIT 1
        ), 1)
        """
    }

    // A later staged change wins over a previous batch's retained key.
    private static let replacedRows = """
        ((\(unretained("entries", generation: "?4")))
         OR EXISTS (SELECT 1 FROM entries staged WHERE staged.root_path = entries.root_path
                    AND staged.generation = ?4 AND staged.path = entries.path)
         OR EXISTS (SELECT 1 FROM scan_changes c WHERE c.root_path = entries.root_path
                    AND c.generation = ?4 AND c.path = entries.path AND c.normalized_name IS NOT NULL))
        """

    /// Copy only previously committed metadata under an unreadable descendant.
    /// Paging keeps this work cancellable/budgeted by the caller. New readable
    /// entries win, explicit exclusions still apply, and no filesystem access
    /// or broader authorization is implied by preserving existing metadata.
    func preserveCommittedEntries(
        under path: String,
        excluding excludedPaths: [String],
        excludeDevelopmentCaches: Bool = false,
        in token: FileSearchRootGeneration,
        afterPath: String?,
        limit: Int
    ) throws -> FileSearchPreservedEntryBatch {
        guard path.hasPrefix(token.rootPath + "/") else {
            throw FileSearchIndexStoreError.unavailable("Cannot preserve entries outside the indexed root")
        }
        let batchLimit = min(max(0, limit), 512)
        return try transaction {
            try validate(token)
            var bindings: [SQLiteBinding] = [
                .text(token.rootPath), .int64(token.generation), .text(path),
                .text(path + "0"), afterPath.map(SQLiteBinding.text) ?? .null,
                .int64(Int64(batchLimit + 1))
            ]
            var exclusions = ""
            for excluded in Set(excludedPaths).sorted() {
                bindings.append(.text(excluded))
                let parameter = "?\(bindings.count)"
                exclusions += " AND NOT (source.path = \(parameter) OR substr(source.path, 1, length(\(parameter)) + 1) = \(parameter) || '/')"
            }
            if excludeDevelopmentCaches {
                // Filter before LIMIT and reuse the same predicate for copying.
                // A trailing slash matches both the cache itself and its children.
                for directory in FileSearchExclusionPolicy.cacheDirectories {
                    bindings.append(.text(directory + "/"))
                    exclusions += " AND instr(source.path || '/', ?\(bindings.count)) = 0"
                }
            }
            // '/' sorts immediately before '0' under SQLite's BINARY collation.
            // The bounded path range enables keyset paging without LIKE escaping
            // bugs for directory names containing %, _ or non-ASCII characters.
            let selection = """
            FROM entries AS source
            WHERE source.root_path = ?1
              AND source.generation = (SELECT active_generation FROM roots WHERE root_path = ?1)
              AND source.path >= ?3 AND source.path < ?4
              AND (source.path = ?3 OR substr(source.path, 1, length(?3) + 1) = ?3 || '/')
              AND (?5 IS NULL OR source.path > ?5)
              AND NOT EXISTS (
                SELECT 1 FROM entries AS staged
                WHERE staged.root_path = ?1 AND staged.generation = ?2 AND staged.path = source.path
              )
              AND (\(Self.unretained("source", generation: "?2")))
              \(exclusions)
            ORDER BY source.path LIMIT ?6
            """
            let statement = try prepare("SELECT source.path, source.kind " + selection)
            defer { sqlite3_finalize(statement) }
            try bind(bindings, to: statement)
            var entries: [FileSearchPreservedEntry] = []
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                guard let path = columnText(statement, index: 0),
                      let kind = FileSearchItemKind(rawValue: Int(sqlite3_column_int(statement, 1))) else {
                    throw FileSearchIndexStoreError.unavailable("Invalid preserved index entry")
                }
                entries.append(FileSearchPreservedEntry(path: path, kind: kind))
                step = sqlite3_step(statement)
            }
            guard step == SQLITE_DONE else { throw sqliteError() }
            let hasMore = entries.count > batchLimit
            if hasMore { entries.removeLast() }
            guard !entries.isEmpty else { return FileSearchPreservedEntryBatch(hasMore: hasMore) }
            try Task.checkCancellation()
            bindings[5] = .int64(Int64(entries.count))
            // Previously preserved rows are excluded on the next call. Keep
            // the checkpoint totals in the same transaction as those rows.
            if var saved = try checkpoint(forRoot: token.rootPath), saved.token == token {
                saved.indexed += entries.count
                for entry in entries { saved.statistics.record(entry.kind) }
                try writeCheckpoint(saved)
            }
            if token.reuseGeneration != nil {
                try execute("INSERT INTO scan_retained SELECT source.root_path, source.path " + selection,
                            bindings: bindings)
                return FileSearchPreservedEntryBatch(entries: entries, hasMore: hasMore)
            }
            let columns = """
            path, display_name, kind, type_description, is_hidden, file_size,
            created_at, modified_at, last_opened_at, application_version,
            normalized_name, normalized_path, compact_pinyin, pinyin_initials,
            word_initials, normalized_aliases, compact_alias_pinyin,
            alias_pinyin_initials, alias_word_initials
            """
            try execute(
                "INSERT INTO entries(root_path, generation, \(columns)) SELECT source.root_path, ?2, \(columns) " + selection,
                bindings: bindings
            )
            return FileSearchPreservedEntryBatch(entries: entries, hasMore: hasMore)
        }
    }

    /// Full publication can skip entire verified intervals. Walk their
    /// endpoints once and seek directly to each uncovered gap in the primary
    /// key. Retained single keys can still occur in any of those gaps.
    private func deleteUnretainedRows(_ token: FileSearchRootGeneration, active: Int64) throws {
        let ranges = try prepare("""
            SELECT path, last_path FROM scan_ranges
            WHERE root_path = ?1 AND generation = ?2 ORDER BY path
            """)
        defer { sqlite3_finalize(ranges) }
        try bind([.text(token.rootPath), .int64(token.generation)], to: ranges)
        let deletion = """
            DELETE FROM entries WHERE root_path = ?1 AND generation = ?2 AND path > ?3
              AND NOT EXISTS (SELECT 1 FROM scan_retained k
                              WHERE k.root_path = ?1 AND k.path = entries.path)
            """
        let gap = try prepare(deletion + " AND path < ?4")
        defer { sqlite3_finalize(gap) }
        let root: [SQLiteBinding] = [.text(token.rootPath), .int64(active)]
        try bind(root, to: gap)
        var lower = "" // Every indexed path is absolute.
        while true {
            let step = sqlite3_step(ranges)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let first = columnText(ranges, index: 0),
                  let last = columnText(ranges, index: 1) else { throw sqliteError() }
            sqlite3_reset(gap)
            try bind([.text(lower), .text(first)], to: gap, startingAt: 3)
            guard sqlite3_step(gap) == SQLITE_DONE else { throw sqliteError() }
            lower = last
        }
        try execute(deletion, bindings: root + [.text(lower)])
    }

    private func mergeComparison(_ token: FileSearchRootGeneration, active: Int64,
                                 subtree: String? = nil) throws {
        guard token.reuseGeneration == active,
              try scalarInt64("SELECT active_generation FROM roots WHERE root_path = ?1",
                              strings: [token.rootPath]) == active else {
            throw FileSearchIndexStoreError.staleGeneration
        }
        let publish: [SQLiteBinding] = [.text(token.rootPath), .int64(token.generation), .int64(active)]
        if let subtree {
            try execute("""
                DELETE FROM entries WHERE root_path = ?1 AND generation = ?2
                  AND path >= ?3 AND path < ?3 || '0' AND (path = ?3 OR path >= ?3 || '/')
                  AND \(Self.replacedRows)
                """, bindings: [.text(token.rootPath), .int64(active), .text(subtree), .int64(token.generation)])
            try execute("UPDATE entries SET generation = ?3 WHERE root_path = ?1 AND generation = ?2",
                        bindings: publish)
        } else {
            try deleteUnretainedRows(token, active: active)
            // A later staged revision wins even inside a retained range.
            // The sole unique key is (root_path, generation, path).
            try execute("UPDATE OR REPLACE entries SET generation = ?3 WHERE root_path = ?1 AND generation = ?2",
                        bindings: publish)
        }
        try publishChanges(token, active: active)
        try clearRetainedPaths(token.rootPath)
    }

    func commitRootGeneration(
        _ token: FileSearchRootGeneration,
        statistics: FileSearchRootCommitStatistics = .init(),
        reachedLimit: Bool = false
    ) throws {
        try transaction {
            try validate(token)
            let recount = try discardOverriddenChanges(token)
            if let active = token.reuseGeneration {
                try mergeComparison(token, active: active)
            }
            let indexedApplications = try statistics.indexedApplications ?? publishedCount(
                token: token,
                kind: .application
            )
            let indexedFiles = try statistics.indexedFiles ?? publishedCount(
                token: token,
                kind: .file
            )
            let indexedFolders = try statistics.indexedFolders ?? publishedCount(
                token: token,
                kind: .folder
            )
            try execute(
                """
                UPDATE roots SET
                    active_generation = ?2,
                    staging_generation = NULL, scan_checkpoint = NULL,
                    last_success = ?3,
                    skipped_generated = ?4,
                    inaccessible = ?5,
                    reached_limit = ?6,
                    indexed_applications = ?7,
                    indexed_files = ?8,
                    indexed_folders = ?9
                WHERE root_path = ?1
                """,
                bindings: [
                    .text(token.rootPath),
                    .int64(token.reuseGeneration ?? token.generation),
                    .double(Date().timeIntervalSince1970),
                    .int64(Int64(statistics.skippedGeneratedDirectories)),
                    .int64(Int64(statistics.inaccessibleLocations)),
                    .int64(reachedLimit ? 1 : 0),
                    .int64(Int64(indexedApplications)),
                    .int64(Int64(indexedFiles)),
                    .int64(Int64(indexedFolders))
                ]
            )
            if recount { try refreshCommittedCounts(token.rootPath) }
            try execute(
                """
                DELETE FROM dirty_paths
                WHERE revision <= ?2
                  AND (path = ?1 OR substr(path, 1, length(?1) + 1) = ?1 || '/')
                  AND NOT EXISTS (
                    SELECT 1 FROM roots nested WHERE nested.root_path <> ?1
                      AND substr(nested.root_path, 1, length(?1) + 1) = ?1 || '/'
                      AND (dirty_paths.path = nested.root_path
                        OR substr(dirty_paths.path, 1, length(nested.root_path) + 1) = nested.root_path || '/')
                  )
                """,
                bindings: [.text(token.rootPath), .int64(token.dirtyCutoff)]
            )
        }
    }

    func abortRootGeneration(_ token: FileSearchRootGeneration) throws {
        try transaction {
            let staging = try scalarInt64(
                "SELECT staging_generation FROM roots WHERE root_path = ?1",
                strings: [token.rootPath]
            )
            guard staging == token.generation else { return }
            try clearRetainedPaths(token.rootPath)
            try execute(
                "UPDATE roots SET staging_generation = NULL, scan_checkpoint = NULL WHERE root_path = ?1",
                bindings: [.text(token.rootPath)]
            )
        }
    }

    func query(_ request: FileSearchRequest) throws -> FileSearchIndexQueryResult {
        let queryDatabase = try requireQueryDatabase()
        let queryBudget = FileSearchSQLiteQueryBudget(timeLimit: queryTimeLimit)
        return try cancellableReadTransaction(
            on: queryDatabase,
            budget: queryBudget
        ) {
            try Task.checkCancellation()
            let metadata = try metadata(on: queryDatabase)
            guard metadata.committedRootCount > 0 else {
                return FileSearchIndexQueryResult(results: [], metadata: metadata, isQueryPartial: false)
            }

            let normalized = FileSearchMatcher.normalize(request.query)
            let compact = normalized.replacingOccurrences(of: " ", with: "")
            let kinds: [FileSearchItemKind]
            switch request.category {
            case .all: kinds = FileSearchItemKind.allCases
            case .applications: kinds = [.application]
            case .files: kinds = [.file]
            case .folders: kinds = [.folder]
            }

            queryBudget.activateDeadline()
            var candidates: [FileSearchPreparedItem] = []
            let candidateLimit = min(max(request.limit * 16, 256), 2_048)
            // An empty range start also serves the initial page in index order.
            let prefixOnly = Self.shouldUseBoundedPrefixQuery(compactQuery: compact)
            for kind in kinds where !queryBudget.didExceedDeadline {
                try Task.checkCancellation()
                candidates.append(contentsOf: try queryPrefix(
                    column: "normalized_name", value: normalized, kind: kind,
                    limit: normalized.isEmpty || prefixOnly ? candidateLimit : request.limit,
                    includeHidden: request.includeHidden, database: queryDatabase, budget: queryBudget
                ))
            }
            if prefixOnly {
                // Individual range seeks avoid grouping and sorting an entire
                // kind when SQLite cannot combine the OR predicates efficiently.
                for kind in kinds where !queryBudget.didExceedDeadline {
                    for column in Self.otherPrefixColumns where !queryBudget.didExceedDeadline {
                        try Task.checkCancellation()
                        candidates.append(contentsOf: try queryPrefix(
                            column: column, value: compact, kind: kind, limit: request.limit,
                            includeHidden: request.includeHidden, database: queryDatabase, budget: queryBudget
                        ))
                    }
                }
            } else if !normalized.isEmpty {
                for kind in kinds where !queryBudget.didExceedDeadline {
                    try Task.checkCancellation()
                    candidates.append(contentsOf: try queryNameContains(
                        kind: kind, value: normalized, request: request,
                        database: queryDatabase, budget: queryBudget
                    ))
                }
                for kind in kinds where !queryBudget.didExceedDeadline {
                    try Task.checkCancellation()
                    candidates.append(contentsOf: try queryCandidates(
                        kind: kind,
                        normalizedQuery: normalized,
                        compactQuery: compact,
                        limit: candidateLimit,
                        includeHidden: request.includeHidden,
                        statistics: metadata.statistics,
                        database: queryDatabase,
                        budget: queryBudget
                    ))
                }
            }
            try Task.checkCancellation()
            var seenPaths = Set<String>()
            return FileSearchIndexQueryResult(
                results: FileSearchMatcher.rank(
                    candidates.lazy.filter { seenPaths.insert($0.item.id).inserted },
                    request: request
                ),
                metadata: metadata,
                isQueryPartial: queryBudget.didExceedDeadline
            )
        }
    }

    func metadata() throws -> FileSearchIndexMetadata {
        try metadata(on: requireQueryDatabase())
    }

    /// Exposes the effective writer limits for diagnostics and regression
    /// tests. Values come from SQLite itself rather than duplicated constants.
    func writerStorageConfiguration() throws -> (
        tempStore: Int, cacheSize: Int, pageSize: Int, spillPages: Int
    ) {
        let database = try requireDatabase()
        return (
            tempStore: Int(try scalarInt64("PRAGMA temp_store", database: database) ?? -1),
            cacheSize: Int(try scalarInt64("PRAGMA cache_size", database: database) ?? 0),
            pageSize: Int(try scalarInt64("PRAGMA main.page_size", database: database) ?? 0),
            spillPages: Int(try scalarInt64("PRAGMA main.cache_spill", database: database) ?? 0)
        )
    }

    private func metadata(on database: OpaquePointer) throws -> FileSearchIndexMetadata {
        let committedRootCount = Int(try scalarInt64(
            "SELECT count(*) FROM roots WHERE active_generation IS NOT NULL",
            database: database
        ) ?? 0)
        let indexingRootCount = Int(try scalarInt64(
            "SELECT count(*) FROM roots WHERE staging_generation IS NOT NULL",
            database: database
        ) ?? 0)
        let dirtyPathCount = Int(try scalarInt64(
            "SELECT count(*) FROM dirty_paths",
            database: database
        ) ?? 0)

        var statistics = FileSearchStatistics()
        let rootStatistics = try rows(
            """
            SELECT
                coalesce(sum(indexed_applications), 0),
                coalesce(sum(indexed_files), 0),
                coalesce(sum(indexed_folders), 0),
                coalesce(sum(skipped_generated), 0),
                coalesce(sum(inaccessible), 0),
                coalesce(max(reached_limit), 0),
                max(last_success)
            FROM roots WHERE active_generation IS NOT NULL
            """,
            database: database
        ).first
        statistics.indexedApplications = Int(rootStatistics?[0].int64 ?? 0)
        statistics.indexedFiles = Int(rootStatistics?[1].int64 ?? 0)
        statistics.indexedFolders = Int(rootStatistics?[2].int64 ?? 0)
        statistics.skippedGeneratedDirectories = Int(rootStatistics?[3].int64 ?? 0)
        statistics.inaccessibleLocations = Int(rootStatistics?[4].int64 ?? 0)
        let globalLimitReached = try scalarInt64(
            "SELECT int_value FROM index_state WHERE key = 'global_limit_reached'",
            database: database
        ) == 1
        let reachedLimit = rootStatistics?[5].int64 == 1 || globalLimitReached
        let lastSuccess = rootStatistics?[6].double.map(Date.init(timeIntervalSince1970:))

        let phase: FileSearchIndexPhase
        if committedRootCount == 0 {
            phase = indexingRootCount > 0 ? .indexingFiles : .idle
        } else {
            phase = reachedLimit ? .limited : .ready
        }
        return FileSearchIndexMetadata(
            phase: phase,
            statistics: statistics,
            committedRootCount: committedRootCount,
            indexingRootCount: indexingRootCount,
            dirtyPathCount: dirtyPathCount,
            lastSuccessfulIndexAt: lastSuccess
        )
    }

    func rootStatuses() throws -> [FileSearchRootIndexStatus] {
        let statement = try prepare(
            """
            SELECT
                root_path,
                active_generation IS NOT NULL,
                staging_generation IS NOT NULL,
                indexed_applications + indexed_files + indexed_folders,
                last_success,
                inaccessible,
                reached_limit
            FROM roots
            ORDER BY root_path COLLATE NOCASE
            """
        )
        defer { sqlite3_finalize(statement) }

        var result: [FileSearchRootIndexStatus] = []
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            if let rootPath = columnText(statement, index: 0) {
                result.append(FileSearchRootIndexStatus(
                    rootPath: rootPath,
                    hasCommittedGeneration: sqlite3_column_int(statement, 1) != 0,
                    isIndexing: sqlite3_column_int(statement, 2) != 0,
                    indexedItemCount: Int(sqlite3_column_int64(statement, 3)),
                    lastSuccessfulIndexAt: optionalDate(statement, index: 4),
                    inaccessibleLocationCount: Int(sqlite3_column_int64(statement, 5)),
                    reachedLimit: sqlite3_column_int(statement, 6) != 0
                ))
            }
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            throw sqliteError()
        }
        return result
    }

    func committedItemCount(excludingRootPath: String? = nil) throws -> Int {
        let sql = """
        SELECT coalesce(sum(
            indexed_applications + indexed_files + indexed_folders
        ), 0)
        FROM roots
        WHERE active_generation IS NOT NULL
        \(excludingRootPath == nil ? "" : "AND root_path <> ?1")
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        if let excludingRootPath {
            try bind([.text(excludingRootPath)], to: statement)
        }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw sqliteError()
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Cheap foreground mutation. No filesystem reads are performed.
    /// UI operations use another connection. Preserve their precedence over
    /// prefetched metadata, including a batch still outside the writer actor.
    /// Mark only overlapping walks. The marker survives a crash and resume.
    private func invalidateScannedChanges(at path: String, recursive: Bool = true) throws {
        try execute("""
            INSERT INTO scan_overrides(root_path,generation,path,recursive)
            SELECT root_path, staging_generation, ?1, ?2 FROM roots
            WHERE staging_generation IS NOT NULL AND (
                root_path = '/' OR root_path = ?1 OR substr(?1,1,length(root_path)+1) = root_path || '/'
                OR (?2 AND substr(root_path,1,length(?1)+1) = ?1 || '/'))
            ON CONFLICT(root_path,path) DO UPDATE SET generation=excluded.generation,
                recursive=max(recursive,excluded.recursive)
            """, bindings: [.text(path), .int64(recursive ? 1 : 0)])
    }

    private func discardOverriddenChanges(_ token: FileSearchRootGeneration) throws -> Bool {
        let scope: [SQLiteBinding] = [.text(token.rootPath), .int64(token.generation)]
        let overrides = try rows("SELECT path, recursive FROM scan_overrides WHERE root_path=?1 AND generation=?2",
                                 bindings: scope)
        for row in overrides {
            guard let path = row[0].text else { throw sqliteError() }
            let range = row[1].int64 == 1
                ? "path >= ?3 AND path < ?3 || '0' AND (path = ?3 OR path >= ?3 || '/')"
                : "path = ?3"
            for table in ["entries", "scan_changes"] {
                try execute("DELETE FROM \(table) WHERE root_path=?1 AND generation=?2 AND \(range)",
                            bindings: scope + [.text(path)])
            }
        }
        if !overrides.isEmpty {
            try execute("DELETE FROM scan_overrides WHERE root_path=?1 AND generation=?2", bindings: scope)
        }
        return !overrides.isEmpty
    }

    func removePath(_ url: URL, includingDescendants: Bool = true) throws {
        let path = url.standardizedFileURL.path
        try transaction {
            try invalidateScannedChanges(at: path, recursive: includingDescendants)
            let suffix = includingDescendants
                ? " OR substr(path, 1, length(?1) + 1) = ?1 || '/'"
                : ""
            let affected = try rows("SELECT DISTINCT root_path FROM entries WHERE path = ?1\(suffix)", bindings: [.text(path)])
            try execute(
                "DELETE FROM entries WHERE path = ?1\(suffix)",
                bindings: [.text(path)]
            )
            try insertDirtyPath(path)
            for row in affected { if let root = row[0].text { try refreshCommittedCounts(root) } }
        }
    }

    /// A move can add keys between previously verified endpoints. Restore
    /// individual markers only for the affected ranges before changing keys.
    private func expandRetainedRanges(overlapping path: String) throws {
        let overlap = "path < ?1 || '0' AND last_path >= ?1"
        try execute("""
            INSERT OR IGNORE INTO scan_retained(root_path, path)
            SELECT e.root_path, e.path FROM (SELECT * FROM scan_ranges WHERE \(overlap)) k
            JOIN roots r ON r.root_path = k.root_path AND r.staging_generation = k.generation
            JOIN entries e ON e.root_path = k.root_path AND e.generation = r.active_generation
                           AND e.path BETWEEN k.path AND k.last_path
            """, bindings: [.text(path)])
        try execute("DELETE FROM scan_ranges WHERE \(overlap)", bindings: [.text(path)])
    }

    /// Rewrites already indexed rows after a successful move. It never walks
    /// the destination tree; any later divergence is handled by the scheduled
    /// background generation.
    func movePathPrefix(from sourceURL: URL, to destinationURL: URL) throws {
        let source = sourceURL.standardizedFileURL.path
        let destination = destinationURL.standardizedFileURL.path
        guard source != destination else { return }
        try transaction {
            try invalidateScannedChanges(at: source)
            try invalidateScannedChanges(at: destination)
            try expandRetainedRanges(overlapping: destination)
            let affected = try rows("""
                SELECT DISTINCT root_path FROM entries
                WHERE path = ?1 OR substr(path, 1, length(?1) + 1) = ?1 || '/'
                   OR path = ?2 OR substr(path, 1, length(?2) + 1) = ?2 || '/'
                """, bindings: [.text(source), .text(destination)])
            let sourceRoot = try scalarText(
                """
                SELECT root_path FROM entries
                WHERE path = ?1 OR substr(path, 1, length(?1) + 1) = ?1 || '/'
                ORDER BY length(path) ASC LIMIT 1
                """,
                strings: [source]
            )
            try execute(
                "DELETE FROM entries WHERE path = ?1 OR substr(path, 1, length(?1) + 1) = ?1 || '/'",
                bindings: [.text(destination)]
            )
            if let sourceRoot,
               destination == sourceRoot || destination.hasPrefix(sourceRoot + "/") {
                try execute(
                    """
                    UPDATE OR REPLACE entries SET
                        path = ?2 || substr(path, length(?1) + 1),
                        normalized_path = lower(?2 || substr(path, length(?1) + 1))
                    WHERE path = ?1 OR substr(path, 1, length(?1) + 1) = ?1 || '/'
                    """,
                    bindings: [.text(source), .text(destination)]
                )
            } else {
                // A destination outside the source's authorized root must not
                // remain searchable under the old root permission. The next
                // scheduled pass may add it only if another retained root
                // actually authorizes that destination.
                try execute(
                    "DELETE FROM entries WHERE path = ?1 OR substr(path, 1, length(?1) + 1) = ?1 || '/'",
                    bindings: [.text(source)]
                )
            }
            try insertDirtyPath(source)
            try insertDirtyPath(destination)
            for row in affected { if let root = row[0].text { try refreshCommittedCounts(root) } }
        }
    }

    func markDirty(_ url: URL) throws {
        try insertDirtyPath(url.standardizedFileURL.path)
    }

    /// Cursor and dirty paths advance atomically: a crash may replay work but
    /// cannot acknowledge filesystem events that have not reached SQLite.
    func recordFileEvents(_ urls: [URL], cursor: UInt64, wrapped: Bool = false) throws {
        try transaction {
            // One revision per delivery is sufficient: the batch and cursor
            // commit together. Do not discard paths when event IDs wrap.
            if urls.isEmpty, let saved = try fileEventCursor(), cursor <= saved { return }
            if !urls.isEmpty {
                let revision = try nextDirtyRevision()
                let statement = try prepare("""
                    INSERT INTO dirty_paths(path, revision) VALUES(?1, ?2)
                    ON CONFLICT(path) DO UPDATE SET revision = excluded.revision
                    """)
                defer { sqlite3_finalize(statement) }
                for url in urls {
                    sqlite3_reset(statement)
                    try bind([.text(url.standardizedFileURL.path), .int64(revision)], to: statement)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
                }
            }
            let next = wrapped && !urls.isEmpty ? "excluded.int_value" : "max(int_value, excluded.int_value)"
            try execute("""
                INSERT INTO index_state(key, int_value) VALUES('event_cursor', ?1)
                ON CONFLICT(key) DO UPDATE SET int_value = \(next)
                """, bindings: [.int64(Int64(clamping: cursor))])
        }
    }

    func fileEventCursor() throws -> UInt64? {
        try scalarInt64("SELECT int_value FROM index_state WHERE key = 'event_cursor'")
            .map { UInt64(max(0, $0)) }
    }

    func committedItemCount(under path: String, rootPath: String) throws -> Int {
        Int(try scalarInt64("""
            SELECT count(*) FROM entries e JOIN roots r ON r.root_path = e.root_path
            WHERE e.root_path = ?1 AND e.generation = r.active_generation
              AND e.path >= ?2 AND e.path < ?2 || '0'
              AND (e.path = ?2 OR e.path >= ?2 || '/')
            """, strings: [rootPath, path]) ?? 0)
    }

    /// Evict only cached non-application metadata, never filesystem content.
    /// Broad roots yield first; restricted roots are never used as donors.
    func reclaimFileEntries(excludingRootPath: String, limit: Int) throws -> Int {
        try transaction {
            let victims = try rows("""
                SELECT e.path, e.root_path, e.generation FROM entries e JOIN roots r ON r.root_path = e.root_path
                WHERE e.generation = r.active_generation AND e.kind <> ?1
                  AND e.root_path <> ?2 AND r.staging_generation IS NULL AND r.inaccessible = 0
                ORDER BY length(e.root_path), e.path DESC LIMIT ?3
                """, bindings: [.int64(Int64(FileSearchItemKind.application.rawValue)),
                                 .text(excludingRootPath), .int64(Int64(min(512, max(0, limit))))])
            var affected = Set<String>()
            for row in victims {
                guard let path = row[0].text, let root = row[1].text, let generation = row[2].int64 else { continue }
                try execute("DELETE FROM entries WHERE root_path = ?1 AND generation = ?2 AND path = ?3",
                            bindings: [.text(root), .int64(generation), .text(path)])
                affected.insert(root)
            }
            for root in affected {
                try refreshCommittedCounts(root)
                try execute("UPDATE roots SET reached_limit = 1 WHERE root_path = ?1", bindings: [.text(root)])
            }
            if !victims.isEmpty { try setGlobalLimitReachedInTransaction() }
            return victims.count
        }
    }

    private func setGlobalLimitReachedInTransaction() throws {
        try execute("INSERT INTO index_state(key, int_value) VALUES('global_limit_reached', 1) ON CONFLICT(key) DO UPDATE SET int_value = 1")
    }

    private func refreshCommittedCounts(_ root: String) throws {
        try execute("""
            UPDATE roots SET
              indexed_applications = (SELECT count(*) FROM entries WHERE root_path = ?1 AND generation = roots.active_generation AND kind = 0),
              indexed_files = (SELECT count(*) FROM entries WHERE root_path = ?1 AND generation = roots.active_generation AND kind = 1),
              indexed_folders = (SELECT count(*) FROM entries WHERE root_path = ?1 AND generation = roots.active_generation AND kind = 2)
            WHERE root_path = ?1
            """, bindings: [.text(root)])
    }

    /// Publish just one changed subtree, keeping unrelated rows and generation
    /// stable. Revision cutoffs preserve events arriving while it is scanned.
    func commitSubtreeGeneration(_ token: FileSearchRootGeneration, path: String) throws {
        guard path != token.rootPath, path.hasPrefix(token.rootPath + "/") else {
            throw FileSearchIndexStoreError.staleGeneration
        }
        try transaction {
            try validate(token)
            guard let active = try scalarInt64("SELECT active_generation FROM roots WHERE root_path = ?1", strings: [token.rootPath]) else {
                throw FileSearchIndexStoreError.staleGeneration
            }
            // Force a bounded primary-key range even for exact-path updates.
            // OR alone lets SQLite visit every item in the active generation.
            let subtree = "path >= ?3 AND path < ?3 || '0' AND (path = ?3 OR path >= ?3 || '/')"
            _ = try discardOverriddenChanges(token)
            let parameters: [SQLiteBinding] = [.text(token.rootPath), .int64(active), .text(path)]
            let delta = try rows("""
                SELECT coalesce(sum(change * (kind = 0)), 0),
                       coalesce(sum(change * (kind = 1)), 0),
                       coalesce(sum(change * (kind = 2)), 0)
                FROM (
                    SELECT kind, -1 AS change FROM entries
                    WHERE root_path = ?1 AND generation = ?2 AND \(subtree)
                      AND \(Self.replacedRows)
                    UNION ALL
                    SELECT kind, 1 FROM entries WHERE root_path = ?1 AND generation = ?4
                    UNION ALL
                    SELECT kind, 1 FROM scan_changes WHERE root_path = ?1 AND generation = ?4
                        AND normalized_name IS NOT NULL
                )
                """, bindings: parameters + [.int64(token.generation)])
            guard let counts = delta.first else { throw sqliteError() }
            if token.reuseGeneration != nil {
                try mergeComparison(token, active: active, subtree: path)
            } else {
                try execute("DELETE FROM entries WHERE root_path = ?1 AND generation = ?2 AND \(subtree)",
                            bindings: parameters)
                try execute("UPDATE entries SET generation = ?3 WHERE root_path = ?1 AND generation = ?2",
                            bindings: [.text(token.rootPath), .int64(token.generation), .int64(active)])
            }
            try execute("""
                UPDATE roots SET staging_generation = NULL, scan_checkpoint = NULL,
                    indexed_applications = indexed_applications + ?2,
                    indexed_files = indexed_files + ?3, indexed_folders = indexed_folders + ?4
                WHERE root_path = ?1
                """, bindings: [.text(token.rootPath)] + counts.map { .int64($0.int64 ?? 0) })
            try execute("""
                DELETE FROM dirty_paths WHERE revision <= ?2
                  AND (path = ?1 OR path >= ?1 || '/' AND path < ?1 || '0')
                  AND NOT EXISTS (
                    SELECT 1 FROM roots nested WHERE nested.root_path <> ?3
                      AND (nested.root_path = ?1 OR substr(nested.root_path, 1, length(?1) + 1) = ?1 || '/')
                      AND (dirty_paths.path = nested.root_path
                        OR substr(dirty_paths.path, 1, length(nested.root_path) + 1) = nested.root_path || '/')
                  )
                """, bindings: [.text(path), .int64(token.dirtyCutoff), .text(token.rootPath)])
        }
    }

    // These markers survive relaunch and never consume a later event.
    // Manual refreshes bypass this query and clear the marker on success.
    func deferRetry(_ url: URL, now: Date = Date()) throws {
        let path = url.standardizedFileURL.path
        if let reconciledRoots, !reconciledRoots.contains(where: {
            path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/")
        }) { return }
        try transaction {
            if try dirtyRevision(for: path) == nil { try insertDirtyPath(path) }
            try execute("""
                UPDATE dirty_paths SET retry_after = ?2 + min(86400, 1800 << min(6, failures)),
                    failures = min(7, failures + 1) WHERE path = ?1
                """, bindings: [.text(path), .int64(Int64(now.timeIntervalSince1970))])
        }
    }

    func postponeRetry(_ url: URL) throws { try deferRetry(url) }

    func isRetryDelayed(_ url: URL) throws -> Bool {
        try scalarInt64("SELECT retry_after > unixepoch() FROM dirty_paths WHERE path = ?1",
                        strings: [url.standardizedFileURL.path]) == 1
    }

    func readyDirtyPaths(limit: Int) throws -> [URL] {
        try dirtyPaths(limit: limit, readyOnly: true)
    }

    func dirtyPaths(limit: Int = 1_000) throws -> [URL] {
        try dirtyPaths(limit: limit, readyOnly: false)
    }

    private func dirtyPaths(limit: Int, readyOnly: Bool) throws -> [URL] {
        let condition = readyOnly ? "WHERE retry_after <= unixepoch()" : ""
        let statement = try prepare(
            "SELECT path FROM dirty_paths \(condition) ORDER BY CASE WHEN lower(path) LIKE '%.app' THEN 0 ELSE 1 END, revision ASC LIMIT ?1"
        )
        defer { sqlite3_finalize(statement) }
        try bind([.int64(Int64(max(1, min(limit, 10_000))))], to: statement)
        var result: [URL] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let path = columnText(statement, index: 0) {
                result.append(URL(fileURLWithPath: path))
            }
        }
        return result
    }

    func clearDirtyPaths(_ urls: [URL]) throws {
        guard !urls.isEmpty else { return }
        try transaction {
            let statement = try prepare("DELETE FROM dirty_paths WHERE path = ?1")
            defer { sqlite3_finalize(statement) }
            for url in urls {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                try bind([.text(url.standardizedFileURL.path)], to: statement)
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw sqliteError()
                }
            }
        }
    }

    func setGlobalLimitReached(_ reached: Bool) throws {
        guard (try scalarInt64("SELECT int_value FROM index_state WHERE key = 'global_limit_reached'") == 1) != reached else { return }
        try transaction {
            try execute(
                """
                INSERT INTO index_state(key, int_value)
                VALUES('global_limit_reached', ?1)
                ON CONFLICT(key) DO UPDATE SET int_value = excluded.int_value
                """,
                bindings: [.int64(reached ? 1 : 0)]
            )
        }
    }

    /// Deletes at most `limit` invisible rows. The background indexer invokes
    /// this between CPU-budget sleeps instead of doing an unbounded DELETE in
    /// the generation commit transaction.
    func purgeObsoleteEntries(
        for token: FileSearchRootGeneration,
        limit: Int
    ) throws -> Int {
        let changed = try executeChangeCount(
            """
            DELETE FROM entries
            WHERE (root_path, generation, path) IN (
                SELECT root_path, generation, path FROM entries
                WHERE root_path = ?1 AND generation < ?2
                  AND generation < (SELECT active_generation FROM roots WHERE root_path = ?1)
                LIMIT ?3
            )
            """,
            bindings: [
                .text(token.rootPath),
                .int64(token.generation),
                .int64(Int64(max(1, min(limit, FileSearchCleanup.maximumBatchSize))))
            ]
        )
        return changed
    }

    func purgeOrphanedEntries(limit: Int) throws -> Int {
        // Seek once per generation, even on a clean index. The previous LEFT
        // JOIN walked every live entry before processing a single file event.
        let victim: (String, Int64)? = try FileSearchCPUWork.measure {
            // SQLite implements tuple > with SeekGE and a filter. Seek to the
            // next integer directly or it still reads all rows of the live generation.
            var lowerBound: [SQLiteBinding] = [.text(""), .int64(0)]
            while let row = try rows("""
                SELECT root_path, generation FROM entries
                WHERE (root_path, generation) >= (?1, ?2)
                ORDER BY root_path, generation LIMIT 1
                """, bindings: lowerBound).first, let path = row[0].text, let generation = row[1].int64 {
                let live = try scalarInt64("""
                    SELECT 1 FROM roots WHERE root_path = ?1
                    AND (active_generation = ?2 OR staging_generation = ?2)
                    """, bindings: [.text(path), .int64(generation)])
                if live == nil { return (path, generation) }
                guard generation < Int64.max else { throw FileSearchIndexStoreError.staleGeneration }
                lowerBound = [.text(path), .int64(generation + 1)]
            }
            return nil
        }
        guard let (path, generation) = victim else { return 0 }
        return try executeChangeCount("""
            DELETE FROM entries WHERE root_path = ?1 AND generation = ?2 AND path IN (
                SELECT path FROM entries WHERE root_path = ?1 AND generation = ?2 LIMIT ?3
            )
            """, bindings: [.text(path), .int64(generation), .int64(Int64(max(1, min(limit, FileSearchCleanup.maximumBatchSize))))])
    }

    /// Removes committed metadata for roots that are no longer authorized and
    /// records newly authorized roots for the next incremental cycle. This is
    /// SQL-only; it never reads a filesystem location.
    func reconcileRoots(retaining rootURLs: [URL], revision: UInt64 = 0) throws {
        // A slow bookmark resolution must not undo a newer reconciliation.
        guard revision >= authorizationRevision else { throw CancellationError() }
        let retainedPaths = Set(rootURLs.map { $0.standardizedFileURL.path })
        try transaction {
            let existingRoots = try textValues("SELECT root_path FROM roots")
            for path in existingRoots where !retainedPaths.contains(path) {
                try execute(
                    "DELETE FROM roots WHERE root_path = ?1",
                    bindings: [.text(path)]
                )
            }

            let activeRoots = Set(try textValues(
                "SELECT root_path FROM roots WHERE active_generation IS NOT NULL"
            ))
            let dirtyPaths = try textValues("SELECT path FROM dirty_paths")
            let alreadyDirty = Set(dirtyPaths)
            for path in retainedPaths where !activeRoots.contains(path) && !alreadyDirty.contains(path) {
                try insertDirtyPath(path)
            }

            for dirtyPath in dirtyPaths where !retainedPaths.contains(where: {
                dirtyPath == $0 || dirtyPath.hasPrefix($0 + "/")
            }) {
                try execute(
                    "DELETE FROM dirty_paths WHERE path = ?1",
                    bindings: [.text(dirtyPath)]
                )
            }
        }
        reconciledRoots = retainedPaths
        authorizationRevision = revision
    }

    private static let candidateColumns = """
        SELECT
            e.path, e.display_name, e.kind, e.type_description, e.is_hidden,
            e.file_size, e.created_at, e.modified_at, e.last_opened_at,
            e.application_version, e.normalized_name, e.normalized_path,
            e.compact_pinyin, e.pinyin_initials, e.word_initials,
            e.normalized_aliases, e.compact_alias_pinyin,
            e.alias_pinyin_initials, e.alias_word_initials

        """

    private static let candidateSelect = candidateColumns + """
        FROM entries e
        JOIN roots r ON r.root_path = e.root_path
            AND r.active_generation = e.generation
        WHERE e.kind = ?1

        """

    private static let otherPrefixColumns = [
        "compact_pinyin", "pinyin_initials", "word_initials", "normalized_aliases",
        "compact_alias_pinyin", "alias_pinyin_initials", "alias_word_initials", "normalized_path"
    ]

    private func queryPrefix(
        column: String,
        value: String,
        kind: FileSearchItemKind,
        limit: Int,
        includeHidden: Bool,
        database: OpaquePointer,
        budget: FileSearchSQLiteQueryBudget
    ) throws -> [FileSearchPreparedItem] {
        // Only fixed column names are interpolated. User input is bound.
        let nonempty = column.contains("alias") ? "AND e.\(column) <> ''" : ""
        let sql = Self.candidateSelect + """
            \(nonempty)
            AND e.\(column) >= ?2 AND e.\(column) < ?3
            AND (?4 OR e.is_hidden = 0)
            ORDER BY e.\(column)
            LIMIT ?5
            """
        let statement = try prepare(sql, database: database)
        defer { sqlite3_finalize(statement) }
        try bind([
            .int64(Int64(kind.rawValue)),
            .text(value),
            .text(prefixUpperBound(for: value)),
            .int64(includeHidden ? 1 : 0),
            .int64(Int64(limit))
        ], to: statement)
        return try preparedItems(from: statement, database: database, budget: budget)
    }

    // A leading wildcard cannot seek a B-tree. Scan just the covering name
    // index and fetch the wide row by primary key only for literal hits.
    // Keep the scan streaming so a deadline never discards earlier matches.
    private func queryNameContains(
        kind: FileSearchItemKind,
        value: String,
        request: FileSearchRequest,
        database: OpaquePointer,
        budget: FileSearchSQLiteQueryBudget
    ) throws -> [FileSearchPreparedItem] {
        let sql = Self.candidateColumns + """
            FROM entries n INDEXED BY entries_name
            CROSS JOIN entries e USING(root_path, generation, path)
            JOIN roots r ON r.root_path = e.root_path AND r.active_generation = e.generation
            WHERE n.kind = ?1 AND instr(n.normalized_name, ?2) > 1
                AND (?3 OR e.is_hidden = 0)
            ORDER BY n.normalized_name
            LIMIT ?4
            """
        let statement = try prepare(sql, database: database)
        defer { sqlite3_finalize(statement) }
        try bind([
            .int64(Int64(kind.rawValue)), .text(value),
            .int64(request.includeHidden ? 1 : 0), .int64(Int64(request.limit))
        ], to: statement)
        return try preparedItems(from: statement, database: database, budget: budget)
    }

    private func queryCandidates(
        kind: FileSearchItemKind,
        normalizedQuery: String,
        compactQuery: String,
        limit: Int,
        includeHidden: Bool,
        statistics: FileSearchStatistics,
        database: OpaquePointer,
        budget: FileSearchSQLiteQueryBudget
    ) throws -> [FileSearchPreparedItem] {
        // For a dense kind, walk active generations in primary-key order
        // instead of looking up nearly every entry through a secondary index.
        let count: Int
        switch kind {
        case .application: count = statistics.indexedApplications
        case .file: count = statistics.indexedFiles
        case .folder: count = statistics.indexedFolders
        }
        let source = count > statistics.indexedItems / 2
            ? Self.candidateColumns + """
                FROM roots r CROSS JOIN entries e
                  ON e.root_path = r.root_path AND e.generation = r.active_generation
                WHERE e.kind = ?1

                """
            : Self.candidateSelect
        // The escaped subsequence pattern already allows arbitrary characters
        // (including spaces) between query characters. It subsumes both the
        // literal and space-stripped LIKEs. Paths still use literal matching.
        // Path deduplication happens once, across all candidate sources.
        let sql = source + """
            AND (?8 OR e.is_hidden = 0)
            AND (
                e.normalized_name LIKE ?4 ESCAPE '\\'
                OR e.compact_pinyin LIKE ?4 ESCAPE '\\'
                OR e.pinyin_initials LIKE ?4 ESCAPE '\\'
                OR e.word_initials LIKE ?4 ESCAPE '\\'
                OR (e.normalized_aliases <> '' AND (
                    e.normalized_aliases LIKE ?4 ESCAPE '\\'
                    OR e.compact_alias_pinyin LIKE ?4 ESCAPE '\\'
                    OR e.alias_pinyin_initials LIKE ?4 ESCAPE '\\'
                    OR e.alias_word_initials LIKE ?4 ESCAPE '\\'
                ))
                OR instr(e.normalized_path, ?5) > 0
            )
            ORDER BY
                CASE
                    WHEN e.normalized_name = ?5 THEN 0
                    WHEN replace(e.normalized_name, ' ', '') = ?6 THEN 0
                    WHEN e.normalized_name LIKE ?7 ESCAPE '\\' THEN 1
                    WHEN e.normalized_aliases LIKE ?2 ESCAPE '\\' THEN 1
                    WHEN e.compact_pinyin = ?6 THEN 2
                    WHEN e.compact_alias_pinyin LIKE ?3 ESCAPE '\\' THEN 2
                    WHEN e.pinyin_initials = ?6 THEN 3
                    WHEN e.alias_pinyin_initials LIKE ?3 ESCAPE '\\' THEN 3
                    WHEN e.word_initials = ?6 THEN 4
                    WHEN e.alias_word_initials LIKE ?3 ESCAPE '\\' THEN 4
                    ELSE 5
                END,
                length(e.normalized_name), e.normalized_name COLLATE NOCASE
            LIMIT ?9
            """
        let statement = try prepare(sql, database: database)
        defer { sqlite3_finalize(statement) }
        try bind([
            .int64(Int64(kind.rawValue)),
            .text("%\(escapeLike(normalizedQuery))%"),
            .text("%\(escapeLike(compactQuery))%"),
            .text(subsequenceLikePattern(compactQuery)),
            .text(normalizedQuery),
            .text(compactQuery),
            .text("\(escapeLike(normalizedQuery))%"),
            .int64(includeHidden ? 1 : 0),
            .int64(Int64(limit))
        ], to: statement)
        return try preparedItems(from: statement, database: database, budget: budget)
    }

    private func preparedItems(
        from statement: OpaquePointer,
        database: OpaquePointer,
        budget: FileSearchSQLiteQueryBudget
    ) throws -> [FileSearchPreparedItem] {
        var items: [FileSearchPreparedItem] = []
        while true {
            try Task.checkCancellation()
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            if result == SQLITE_INTERRUPT, budget.didExceedDeadline {
                // A read-only SELECT may safely keep rows already emitted.
                // The unprocessed tail is intentionally omitted this time.
                break
            }
            guard result == SQLITE_ROW else {
                throw queryError(for: result, database: database)
            }
            guard let path = columnText(statement, index: 0),
                  let name = columnText(statement, index: 1),
                  let itemKind = FileSearchItemKind(
                    rawValue: Int(sqlite3_column_int64(statement, 2))
                  ) else { continue }
            let item = FileSearchItem(
                url: URL(fileURLWithPath: path),
                displayName: name,
                kind: itemKind,
                typeDescription: columnText(statement, index: 3) ?? "",
                isHidden: sqlite3_column_int64(statement, 4) != 0,
                fileSize: optionalInt64(statement, index: 5),
                createdAt: optionalDate(statement, index: 6),
                modifiedAt: optionalDate(statement, index: 7),
                lastOpenedAt: optionalDate(statement, index: 8),
                applicationVersion: columnText(statement, index: 9)
            )
            items.append(FileSearchPreparedItem(
                item: item,
                normalizedName: columnText(statement, index: 10) ?? "",
                normalizedPath: columnText(statement, index: 11) ?? "",
                compactPinyin: columnText(statement, index: 12) ?? "",
                pinyinInitials: columnText(statement, index: 13) ?? "",
                wordInitials: columnText(statement, index: 14) ?? "",
                normalizedAliasNames: columnText(statement, index: 15) ?? "",
                compactAliasPinyin: columnText(statement, index: 16) ?? "",
                aliasPinyinInitials: columnText(statement, index: 17) ?? "",
                aliasWordInitials: columnText(statement, index: 18) ?? ""
            ))
        }
        return items
    }

    nonisolated static func shouldUseBoundedPrefixQuery(
        compactQuery: String
    ) -> Bool {
        compactQuery.count == 1
    }

    private func prefixUpperBound(for value: String) -> String {
        value + "\u{10FFFF}"
    }

    private func validate(_ token: FileSearchRootGeneration) throws {
        try requireRetainedRoot(token.rootPath)
        let staging = try scalarInt64(
            "SELECT staging_generation FROM roots WHERE root_path = ?1",
            strings: [token.rootPath]
        )
        guard staging == token.generation else {
            throw FileSearchIndexStoreError.staleGeneration
        }
    }

    private func publishedCount(
        token: FileSearchRootGeneration,
        kind: FileSearchItemKind
    ) throws -> Int {
        Int(try scalarInt64(
            """
            SELECT count(*) FROM entries
            WHERE root_path = ?1 AND generation = ?2 AND kind = ?3
            """,
            bindings: [
                .text(token.rootPath),
                .int64(token.reuseGeneration ?? token.generation),
                .int64(Int64(kind.rawValue))
            ]
        ) ?? 0)
    }

    private func insertDirtyPath(_ path: String) throws {
        let revision = try nextDirtyRevision()
        try execute(
            """
            INSERT INTO dirty_paths(path, revision) VALUES(?1, ?2)
            ON CONFLICT(path) DO UPDATE SET revision = excluded.revision
            """,
            bindings: [.text(path), .int64(revision)]
        )
    }

    private func currentDirtyRevision() throws -> Int64 {
        try scalarInt64(
            "SELECT int_value FROM index_state WHERE key = 'dirty_revision'"
        ) ?? 0
    }

    private func nextDirtyRevision() throws -> Int64 {
        try execute(
            """
            INSERT INTO index_state(key, int_value)
            VALUES('dirty_revision', 1)
            ON CONFLICT(key) DO UPDATE SET int_value = int_value + 1
            """
        )
        return try currentDirtyRevision()
    }

    private nonisolated static func configureAndMigrate(
        _ database: OpaquePointer
    ) throws {
        func run(_ sql: String) throws {
            var errorMessage: UnsafeMutablePointer<CChar>?
            let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
            guard result == SQLITE_OK else {
                let message = errorMessage.map { String(cString: $0) }
                    ?? String(cString: sqlite3_errmsg(database))
                sqlite3_free(errorMessage)
                throw FileSearchIndexStoreError.sqlite(
                    message: message,
                    code: result
                )
            }
        }

        func scalarInt64(_ sql: String) throws -> Int64 {
            var statement: OpaquePointer?
            let prepareResult = sqlite3_prepare_v2(
                database,
                sql,
                -1,
                &statement,
                nil
            )
            guard prepareResult == SQLITE_OK, let statement else {
                throw FileSearchIndexStoreError.sqlite(
                    message: String(cString: sqlite3_errmsg(database)),
                    code: prepareResult
                )
            }
            defer { sqlite3_finalize(statement) }
            let stepResult = sqlite3_step(statement)
            guard stepResult == SQLITE_ROW else {
                throw FileSearchIndexStoreError.sqlite(
                    message: String(cString: sqlite3_errmsg(database)),
                    code: stepResult
                )
            }
            return sqlite3_column_int64(statement, 0)
        }

        func schemaObjectExists(type: String, name: String) throws -> Bool {
            var statement: OpaquePointer?
            let sql = "SELECT 1 FROM sqlite_master WHERE type = ?1 AND name = ?2 LIMIT 1"
            let prepareResult = sqlite3_prepare_v2(
                database,
                sql,
                -1,
                &statement,
                nil
            )
            guard prepareResult == SQLITE_OK, let statement else {
                throw FileSearchIndexStoreError.sqlite(
                    message: String(cString: sqlite3_errmsg(database)),
                    code: prepareResult
                )
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(
                statement,
                1,
                type,
                -1,
                sqliteTransient
            ) == SQLITE_OK,
            sqlite3_bind_text(
                statement,
                2,
                name,
                -1,
                sqliteTransient
            ) == SQLITE_OK else {
                throw FileSearchIndexStoreError.sqlite(
                    message: String(cString: sqlite3_errmsg(database)),
                    code: sqlite3_errcode(database)
                )
            }
            return sqlite3_step(statement) == SQLITE_ROW
        }

        func columnExists(table: String, column: String) throws -> Bool {
            var statement: OpaquePointer?
            let prepareResult = sqlite3_prepare_v2(
                database,
                "PRAGMA table_info(\(table))",
                -1,
                &statement,
                nil
            )
            guard prepareResult == SQLITE_OK, let statement else {
                throw FileSearchIndexStoreError.sqlite(
                    message: String(cString: sqlite3_errmsg(database)),
                    code: prepareResult
                )
            }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let rawName = sqlite3_column_text(statement, 1) else {
                    continue
                }
                if String(cString: rawName) == column { return true }
            }
            return false
        }

        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA synchronous=NORMAL")
        try run("PRAGMA foreign_keys=ON")
        try run("PRAGMA busy_timeout=5000")
        // Index creation and large write transactions may need temporary sort
        // storage. Keep that spillable and cap SQLite's writer page cache so a
        // first-launch migration cannot create a large transient RSS spike.
        try run("PRAGMA temp_store=FILE")
        try run("PRAGMA cache_size=-16384")
        // macOS SQLite can defer spilling dirty pages until 20,000 pages
        // accumulate, even across batched deletes in the same transaction.
        // Use the cache budget as the effective threshold for any page size.
        try run("PRAGMA main.cache_spill=1")
        let originalVersion = try scalarInt64("PRAGMA user_version")
        // Avoid a schema transaction and a header write on every cold open.
        // Optional staging state only. Existing v9 readers can keep using
        // the committed index without a migration or a rebuild.
        let createRanges = """
            CREATE TABLE IF NOT EXISTS scan_ranges(
                root_path TEXT NOT NULL REFERENCES roots(root_path) ON DELETE CASCADE,
                generation INTEGER NOT NULL,
                path TEXT NOT NULL,
                last_path TEXT NOT NULL,
                PRIMARY KEY(root_path, path, generation)
            ) WITHOUT ROWID
            """
        // Shared by the foreground operation connection and the indexer.
        let createOverrides = """
            CREATE TABLE IF NOT EXISTS scan_overrides(
                root_path TEXT NOT NULL REFERENCES roots(root_path) ON DELETE CASCADE,
                generation INTEGER NOT NULL, path TEXT NOT NULL, recursive INTEGER NOT NULL,
                PRIMARY KEY(root_path, path)
            ) WITHOUT ROWID
            """
        // A NULL normalized_name denotes a metadata patch. Only the live
        // entries table maintains secondary search indexes.
        let createChanges = """
            CREATE TABLE IF NOT EXISTS scan_changes(
                root_path TEXT NOT NULL REFERENCES roots(root_path) ON DELETE CASCADE,
                generation INTEGER NOT NULL, path TEXT NOT NULL, display_name TEXT, kind INTEGER,
                type_description TEXT NOT NULL, is_hidden INTEGER NOT NULL, file_size INTEGER,
                created_at REAL, modified_at REAL, last_opened_at REAL, application_version TEXT,
                normalized_name TEXT, normalized_path TEXT, compact_pinyin TEXT,
                pinyin_initials TEXT, word_initials TEXT, normalized_aliases TEXT,
                compact_alias_pinyin TEXT, alias_pinyin_initials TEXT, alias_word_initials TEXT,
                PRIMARY KEY(root_path, path)
            ) WITHOUT ROWID
            """
        if originalVersion == schemaVersion {
            try run(createOverrides)
            try run(createChanges)
            try run(createRanges)
            return
        }
        guard originalVersion < schemaVersion else {
            throw FileSearchIndexStoreError.unavailable(L10n.tr("索引版本较新，请更新 PEEK"))
        }
        let hadRootsTable = try schemaObjectExists(type: "table", name: "roots")
        let hadDirtyPathsTable = try schemaObjectExists(
            type: "table",
            name: "dirty_paths"
        )

        try run("BEGIN IMMEDIATE")
        do {
            try run(
                """
                CREATE TABLE IF NOT EXISTS roots(
                    root_path TEXT PRIMARY KEY NOT NULL,
                    active_generation INTEGER,
                    staging_generation INTEGER,
                    last_success REAL,
                    skipped_generated INTEGER NOT NULL DEFAULT 0,
                    inaccessible INTEGER NOT NULL DEFAULT 0,
                    reached_limit INTEGER NOT NULL DEFAULT 0,
                    indexed_applications INTEGER NOT NULL DEFAULT 0,
                    indexed_files INTEGER NOT NULL DEFAULT 0,
                    indexed_folders INTEGER NOT NULL DEFAULT 0
                )
                """
            )
            try run(
                """
                CREATE TABLE IF NOT EXISTS entries(
                    root_path TEXT NOT NULL,
                    generation INTEGER NOT NULL,
                    path TEXT NOT NULL,
                    display_name TEXT NOT NULL,
                    kind INTEGER NOT NULL,
                    type_description TEXT NOT NULL,
                    is_hidden INTEGER NOT NULL,
                    file_size INTEGER,
                    created_at REAL,
                    modified_at REAL,
                    last_opened_at REAL,
                    application_version TEXT,
                    normalized_name TEXT NOT NULL,
                    normalized_path TEXT NOT NULL,
                    compact_pinyin TEXT NOT NULL,
                    pinyin_initials TEXT NOT NULL,
                    word_initials TEXT NOT NULL,
                    normalized_aliases TEXT NOT NULL DEFAULT '',
                    compact_alias_pinyin TEXT NOT NULL DEFAULT '',
                    alias_pinyin_initials TEXT NOT NULL DEFAULT '',
                    alias_word_initials TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY(root_path, generation, path)
                ) WITHOUT ROWID
                """
            )
            try run(
                "CREATE INDEX IF NOT EXISTS entries_generation_kind ON entries(root_path, generation, kind)"
            )
            try run(
                "CREATE INDEX IF NOT EXISTS entries_name ON entries(kind, normalized_name)"
            )
            // These B-tree indexes back the bounded one-character prefix path.
            // Longer queries deliberately retain the full fuzzy matcher below.
            try run(
                "CREATE INDEX IF NOT EXISTS entries_compact_pinyin ON entries(kind, compact_pinyin)"
            )
            try run(
                "CREATE INDEX IF NOT EXISTS entries_pinyin_initials ON entries(kind, pinyin_initials)"
            )
            try run(
                "CREATE INDEX IF NOT EXISTS entries_word_initials ON entries(kind, word_initials)"
            )
            try run(
                "CREATE INDEX IF NOT EXISTS entries_path ON entries(kind, normalized_path)"
            )

            // v3 added committed per-root counts. Defaults cannot describe an
            // already active legacy generation, so those generations are
            // invalidated below instead of remaining query-visible with zero
            // metadata counts.
            if try !columnExists(table: "roots", column: "indexed_applications") {
                try run(
                    "ALTER TABLE roots ADD COLUMN indexed_applications INTEGER NOT NULL DEFAULT 0"
                )
            }
            if try !columnExists(table: "roots", column: "indexed_files") {
                try run(
                    "ALTER TABLE roots ADD COLUMN indexed_files INTEGER NOT NULL DEFAULT 0"
                )
            }
            if try !columnExists(table: "roots", column: "indexed_folders") {
                try run(
                    "ALTER TABLE roots ADD COLUMN indexed_folders INTEGER NOT NULL DEFAULT 0"
                )
            }
            if try !columnExists(table: "entries", column: "normalized_aliases") {
                try run(
                    "ALTER TABLE entries ADD COLUMN normalized_aliases TEXT NOT NULL DEFAULT ''"
                )
            }
            if try !columnExists(table: "entries", column: "compact_alias_pinyin") {
                try run(
                    "ALTER TABLE entries ADD COLUMN compact_alias_pinyin TEXT NOT NULL DEFAULT ''"
                )
            }
            if try !columnExists(table: "entries", column: "alias_pinyin_initials") {
                try run(
                    "ALTER TABLE entries ADD COLUMN alias_pinyin_initials TEXT NOT NULL DEFAULT ''"
                )
            }
            if try !columnExists(table: "entries", column: "alias_word_initials") {
                try run(
                    "ALTER TABLE entries ADD COLUMN alias_word_initials TEXT NOT NULL DEFAULT ''"
                )
            }
            // Legacy databases do not have the alias columns. Create their
            // indexes only after every ALTER TABLE above has succeeded.
            // Empty keys previously created four records per ordinary file,
            // each containing the full composite primary key.
            for (index, column) in [
                ("entries_aliases", "normalized_aliases"),
                ("entries_alias_pinyin", "compact_alias_pinyin"),
                ("entries_alias_pinyin_initials", "alias_pinyin_initials"),
                ("entries_alias_word_initials", "alias_word_initials")
            ] {
                if originalVersion < 9 { try run("DROP INDEX IF EXISTS \(index)") }
                try run("CREATE INDEX IF NOT EXISTS \(index) ON entries(kind, \(column)) WHERE \(column) <> ''")
            }

            try run(
                """
                CREATE TABLE IF NOT EXISTS index_state(
                    key TEXT PRIMARY KEY NOT NULL,
                    int_value INTEGER NOT NULL
                )
                """
            )

            // v4 replaces wall-clock dirty markers with a database-local,
            // monotonic revision. This remains correct if system time moves
            // backwards while a root generation is being built.
            if !hadDirtyPathsTable {
                try run(
                    """
                    CREATE TABLE dirty_paths(
                        path TEXT PRIMARY KEY NOT NULL,
                        revision INTEGER NOT NULL
                    )
                    """
                )
            } else if try !columnExists(table: "dirty_paths", column: "revision") {
                try run(
                    """
                    CREATE TABLE dirty_paths_v4(
                        path TEXT PRIMARY KEY NOT NULL,
                        revision INTEGER NOT NULL
                    )
                    """
                )
                try run(
                    "INSERT OR REPLACE INTO dirty_paths_v4(path, revision) SELECT path, 1 FROM dirty_paths"
                )
                try run("DROP TABLE dirty_paths")
                try run("ALTER TABLE dirty_paths_v4 RENAME TO dirty_paths")
            }
            if try !columnExists(table: "dirty_paths", column: "retry_after") {
                try run("ALTER TABLE dirty_paths ADD COLUMN retry_after INTEGER NOT NULL DEFAULT 0")
                try run("ALTER TABLE dirty_paths ADD COLUMN failures INTEGER NOT NULL DEFAULT 0")
            }
            let maximumDirtyRevision = try scalarInt64(
                "SELECT coalesce(max(revision), 0) FROM dirty_paths"
            )
            try run(
                """
                INSERT INTO index_state(key, int_value)
                VALUES('dirty_revision', \(maximumDirtyRevision))
                ON CONFLICT(key) DO UPDATE SET
                    int_value = max(int_value, excluded.int_value)
                """
            )

            // v5 introduced localized application aliases; v6 expands the
            // resolver to every common macOS localization layout and adds
            // Chinese script variants. Existing application rows cannot be
            // repaired without reading their bundles again, so hide only roots
            // containing apps and queue them for a background rebuild.
            // Document generations remain queryable during that rebuild.
            if hadRootsTable && originalVersion >= 3 && originalVersion < 6 {
                let rebuildRevision = max(maximumDirtyRevision, 0) + 1
                let applicationRootPredicate =
                    """
                    indexed_applications > 0 OR EXISTS (
                        SELECT 1 FROM entries e
                        WHERE e.root_path = roots.root_path
                          AND e.generation = roots.active_generation
                          AND e.kind = 0
                    )
                    """
                try run(
                    """
                    UPDATE index_state SET int_value = \(rebuildRevision)
                    WHERE key = 'dirty_revision'
                    """
                )
                try run(
                    """
                    INSERT INTO dirty_paths(path, revision)
                    SELECT root_path, \(rebuildRevision) FROM roots
                    WHERE \(applicationRootPredicate)
                    ON CONFLICT(path) DO UPDATE SET revision = excluded.revision
                    """
                )
                try run(
                    """
                    UPDATE roots SET
                        active_generation = NULL,
                        staging_generation = NULL,
                        last_success = NULL,
                        skipped_generated = 0,
                        inaccessible = 0,
                        reached_limit = 0,
                        indexed_applications = 0,
                        indexed_files = 0,
                        indexed_folders = 0
                    WHERE \(applicationRootPredicate)
                    """
                )
                // Make the next coordinator pass a one-time full rebuild so
                // application roots use the fast application-first path. The
                // still-active document generations remain queryable until
                // their replacement generation commits.
                try run("UPDATE roots SET last_success = NULL")
            }

            let invalidationPredicate: String?
            if hadRootsTable && originalVersion < 3 {
                invalidationPredicate = "1 = 1"
            } else if hadRootsTable && originalVersion == 3 {
                // Heal databases opened by the earlier v3 migration too: a
                // zero-count active generation with visible entries is the
                // exact inconsistent state that migration could create.
                invalidationPredicate =
                    """
                    staging_generation IS NOT NULL OR (
                        active_generation IS NOT NULL
                        AND indexed_applications + indexed_files + indexed_folders = 0
                        AND EXISTS (
                            SELECT 1 FROM entries e
                            WHERE e.root_path = roots.root_path
                              AND e.generation = roots.active_generation
                        )
                    )
                    """
            } else {
                invalidationPredicate = nil
            }

            if let invalidationPredicate {
                let rebuildRevision = max(maximumDirtyRevision, 0) + 1
                try run(
                    """
                    UPDATE index_state SET int_value = \(rebuildRevision)
                    WHERE key = 'dirty_revision'
                    """
                )
                try run(
                    """
                    INSERT INTO dirty_paths(path, revision)
                    SELECT root_path, \(rebuildRevision) FROM roots
                    WHERE \(invalidationPredicate)
                    ON CONFLICT(path) DO UPDATE SET revision = excluded.revision
                    """
                )
                try run(
                    """
                    UPDATE roots SET
                        active_generation = NULL,
                        staging_generation = NULL,
                        last_success = NULL,
                        skipped_generated = 0,
                        inaccessible = 0,
                        reached_limit = 0,
                        indexed_applications = 0,
                        indexed_files = 0,
                        indexed_folders = 0
                    WHERE \(invalidationPredicate)
                    """
                )
            }

            try run("""
                CREATE TABLE IF NOT EXISTS scan_retained(
                    root_path TEXT NOT NULL REFERENCES roots(root_path) ON DELETE CASCADE,
                    path TEXT NOT NULL,
                    PRIMARY KEY(root_path, path)
                ) WITHOUT ROWID
                """)
            try run(createRanges)
            try run(createOverrides)
            try run(createChanges)
            // The cursor is durable only together with the matching staging rows.
            if try !columnExists(table: "roots", column: "scan_checkpoint") {
                try run("ALTER TABLE roots ADD COLUMN scan_checkpoint TEXT")
            }
            try run("PRAGMA user_version=\(schemaVersion)")
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try FileSearchCPUWork.measure {
            try execute("BEGIN IMMEDIATE")
            do {
                let result = try body()
                try execute("COMMIT")
                return result
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    /// Runs a stable WAL read snapshot on the dedicated read-only connection.
    /// SQLite invokes the progress callback from inside `sqlite3_step`, which
    /// lets cancellation interrupt a scan instead of waiting for it to finish.
    private func cancellableReadTransaction<T>(
        on database: OpaquePointer,
        budget: FileSearchSQLiteQueryBudget,
        _ body: () throws -> T
    ) throws -> T {
        try executeControl("BEGIN DEFERRED", database: database)
        let progressContext = Unmanaged.passUnretained(budget).toOpaque()
        sqlite3_progress_handler(
            database,
            512,
            fileSearchSQLiteCancellationProgressHandler,
            progressContext
        )
        do {
            let result = try body()
            sqlite3_progress_handler(database, 0, nil, nil)
            try executeControl("COMMIT", database: database)
            return result
        } catch {
            sqlite3_progress_handler(database, 0, nil, nil)
            try? executeControl("ROLLBACK", database: database)
            if Task.isCancelled,
               case let FileSearchIndexStoreError.sqlite(_, code) = error,
               code == SQLITE_INTERRUPT {
                throw CancellationError()
            }
            throw error
        }
    }

    private func prepare(
        _ sql: String,
        database explicitDatabase: OpaquePointer? = nil
    ) throws -> OpaquePointer {
        let database = try explicitDatabase ?? requireDatabase()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw sqliteError(database: database) }
        return statement
    }

    private func executeControl(
        _ sql: String,
        database: OpaquePointer
    ) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorMessage)
            throw FileSearchIndexStoreError.sqlite(message: message, code: result)
        }
    }

    private func execute(
        _ sql: String,
        bindings: [SQLiteBinding] = []
    ) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
    }

    private func executeChangeCount(
        _ sql: String,
        bindings: [SQLiteBinding] = []
    ) throws -> Int {
        // The two bounded generation-cleanup deletes run outside transaction().
        // They still belong to the background indexer's measured CPU budget.
        try FileSearchCPUWork.measure {
            let database = try requireDatabase()
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            try bind(bindings, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
            return Int(sqlite3_changes(database))
        }
    }

    private func scalarInt64(
        _ sql: String,
        strings: [String] = [],
        database: OpaquePointer? = nil
    ) throws -> Int64? {
        try scalarInt64(
            sql,
            bindings: strings.map(SQLiteBinding.text),
            database: database
        )
    }

    private func scalarInt64(
        _ sql: String,
        bindings: [SQLiteBinding],
        database explicitDatabase: OpaquePointer? = nil
    ) throws -> Int64? {
        let database = try explicitDatabase ?? requireDatabase()
        let statement = try prepare(sql, database: database)
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw queryError(for: step, database: database)
        }
        return sqlite3_column_type(statement, 0) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(statement, 0)
    }

    private func scalarText(
        _ sql: String,
        strings: [String] = []
    ) throws -> String? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(strings.map(SQLiteBinding.text), to: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, index: 0)
    }

    private func rows(
        _ sql: String,
        bindings: [SQLiteBinding] = [],
        database explicitDatabase: OpaquePointer? = nil
    ) throws -> [[SQLiteColumn]] {
        let database = try explicitDatabase ?? requireDatabase()
        let statement = try prepare(sql, database: database)
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)
        var result: [[SQLiteColumn]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw queryError(for: step, database: database)
            }
            result.append((0 ..< sqlite3_column_count(statement)).map { index in
                let type = sqlite3_column_type(statement, index)
                switch type {
                case SQLITE_INTEGER:
                    return .int64(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT:
                    return .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT:
                    return .text(columnText(statement, index: index) ?? "")
                default:
                    return .null
                }
            })
        }
        return result
    }

    private func textValues(_ sql: String) throws -> [String] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError() }
            if let value = columnText(statement, index: 0) {
                result.append(value)
            }
        }
        return result
    }

    private func bind(_ bindings: [SQLiteBinding], to statement: OpaquePointer, startingAt first: Int32 = 1) throws {
        for (offset, binding) in bindings.enumerated() {
            let index = first + Int32(offset)
            let result: Int32
            switch binding {
            case let .text(value):
                result = sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
            case let .int64(value):
                result = sqlite3_bind_int64(statement, index, value)
            case let .double(value):
                result = sqlite3_bind_double(statement, index, value)
            case .null:
                result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw sqliteError() }
        }
    }

    private func requireDatabase() throws -> OpaquePointer {
        if let database { return database }

        do {
            try Self.createParentDirectory(for: databaseURL)
            let openedDatabase = try Self.openDatabase(at: databaseURL)
            do {
                try Self.configureAndMigrate(openedDatabase)
                database = openedDatabase
                lastStartupError = nil
                return openedDatabase
            } catch {
                sqlite3_close_v2(openedDatabase)
                throw error
            }
        } catch let error as FileSearchIndexStoreError {
            // Never make a transient BUSY/LOCKED/I/O startup failure sticky.
            // The next user query or background pass retries initialization.
            lastStartupError = error
            throw error
        } catch {
            let wrapped = FileSearchIndexStoreError.unavailable(
                error.localizedDescription
            )
            lastStartupError = wrapped
            throw wrapped
        }
    }

    private func requireQueryDatabase() throws -> OpaquePointer {
        if let queryDatabase { return queryDatabase }

        do {
            if !FileManager.default.fileExists(atPath: databaseURL.path) {
                _ = try requireDatabase()
            }

            var opened = try Self.openConfiguredReadOnlyDatabase(at: databaseURL)
            if opened.version < Self.schemaVersion {
                let openedDatabase = opened.database
                sqlite3_close_v2(openedDatabase)
                _ = try requireDatabase()
                opened = try Self.openConfiguredReadOnlyDatabase(at: databaseURL)
            }
            queryDatabase = opened.database
            lastStartupError = nil
            return opened.database
        } catch let error as FileSearchIndexStoreError {
            lastStartupError = error
            throw error
        } catch {
            let wrapped = FileSearchIndexStoreError.unavailable(
                error.localizedDescription
            )
            lastStartupError = wrapped
            throw wrapped
        }
    }

    private func sqliteError() -> FileSearchIndexStoreError {
        guard let database else {
            return lastStartupError ?? .unavailable(L10n.tr("SQLite 索引不可用"))
        }
        return sqliteError(database: database)
    }

    private func sqliteError(database: OpaquePointer) -> FileSearchIndexStoreError {
        return .sqlite(
            message: String(cString: sqlite3_errmsg(database)),
            code: sqlite3_errcode(database)
        )
    }

    private func queryError(
        for result: Int32,
        database: OpaquePointer
    ) -> Error {
        if result == SQLITE_INTERRUPT, Task.isCancelled {
            return CancellationError()
        }
        return FileSearchIndexStoreError.sqlite(
            message: String(cString: sqlite3_errmsg(database)),
            code: result
        )
    }

    private static func createParentDirectory(for url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    private static func openDatabase(at url: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(url.path, &database, flags, nil)
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? L10n.tr("无法打开 SQLite 索引")
            if let database { sqlite3_close_v2(database) }
            throw FileSearchIndexStoreError.sqlite(message: message, code: result)
        }
        return database
    }

    private static func openReadOnlyDatabase(at url: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(url.path, &database, flags, nil)
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? L10n.tr("无法打开 SQLite 索引")
            if let database { sqlite3_close_v2(database) }
            throw FileSearchIndexStoreError.sqlite(message: message, code: result)
        }
        return database
    }

    /// Owns the close-on-error rule for every validation/configuration step so
    /// a malformed schema or failed PRAGMA cannot leak a SQLite handle.
    private static func openConfiguredReadOnlyDatabase(
        at url: URL
    ) throws -> (database: OpaquePointer, version: Int64) {
        let database = try openReadOnlyDatabase(at: url)
        do {
            let version = try databaseUserVersion(database)
            try configureReadOnly(database)
            return (database, version)
        } catch {
            sqlite3_close_v2(database)
            throw error
        }
    }

    private static func configureReadOnly(_ database: OpaquePointer) throws {
        func run(_ sql: String) throws {
            let result = sqlite3_exec(database, sql, nil, nil, nil)
            guard result == SQLITE_OK else {
                throw FileSearchIndexStoreError.sqlite(
                    message: String(cString: sqlite3_errmsg(database)),
                    code: result
                )
            }
        }
        try run("PRAGMA query_only=ON")
        try run("PRAGMA busy_timeout=250")
        try run("PRAGMA temp_store=MEMORY")
    }

    private static func databaseUserVersion(_ database: OpaquePointer) throws -> Int64 {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(
            database,
            "PRAGMA user_version",
            -1,
            &statement,
            nil
        )
        guard prepareResult == SQLITE_OK, let statement else {
            throw FileSearchIndexStoreError.sqlite(
                message: String(cString: sqlite3_errmsg(database)),
                code: prepareResult
            )
        }
        defer { sqlite3_finalize(statement) }
        let stepResult = sqlite3_step(statement)
        guard stepResult == SQLITE_ROW else {
            throw FileSearchIndexStoreError.sqlite(
                message: String(cString: sqlite3_errmsg(database)),
                code: stepResult
            )
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func columnText(_ statement: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: text)
    }

    private func optionalInt64(_ statement: OpaquePointer, index: Int32) -> Int64? {
        sqlite3_column_type(statement, index) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(statement, index)
    }

    private func optionalDate(_ statement: OpaquePointer, index: Int32) -> Date? {
        sqlite3_column_type(statement, index) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }

    private func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private func subsequenceLikePattern(_ value: String) -> String {
        "%" + value.map { escapeLike(String($0)) }.joined(separator: "%") + "%"
    }
}

private enum SQLiteBinding {
    case text(String)
    case int64(Int64)
    case double(Double)
    case null
}

private enum SQLiteColumn {
    case text(String)
    case int64(Int64)
    case double(Double)
    case null

    var text: String? {
        if case let .text(value) = self { return value }
        return nil
    }

    var int64: Int64? {
        if case let .int64(value) = self { return value }
        return nil
    }

    var double: Double? {
        switch self {
        case let .double(value): return value
        case let .int64(value): return Double(value)
        default: return nil
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class FileSearchSQLiteQueryBudget: @unchecked Sendable {
    private let timeLimitNanoseconds: UInt64
    private var deadlineNanoseconds: UInt64?
    private(set) var didExceedDeadline = false

    init(timeLimit: TimeInterval) {
        timeLimitNanoseconds = UInt64(timeLimit * 1_000_000_000)
    }

    func activateDeadline() {
        deadlineNanoseconds = DispatchTime.now().uptimeNanoseconds
            &+ timeLimitNanoseconds
    }

    func progressResult() -> Int32 {
        if withUnsafeCurrentTask(body: { $0?.isCancelled == true }) { return 1 }
        guard let deadlineNanoseconds else { return 0 }
        if DispatchTime.now().uptimeNanoseconds >= deadlineNanoseconds {
            didExceedDeadline = true
            return 1
        }
        return 0
    }
}

/// Noncapturing C callback required by SQLite. The context is retained by the
/// synchronous caller until the handler is unregistered.
private let fileSearchSQLiteCancellationProgressHandler:
    @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
        guard let context else { return 0 }
        return Unmanaged<FileSearchSQLiteQueryBudget>
            .fromOpaque(context)
            .takeUnretainedValue()
            .progressResult()
    }

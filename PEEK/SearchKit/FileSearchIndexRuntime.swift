import Foundation
import CoreServices
import OSLog

struct FileSearchFileEvent: Sendable {
    let path: String
    let flags: FSEventStreamEventFlags
    let id: FSEventStreamEventId
}

/// The stream owns its callback box, while the runtime owns the stream and
/// its security-scoped lease. No event causes new filesystem authorization.
final class FileSearchEventStream {
    private final class CallbackBox {
        let receive: @Sendable ([FileSearchFileEvent]) -> Void
        let pathMappings: [(observed: String, requested: String)]
        init(roots: [URL], receive: @escaping @Sendable ([FileSearchFileEvent]) -> Void) {
            self.receive = receive
            pathMappings = roots.map { ($0.resolvingSymlinksInPath().path, $0.standardizedFileURL.path) }
                .sorted { $0.observed.count > $1.observed.count }
        }
    }
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.shawnshoper.peek.file-events", qos: .utility)

    init(roots: [URL], since cursor: UInt64, receive: @escaping @Sendable ([FileSearchFileEvent]) -> Void) {
        guard !roots.isEmpty else { return }
        let box = CallbackBox(roots: roots, receive: receive)
        var context = FSEventStreamContext(version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(pointer).retain()
                return pointer
            }, release: { pointer in
                if let pointer { Unmanaged<CallbackBox>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, ids in
            guard let info else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(rawPaths, to: NSArray.self) as! [String]
            let events = (0..<min(count, paths.count)).map {
                let raw = paths[$0]
                let mapping = box.pathMappings.first { raw == $0.observed || raw.hasPrefix($0.observed + "/") }
                let path = mapping.map { $0.requested + raw.dropFirst($0.observed.count) } ?? raw
                return FileSearchFileEvent(path: path, flags: flags[$0], id: ids[$0])
            }
            box.receive(events)
        }, &context, box.pathMappings.map(\.observed) as CFArray, cursor, 1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
        if let stream { FSEventStreamSetDispatchQueue(stream, queue) }
    }

    func start() -> Bool { stream.map { FSEventStreamStart($0) } ?? false }
    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
    deinit { stop() }

    // Writing the daily counter or scheduler timestamps must not enqueue
    // another scan when the entire home directory is being monitored.
    static let preferencesPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/com.shawnshoper.peek.plist")
        .standardizedFileURL.path

    private static let ownStorage = FileSearchIndexStore.defaultDatabaseURL
        .deletingLastPathComponent().standardizedFileURL.path

    static func changedURLs(_ events: [FileSearchFileEvent], roots: [FileSearchBackgroundRoot],
                            policy: FileSearchExclusionPolicy) -> [URL] {
        guard !events.isEmpty else { return [] }
        let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped)
        if events.contains(where: { $0.flags & lost != 0 }) { return roots.map(\.url) }
        let structural = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagMustScanSubDirs)
        let lookup = FileSearchChangeRoots(roots)
        // A moved grant invalidates that owner and its nested grants. If the
        // old location cannot be identified we must conservatively recover all.
        var changedGrants = Set<URL>()
        for event in events where event.flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
            let path = URL(fileURLWithPath: event.path, isDirectory: true).standardizedFileURL.path
            guard let owner = lookup.owner(of: path) else { return roots.map(\.url) }
            changedGrants.insert(owner.root.url)
            for root in roots where root.url.path.hasPrefix(owner.prefix) {
                changedGrants.insert(root.url)
            }
        }
        var seen = Set<String>()
        let urls = events.compactMap { event -> URL? in
            if event.flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 { return nil }
            // Parent mtime events accompany child writes. FileEvents already
            // supplies the changed children; don't turn them into root scans.
            if event.flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0,
               event.flags & structural == 0 { return nil }
            let url = URL(fileURLWithPath: event.path, isDirectory: false).standardizedFileURL
            let path = url.path
            if path == ownStorage || path.hasPrefix(ownStorage + "/")
                || path == preferencesPath || path.hasPrefix(preferencesPath + ".") { return nil }
            guard let owner = lookup.owner(of: path),
                // A later structural event can follow an ignored metadata
                // notification for the same root. Deduplicate only after it.
                (path != owner.path || event.flags & structural != 0),
                seen.insert(path).inserted,
                !FileSearchBackgroundIndexer<FileSearchIndexStore>.isExcludedChange(path: path, owner: owner.root, policy: policy)
            else { return nil }
            return url
        }
        return FileSearchBackgroundIndexer<FileSearchIndexStore>.coalescedChangePaths(
            urls + changedGrants, roots: roots
        )
    }
}

/// One ordered portion of a watch session. The cursor is never persisted
/// separately from its paths. Dropping the volatile tail on restart simply
/// replays those events from SQLite's last committed cursor.
struct FileSearchEventBatch: Sendable {
    struct Delivery: Sendable {
        let paths: [URL]
        let cursor: UInt64
        let wrapped: Bool
        let applicationPaths: Set<String>
        let flags: FSEventStreamEventFlags
    }

    let roots: [FileSearchBackgroundRoot]
    private let policy: FileSearchExclusionPolicy
    private var paths = Set<URL>()
    private var applications = Set<URL>()
    private var cursor: UInt64 = 0
    private var flags: FSEventStreamEventFlags = 0

    init(roots: [FileSearchBackgroundRoot], policy: FileSearchExclusionPolicy) {
        self.roots = roots
        self.policy = policy
    }

    var isEmpty: Bool { paths.isEmpty }
    private var wrapped: Bool { flags & UInt32(kFSEventStreamEventFlagEventIdsWrapped) != 0 }

    var needsDelivery: Bool {
        let urgent = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped)
        return !applications.isEmpty || flags & urgent != 0
            || paths.count >= FileSearchBackgroundIndexerConfiguration.standard.dirtyPathLimit
    }

    @discardableResult
    mutating func append(_ events: [FileSearchFileEvent]) -> Bool {
        let changed = FileSearchEventStream.changedURLs(events, roots: roots, policy: policy)
        // A cursor write for our own SQLite/WAL files would trigger another event.
        guard !changed.isEmpty else { return needsDelivery }
        let appEvents = events.filter {
            let path = $0.path.lowercased()
            return path.hasSuffix(".app") || path.contains(".app/")
        }
        let appURLs = FileSearchEventStream.changedURLs(appEvents, roots: roots, policy: policy)
        applications.formUnion(appURLs.filter { $0.pathExtension.lowercased() == "app" })
        paths.formUnion(changed)
        for event in events {
            flags |= event.flags
            // The wrapping event starts a new ID epoch, even in the middle of a callback.
            if event.flags & UInt32(kFSEventStreamEventFlagEventIdsWrapped) != 0 { cursor = 0 }
            cursor = max(cursor, event.id)
        }
        return needsDelivery
    }

    // Only called with callbacks delivered in order from the same stream.
    mutating func merge(_ later: Self) {
        paths.formUnion(later.paths)
        applications.formUnion(later.applications)
        cursor = later.wrapped ? later.cursor : max(cursor, later.cursor)
        flags |= later.flags
    }

    mutating func drain() -> Delivery? {
        guard !isEmpty else { return nil }
        defer { self = .init(roots: roots, policy: policy) }
        // Fold ancestors across callbacks. Keep urgent application events
        // independently durable even when a parent directory also changed.
        let reduced = paths.count == 1 ? Array(paths)
            : FileSearchBackgroundIndexer<FileSearchIndexStore>.coalescedChangePaths(Array(paths), roots: roots)
        let combined = applications.isEmpty ? reduced : Array(Set(reduced).union(applications))
        return Delivery(paths: combined, cursor: cursor, wrapped: wrapped,
                        applicationPaths: Set(applications.map(\.path)), flags: flags)
    }
}

/// Keep only root identities and the previous filter, never bookmark data.
struct FileSearchWatchConfiguration: Sendable {
    let roots: [FileSearchBackgroundRoot]
    let policy: FileSearchExclusionPolicy

    var urls: [URL] { roots.map(\.url) }

    private var identities: Set<FileSearchBackgroundRoot> {
        // Adding a grant may renumber priorities without changing ownership.
        Set(roots.map { .init(url: $0.url, scope: $0.scope) })
    }

    /// Reconciliation always removes revoked roots and queues unindexed ones.
    /// Here we also need to revisit the owner when a nested grant is added or
    /// removed, since the old owner may have included or skipped that subtree.
    func refreshURLs(after previous: Self?) -> [URL] {
        guard let previous else { return urls }
        let old = previous.identities
        let new = identities
        // A same-path bookmark refresh carries no URL in the notification.
        // Preserve the conservative rescan when no filter or path distinguishes it.
        if old == new && policy == previous.policy { return urls }

        let lookup = FileSearchChangeRoots(roots)
        var refresh = Set<URL>()
        for root in old.symmetricDifference(new) {
            let path = root.url.path
            if let owner = lookup.owner(of: path) { refresh.insert(owner.root.url) }
            if new.contains(root), let parent = FileSearchChangeRoots(previous.roots).owner(of: path),
               new.contains(.init(url: parent.root.url, scope: parent.root.scope)) {
                refresh.insert(parent.root.url)
            }
        }

        if policy.excludeDevelopmentCaches != previous.policy.excludeDevelopmentCaches {
            // Cache patterns can occur anywhere inside a document root.
            refresh.formUnion(roots.filter { $0.scope == .files }.map(\.url))
        } else {
            for changed in Set(policy.paths).symmetricDifference(previous.policy.paths) {
                guard policy.excludes(path: changed) != previous.policy.excludes(path: changed) else { continue }
                if let owner = lookup.owner(of: changed), owner.root.scope == .files {
                    refresh.insert(URL(fileURLWithPath: changed, isDirectory: false))
                }
                // An explicit nested grant publishes independently from its parent.
                for root in roots where root.scope == .files && root.url.path.hasPrefix(changed + "/") {
                    refresh.insert(root.url)
                }
            }
        }
        return refresh.sorted { $0.path < $1.path }
    }
}

/// Bounded backoff for an explicit per-folder refresh that is waiting behind
/// another index pass. The old fixed 350 ms poll could live forever after the
/// settings window closed and wake the coordinator several times per second.
struct FileSearchRootRefreshRetryPolicy: Equatable, Sendable {
    var maximumWait: TimeInterval
    var initialDelay: TimeInterval
    var maximumDelay: TimeInterval

    init(
        maximumWait: TimeInterval = 5 * 60,
        initialDelay: TimeInterval = 0.35,
        maximumDelay: TimeInterval = 2
    ) {
        self.maximumWait = Self.boundedFinite(
            maximumWait,
            fallback: 5 * 60,
            range: 0 ... 30 * 60
        )
        self.initialDelay = Self.boundedFinite(
            initialDelay,
            fallback: 0.35,
            range: 0.05 ... 5
        )
        self.maximumDelay = Self.boundedFinite(
            maximumDelay,
            fallback: 2,
            range: self.initialDelay ... 10
        )
    }

    static let standard = FileSearchRootRefreshRetryPolicy()

    func shouldRetry(elapsed: TimeInterval) -> Bool {
        elapsed < maximumWait
    }

    func delay(afterDeferredAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return initialDelay }
        return min(initialDelay * pow(2, Double(attempt)), maximumDelay)
    }

    private static func boundedFinite(
        _ value: TimeInterval,
        fallback: TimeInterval,
        range: ClosedRange<TimeInterval>
    ) -> TimeInterval {
        guard value.isFinite else { return min(max(fallback, range.lowerBound), range.upperBound) }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Application-lifetime owner for the persistent background file index.
/// Search queries never call this type; only app lifecycle and explicit
/// interactive-activity signals reach the coordinator.
@MainActor
protocol FileSearchIndexActivityControlling: AnyObject {
    func setSearchPanelActive(_ isActive: Bool)
    /// Signals that foreground capture is starting without placing screenshot
    /// startup behind any existing indexing activity task. Screenshot latency
    /// and cleanup must never depend on the background indexer's queue.
    func beginCaptureActivity()
    /// Releases the matching blocker. Begin/end ordering is preserved on a
    /// dedicated fire-and-forget queue that cannot hold up screenshot state.
    func endCaptureActivity()
    func setOCRActive(_ isActive: Bool)
    func setFileOperationActive(_ isActive: Bool)
}

@MainActor
final class FileSearchMonitoredAccess {
    // A live watcher already has security-scoped access. Keep it alive
    // until the last in-flight event finishes, even across a watcher restart.
    private let source: FileSearchBackgroundRootLease
    private var borrowers = 0
    private var retired = false

    init(_ source: FileSearchBackgroundRootLease) { self.source = source }

    func borrow() -> FileSearchBackgroundRootLease? {
        guard !retired else { return nil }
        borrowers += 1
        return .init(roots: source.roots) { [self] in await finish() }
    }

    func retire() async {
        guard !retired else { return }
        retired = true
        if borrowers == 0 { await source.release() }
    }

    private func finish() async {
        borrowers -= 1
        if retired && borrowers == 0 { await source.release() }
    }
}

@MainActor
final class FileSearchIndexRuntime: FileSearchIndexActivityControlling {
    static let shared = FileSearchIndexRuntime()

    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.shawnshoper.peek",
        category: "FileSearchRuntime"
    )

    // Capture this on the main actor with the grants themselves. Resolving
    // access and reconciling the SQLite writer can finish out of order.
    private static var authorizationRevision: UInt64 = 0
    private let store = FileSearchIndexStore()
    private lazy var coordinator = FileSearchIndexCoordinator(
        sink: store,
        rootProvider: Self.makeRootProvider(store: store),
        monitoredAccess: { [weak self] in await self?.borrowWatchedRoots() },
        auditRoots: { [store] in try await store.rootStatuses() },
        requestFullIndexAtStart: ProcessInfo.processInfo.arguments.contains("--rebuild-file-index")
    )
    private var lifecycleTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    private var captureActivityTask: Task<Void, Never>?
    private var eventSetupTask: Task<Void, Never>?
    private var eventDeliveryTask: Task<Void, Never>?
    private var eventBatch: FileSearchEventBatch?
    private var eventBatchTimer: Task<Void, Never>?
    private var eventStream: FileSearchEventStream?
    private var eventLease: FileSearchMonitoredAccess?
    private var eventSession = UUID()
    private var watchConfiguration: FileSearchWatchConfiguration?

    private init() {}

    private func borrowWatchedRoots() -> FileSearchBackgroundRootLease? {
        guard eventStream != nil else { return nil }
        return eventLease?.borrow()
    }

    func start() {
        let configuration = currentWatchConfiguration()
        watchConfiguration = configuration
        restartEventMonitoring()
        let retainedRoots = configuration.urls
        let revision = Self.authorizationRevision
        let applicationRootCount = FileSearchApplicationRootStore.shared.roots
            .filter { $0.status.isAuthorized }.count
        let store = store
        enqueueLifecycle { coordinator in
            // Reconcile persisted authorization before the coordinator's
            // delayed first pass. This is SQL-only: revoked roots disappear
            // from queries immediately and no filesystem tree is walked.
            do {
                try await store.reconcileRoots(retaining: retainedRoots, revision: revision)
            } catch {
                Self.logger.error(
                    "Startup root reconciliation failed: \(error.localizedDescription, privacy: .private)"
                )
            }
            let metadata: FileSearchIndexMetadata?
            do {
                metadata = try await store.metadata()
            } catch {
                Self.logger.error(
                    "Startup index metadata failed: \(error.localizedDescription, privacy: .private)"
                )
                metadata = nil
            }
            if metadata?.lastSuccessfulIndexAt == nil {
                let coordinatorConfiguration = FileSearchIndexCoordinatorConfiguration.standard
                let indexerConfiguration = FileSearchBackgroundIndexerConfiguration.standard
                await FileSearchInitialIndexProgressTracker.shared.schedule(
                    applicationRootCount: applicationRootCount,
                    delay: coordinatorConfiguration.firstRunDelay
                        + indexerConfiguration.initialUserIdleDuration
                )
            } else if metadata?.phase == .limited {
                await FileSearchInitialIndexProgressTracker.shared.limitReached()
            } else {
                await FileSearchInitialIndexProgressTracker.shared.clear()
            }
            await coordinator.start()
        }
    }

    func stop() {
        stopEventMonitoring()
        enqueueLifecycle { coordinator in
            await coordinator.stop()
        }
    }

    func setSearchPanelActive(_ isActive: Bool) {
        enqueueActivity { coordinator in
            await coordinator.setSearchPanelActive(isActive)
        }
    }

    func beginCaptureActivity() {
        enqueueCaptureActivity(true)
    }

    func endCaptureActivity() {
        enqueueCaptureActivity(false)
    }

    func setOCRActive(_ isActive: Bool) {
        enqueueActivity { coordinator in
            await coordinator.setOCRActive(isActive)
        }
    }

    func setFileOperationActive(_ isActive: Bool) {
        enqueueActivity { coordinator in
            await coordinator.setFileOperationActive(isActive)
        }
    }

    /// Runs only from an explicit settings action. Search queries remain
    /// read-only and never enter this path.
    func rebuildIndexNow() async -> FileSearchBackgroundIndexRunResult {
        guard !Task.isCancelled else { return .deferred }
        return await coordinator.rebuildNow()
    }

    /// Queues a single configured root behind any active background pass.
    /// Search queries never call this API.
    func rebuildRootWhenAvailable(
        _ url: URL,
        retryPolicy: FileSearchRootRefreshRetryPolicy = .standard
    ) async -> FileSearchBackgroundIndexRunResult {
        // Do not await the lifecycle queue here: it can contain a complete
        // background pass. The coordinator reports `.deferred` while busy,
        // allowing this method's cancellation-aware deadline to cover the
        // entire user request instead of starting only after that pass ends.
        let path = url.standardizedFileURL.path
        let startedAt = ProcessInfo.processInfo.systemUptime
        var deferredAttempt = 0
        while !Task.isCancelled {
            let result = await coordinator.rebuildRootNow(path: path)
            guard case .deferred = result else { return result }
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            guard retryPolicy.shouldRetry(elapsed: elapsed) else {
                Self.logger.warning(
                    "Root refresh queue expired after \(elapsed, privacy: .public) seconds"
                )
                return .deferred
            }
            let delay = retryPolicy.delay(afterDeferredAttempt: deferredAttempt)
            deferredAttempt += 1
            do {
                try await Task<Never, Never>.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000)
                )
            } catch {
                return .deferred
            }
        }
        return .deferred
    }

    func metadata() async -> FileSearchIndexMetadata? {
        do {
            return try await store.metadata()
        } catch {
            Self.logger.error(
                "Index metadata query failed: \(error.localizedDescription, privacy: .private)"
            )
            return nil
        }
    }

    func rootStatuses() async -> [String: FileSearchRootIndexStatus] {
        let statuses: [FileSearchRootIndexStatus]
        do {
            statuses = try await store.rootStatuses()
        } catch {
            Self.logger.error(
                "Root status query failed: \(error.localizedDescription, privacy: .private)"
            )
            statuses = []
        }
        return Dictionary(uniqueKeysWithValues: statuses.map {
            ($0.rootPath, $0)
        })
    }

    /// Authorization changes are reconciled immediately in SQLite, without a
    /// filesystem scan. New roots are marked dirty for the next scheduled
    /// incremental cycle; removed roots stop appearing in search at once.
    func authorizedRootsDidChange() {
        Self.authorizationRevision += 1
        let configuration = currentWatchConfiguration()
        let refresh = configuration.refreshURLs(after: watchConfiguration)
        watchConfiguration = configuration
        let previousDelivery = eventDeliveryTask
        restartEventMonitoring()
        let retainedRoots = configuration.urls
        let revision = Self.authorizationRevision
        let precedingTask = lifecycleTask
        let store = store
        lifecycleTask = Task {
            _ = await precedingTask?.value
            // A callback that already entered SQLite must finish before
            // reconciliation removes pending work for revoked grants.
            _ = await previousDelivery?.value
            guard !Task.isCancelled else { return }
            do {
                try await store.reconcileRoots(retaining: retainedRoots, revision: revision)
                for url in refresh { try await store.markDirty(url) }
            } catch {
                Self.logger.error(
                    "Authorized root reconciliation failed: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    private func currentWatchConfiguration() -> FileSearchWatchConfiguration {
        let authorizedDocumentRoots = FileSearchAuthorizedRootStore.shared.roots
            .compactMap { root in
                root.status.isAuthorized ? root.url : nil
            }
        let preferredDocumentRoots = Self.preferredDocumentRootURLs()
        let documentRoots = Self.plannedFileRoots(
            authorizedRootURLs: authorizedDocumentRoots,
            preferredRootURLs: preferredDocumentRoots
        )
        let applicationRoots = FileSearchApplicationRootStore.shared.roots
            .compactMap { root in
                root.status.isAuthorized ? root.url : nil
            }.map { FileSearchBackgroundRoot(url: $0, scope: .applications) }
        return .init(roots: applicationRoots + documentRoots, policy: FileSearchExclusionSettings.shared.policy)
    }

    private func stopEventMonitoring() {
        eventSession = UUID()
        eventBatchTimer?.cancel()
        eventBatchTimer = nil
        eventBatch = nil
        eventSetupTask?.cancel()
        eventSetupTask = nil
        eventStream?.stop()
        eventStream = nil
        if let lease = eventLease { Task { await lease.retire() } }
        eventLease = nil
    }

    nonisolated static func monitorRetryDelay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(300, 5 * Double(1 << min(failures - 1, 6)))
    }

    private func restartEventMonitoring(afterFailures failures: Int = 0) {
        stopEventMonitoring()
        let session = eventSession
        let store = store
        let previous = eventDeliveryTask
        eventSetupTask = Task { [weak self] in
            let delay = Self.monitorRetryDelay(afterFailures: failures)
            if delay > 0 {
                do { try await Task<Never, Never>.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
            }
            // Let any in-flight transaction settle before choosing a replay cursor.
            _ = await previous?.value
            guard let self, !Task.isCancelled, self.eventSession == session else { return }
            do {
                let lease = try await Self.makeRootProvider(store: store)(.incremental)
                guard !Task.isCancelled, self.eventSession == session else {
                    await lease.release()
                    return
                }
                self.eventLease = FileSearchMonitoredAccess(lease)
                guard !lease.roots.isEmpty else {
                    // There is nothing to watch until the next grant changes.
                    await self.coordinator.setEventMonitoringAvailable(true)
                    return
                }
                let cursor = try await store.fileEventCursor()
                guard !Task.isCancelled, self.eventSession == session else { return }
                let startID = cursor ?? FSEventsGetCurrentEventId()
                if cursor == nil {
                    // One catch-up pass when migrating a pre-watcher index.
                    // Persist the baseline before starting the stream so a
                    // crash/restart replays changes during setup as well.
                    try await store.recordFileEvents(lease.roots.map(\.url), cursor: startID)
                }
                guard !Task.isCancelled, self.eventSession == session else { return }
                let policy = FileSearchExclusionSettings.shared.policy
                let stream = FileSearchEventStream(roots: lease.roots.map(\.url), since: startID) { [weak self] events in
                    // Filter on the serial event queue, retaining neither the
                    // raw event history nor paths excluded by this session.
                    var received = FileSearchEventBatch(roots: lease.roots, policy: policy)
                    received.append(events)
                    guard !received.isEmpty else { return }
                    DispatchQueue.main.async { [weak self, received] in
                        guard let self, self.eventSession == session else { return }
                        self.receiveFileEvents(received)
                    }
                }
                guard stream.start() else {
                    throw FileSearchIndexStoreError.unavailable(L10n.tr("文件变化监听不可用；将保留定期校验，请尝试重启应用。"))
                }
                self.eventStream = stream
                await self.coordinator.setEventMonitoringAvailable(true)
            } catch {
                guard self.eventSession == session else { return }
                Self.logger.error("File event monitoring failed: \(error.localizedDescription, privacy: .private)")
                self.restartEventMonitoring(afterFailures: failures + 1)
                await self.coordinator.setEventMonitoringAvailable(false)
            }
        }
    }

    private func receiveFileEvents(_ received: FileSearchEventBatch) {
        if eventBatch == nil {
            eventBatch = received
        } else {
            eventBatch?.merge(received)
        }
        // Flush at the existing dirty-queue boundary. An individual native
        // callback stays atomic even if it exceeds that boundary.
        if eventBatch?.needsDelivery == true {
            eventBatchTimer?.cancel()
            eventBatchTimer = nil
            flushFileEvents(prebatched: false)
            return
        }
        // Use the existing coordinator delay before opening a transaction.
        // The first callback fixes the deadline even under a continuous load.
        guard eventBatchTimer == nil else { return }
        let session = eventSession
        eventBatchTimer = Task { [weak self, coordinator] in
            let delay = await coordinator.eventIngestDelay()
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.eventSession == session else { return }
            self.eventBatchTimer = nil
            self.flushFileEvents(prebatched: true)
        }
    }

    private func flushFileEvents(prebatched: Bool) {
        guard let pending = eventBatch else { return }
        eventBatch = nil
        let previous = eventDeliveryTask
        let session = eventSession
        eventDeliveryTask = Task.detached(priority: .utility) { [weak self, store, coordinator] in
            _ = await previous?.value
            guard await self?.eventSession == session else { return }
            var batch = pending
            guard let delivery = batch.drain() else { return }
            do {
                let rootPaths = Set(batch.roots.map(\.url.path))
                let invalidations = delivery.paths.filter { rootPaths.contains($0.path) }.count
                if invalidations > 0 {
                    Self.logger.notice("Root invalidation from FSEvents roots=\(invalidations, privacy: .public) flags=\(delivery.flags, privacy: .public)")
                }
                try await store.recordFileEvents(delivery.paths, cursor: delivery.cursor, wrapped: delivery.wrapped)
                guard await self?.eventSession == session else { return }
                if delivery.flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
                    // Re-resolve a moved grant before letting event scans borrow it.
                    await self?.recoverDelivery(for: session)
                }
                await coordinator.fileEventsDidArrive(
                    applicationPaths: delivery.applicationPaths, prebatched: prebatched
                )
            } catch {
                Self.logger.error("Unable to persist file events: \(error.localizedDescription, privacy: .private)")
                // The cursor and paths rolled back together. Invalidate this
                // session before another callback can advance past this batch.
                await self?.recoverDelivery(for: session)
            }
        }
    }

    private func recoverDelivery(for session: UUID) async {
        guard eventSession == session else { return }
        restartEventMonitoring(afterFailures: 1)
        await coordinator.setEventMonitoringAvailable(false)
    }

    private func enqueueLifecycle(
        _ operation: @escaping @Sendable (
            FileSearchIndexCoordinator<FileSearchIndexStore>
        ) async -> Void
    ) {
        let precedingTask = lifecycleTask
        let coordinator = coordinator
        lifecycleTask = Task {
            _ = await precedingTask?.value
            guard !Task.isCancelled else { return }
            await operation(coordinator)
        }
    }

    /// Preserve UI event order so a quick open/close or begin/end pair cannot
    /// leave a stale blocker set because two unstructured tasks raced.
    @discardableResult
    private func enqueueActivity(
        _ operation: @escaping @Sendable (
            FileSearchIndexCoordinator<FileSearchIndexStore>
        ) async -> Void
    ) -> Task<Void, Never> {
        let precedingTask = activityTask
        let coordinator = coordinator
        let task = Task {
            _ = await precedingTask?.value
            guard !Task.isCancelled else { return }
            await operation(coordinator)
        }
        activityTask = task
        return task
    }

    /// Capture uses its own direct activity-gate queue. A stale search/OCR/file
    /// operation signal may delay background-index bookkeeping, but it can no
    /// longer prevent the screenshot overlay from appearing or being cancelled.
    private func enqueueCaptureActivity(_ isActive: Bool) {
        let precedingTask = captureActivityTask
        let activityGate = FileSearchActivityGate.shared
        let task = Task {
            _ = await precedingTask?.value
            guard !Task.isCancelled else { return }
            await activityGate.setActivity(isActive, blocker: .capture)
        }
        captureActivityTask = task
    }

    private static func makeRootProvider(
        store: FileSearchIndexStore
    ) -> FileSearchBackgroundRootProvider {
        { _ in
            let access = await MainActor.run {
                let revision = Self.authorizationRevision
                return (
                    FileSearchApplicationRootStore.shared.defaultRootURLs(),
                    FileSearchApplicationRootStore.shared.resolveCustomScopedAccess(),
                    FileSearchAuthorizedRootStore.shared.resolveScopedAccess(),
                    Self.preferredDocumentRootURLs(),
                    revision
                )
            }

            let applicationRoots = (access.0 + access.1.map(\.url)).map {
                FileSearchBackgroundRoot(url: $0, scope: .applications)
            }
            let fileRoots = Self.plannedFileRoots(
                authorizedRootURLs: access.2.map(\.url),
                preferredRootURLs: access.3
            ).filter {
                FileManager.default.fileExists(atPath: $0.url.path)
            }
            let allRoots = applicationRoots + fileRoots
            do {
                try await store.reconcileRoots(
                    retaining: allRoots.map(\.url), revision: access.4
                )
            } catch {
                // The lease object has not been constructed yet, so balance
                // every security-scope start on this error path explicitly.
                await MainActor.run {
                    (access.1 + access.2).forEach { $0.stop() }
                }
                throw error
            }

            return FileSearchBackgroundRootLease(
                roots: allRoots,
                release: {
                    await MainActor.run {
                        (access.1 + access.2).forEach { $0.stop() }
                    }
                }
            )
        }
    }

    /// Plans small, high-value descendants as independent generations while
    /// keeping the authorized parent as the final catch-all generation. The
    /// indexer excludes nested roots from their parent, so every path is still
    /// scanned once and each child becomes queryable immediately on commit.
    nonisolated static func plannedFileRoots(
        authorizedRootURLs: [URL],
        preferredRootURLs: [URL]
    ) -> [FileSearchBackgroundRoot] {
        let authorized = distinctURLs(authorizedRootURLs)
        var roots: [FileSearchBackgroundRoot] = []
        var seen = Set<String>()

        for (priority, preferred) in distinctURLs(preferredRootURLs).enumerated() {
            let path = preferred.path
            guard authorized.contains(where: {
                path == $0.path || path.hasPrefix($0.path + "/")
            }), seen.insert(path).inserted else { continue }
            roots.append(FileSearchBackgroundRoot(
                url: preferred,
                scope: .files,
                priority: priority
            ))
        }

        for (offset, root) in authorized.enumerated() where seen.insert(root.path).inserted {
            roots.append(FileSearchBackgroundRoot(
                url: root,
                scope: .files,
                priority: 1_000 + offset
            ))
        }
        return roots
    }

    private nonisolated static func distinctURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.compactMap { rawURL in
            let url = rawURL.standardizedFileURL
            return seen.insert(url.path).inserted ? url : nil
        }
    }

    @MainActor
    private static func preferredDocumentRootURLs() -> [URL] {
        // Root splitting is an internal scheduling optimization, not a search
        // scope preference. Use the canonical high-value locations even when
        // an older build left the visible default-root list incomplete; an
        // authorized Home root already grants these descendants either way.
        let roots = FileSearchDocumentDefaultRootStore.standardRoots.map(\.url)
        let preferredNames = ["Desktop", "Documents", "Downloads"]
        return roots.sorted { left, right in
            let leftRank = preferredNames.firstIndex(of: left.lastPathComponent)
                ?? preferredNames.count
            let rightRank = preferredNames.firstIndex(of: right.lastPathComponent)
                ?? preferredNames.count
            if leftRank != rightRank { return leftRank < rightRank }
            return left.path.localizedStandardCompare(right.path) == .orderedAscending
        }
    }
}

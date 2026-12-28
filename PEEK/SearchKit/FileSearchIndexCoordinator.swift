import Foundation

enum FileSearchIndexTrigger: String, Sendable {
    case startup, scheduled, fileEvents, applicationChange, manual, manualRoot, direct
}

private final class FileSearchSchedulerDeferralProbe: @unchecked Sendable {
    private let scheduler: NSBackgroundActivityScheduler

    init(scheduler: NSBackgroundActivityScheduler) {
        self.scheduler = scheduler
    }

    func shouldDefer() -> Bool {
        scheduler.shouldDefer
    }
}

struct FileSearchIndexCoordinatorConfiguration: Sendable {
    var schedulerIdentifier: String
    var firstRunDelay: TimeInterval
    var interval: TimeInterval
    var tolerance: TimeInterval
    var fullIndexInterval: TimeInterval
    var lastFullIndexDefaultsKey: String
    var fileEventDelay: Duration = .seconds(2)
    var sustainedEventDelay: Duration = .seconds(12)

    // A failed stream must not cause a full traversal every 30 minutes.
    // Ordinary incremental checks continue throughout listener recovery.
    var fallbackFullIndexInterval: TimeInterval { min(fullIndexInterval, 6 * 60 * 60) }

    init(
        schedulerIdentifier: String = "com.shawnshoper.peek.file-index",
        firstRunDelay: TimeInterval = 3,
        interval: TimeInterval = 30 * 60,
        tolerance: TimeInterval = 15 * 60,
        fullIndexInterval: TimeInterval = 7 * 24 * 60 * 60,
        lastFullIndexDefaultsKey: String = "fileSearch.lastCompletedFullIndex.v1"
    ) {
        self.schedulerIdentifier = schedulerIdentifier
        self.firstRunDelay = max(1, firstRunDelay)
        self.interval = max(10 * 60, interval)
        self.tolerance = min(max(0, tolerance), self.interval)
        self.fullIndexInterval = max(24 * 60 * 60, fullIndexInterval)
        self.lastFullIndexDefaultsKey = lastFullIndexDefaultsKey
    }

    static let standard = FileSearchIndexCoordinatorConfiguration()
}

/// Owns all indexing triggers. Search code must never invoke the indexer.
/// NSBackgroundActivityScheduler gives macOS final say over energy/thermal
/// timing, while the indexer applies the stricter app-level CPU budget.
actor FileSearchIndexCoordinator<Sink: FileSearchBackgroundIndexSink> {
    private let configuration: FileSearchIndexCoordinatorConfiguration
    private let maximumIndexedItems: Int
    private let dirtyPathLimit: Int
    private let activityGate: FileSearchActivityGate
    private let indexer: FileSearchBackgroundIndexer<Sink>
    private let scheduler: NSBackgroundActivityScheduler
    private let schedulerDeferralProbe: FileSearchSchedulerDeferralProbe
    private let defaultsStore: FileSearchIndexDefaultsStore
    private let auditRoots: (@Sendable () async throws -> [FileSearchRootIndexStatus])?
    private let sink: Sink

    private var firstRunTask: Task<Void, Never>?
    private var eventRunTask: Task<Void, Never>?
    private var eventBatchWait: Task<Void, Never>?
    private var lastEventCompletion: ContinuousClock.Instant?
    private var pendingEventRun = false
    private var activeApplicationRun = false
    private var pendingApplicationPaths: Set<String> = []
    // nil while the first stream is opening. A slow grant lookup must not
    // make startup select the unmonitored full-scan fallback prematurely.
    private var eventMonitoringAvailable: Bool?
    private var pendingPrebatched = false
    private var previousTurnWasAudit = false
    private var activeRunTask: Task<FileSearchBackgroundIndexRunResult, Never>?
    private var activeRunID: UUID?
    // Only application preemption can carry a background pass across runs.
    // A new manual request, stop, or a different full pass always starts fresh.
    private var activeFullPassID: UUID?
    private var interruptedFullPassID: UUID?
    private var isStarted = false
    private var pendingFullIndex: Bool

    init(
        sink: Sink,
        rootProvider: @escaping FileSearchBackgroundRootProvider,
        monitoredAccess: (@Sendable () async -> FileSearchBackgroundRootLease?)? = nil,
        auditRoots: (@Sendable () async throws -> [FileSearchRootIndexStatus])? = nil,
        activityGate: FileSearchActivityGate = .shared,
        indexerConfiguration: FileSearchBackgroundIndexerConfiguration = .standard,
        coordinatorConfiguration: FileSearchIndexCoordinatorConfiguration = .standard,
        userDefaults: UserDefaults = .standard,
        requestFullIndexAtStart: Bool = false
    ) {
        self.sink = sink
        self.auditRoots = auditRoots
        pendingFullIndex = requestFullIndexAtStart
        configuration = coordinatorConfiguration
        maximumIndexedItems = indexerConfiguration.maximumIndexedItems
        dirtyPathLimit = indexerConfiguration.dirtyPathLimit
        self.activityGate = activityGate
        let defaultsStore = FileSearchIndexDefaultsStore(defaults: userDefaults)
        self.defaultsStore = defaultsStore

        let scheduler = NSBackgroundActivityScheduler(
            identifier: coordinatorConfiguration.schedulerIdentifier
        )
        scheduler.qualityOfService = .background
        scheduler.repeats = true
        scheduler.interval = coordinatorConfiguration.interval
        scheduler.tolerance = coordinatorConfiguration.tolerance
        self.scheduler = scheduler
        schedulerDeferralProbe = FileSearchSchedulerDeferralProbe(scheduler: scheduler)
        indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: rootProvider,
            monitoredAccess: monitoredAccess,
            activityGate: activityGate,
            configuration: indexerConfiguration,
            defaultsStore: defaultsStore
        )
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        let deferralProbe = schedulerDeferralProbe
        scheduler.schedule { [weak self] completion in
            guard !deferralProbe.shouldDefer() else {
                completion(.deferred)
                return
            }
            guard let self else {
                completion(.finished)
                return
            }
            Task {
                let result = await self.runIfPossible(requireStarted: true, trigger: .scheduled)
                switch result {
                case .deferred:
                    completion(.deferred)
                case .completed, .limited, .noChanges, .failed:
                    // Failures are not system workload deferrals. Report the
                    // failure in UI, but do not request an immediate retry of
                    // the same broken full pass from the OS scheduler.
                    completion(.finished)
                }
            }
        }

        let delay = configuration.firstRunDelay
        firstRunTask = Task { [weak self] in
            do {
                try await Task<Never, Never>.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000)
                )
                _ = await self?.runIfPossible(requireStarted: true, trigger: .startup)
            } catch {
                return
            }
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        firstRunTask?.cancel()
        firstRunTask = nil
        eventRunTask?.cancel()
        eventRunTask = nil
        eventBatchWait?.cancel()
        eventBatchWait = nil
        lastEventCompletion = nil
        eventMonitoringAvailable = nil
        pendingPrebatched = false
        previousTurnWasAudit = false
        activeApplicationRun = false
        pendingEventRun = false
        pendingApplicationPaths.removeAll()
        activeRunTask?.cancel()
        activeRunTask = nil
        activeRunID = nil
        activeFullPassID = nil
        interruptedFullPassID = nil
        scheduler.invalidate()
    }

    /// Test/manual maintenance hook. Product UI should not call this from a
    /// query action; normal operation is `start()` plus scheduled triggers.
    @discardableResult
    func runNow() async -> FileSearchBackgroundIndexRunResult {
        await runIfPossible(requireStarted: false)
    }

    private func preemptForApplicationChange() {
        // New application revisions are durable. Let the current short app
        // pass publish, then process the next batch instead of starving it.
        guard !activeApplicationRun else { return }
        if let activeFullPassID { interruptedFullPassID = activeFullPassID }
        activeRunTask?.cancel()
    }

    /// Coalesce ordinary events; application changes can preempt a long scan.
    /// Cancellation never publishes a partial generation, and all events stay
    /// durable until their replacement metadata is committed.
    func fileEventsDidArrive(applicationPaths: Set<String> = [], prebatched: Bool = false) {
        guard isStarted else { return }
        pendingEventRun = true
        pendingPrebatched = pendingPrebatched || prebatched
        pendingApplicationPaths.formUnion(applicationPaths)
        if !applicationPaths.isEmpty {
            eventBatchWait?.cancel()
            preemptForApplicationChange()
        }
        guard eventRunTask == nil else { return }
        eventRunTask = Task { [weak self] in
            await self?.drainFileEvents()
        }
    }

    func setEventMonitoringAvailable(_ available: Bool) {
        eventMonitoringAvailable = available
    }

    func eventIngestDelay() -> Duration {
        if pendingApplicationPaths.isEmpty, interruptedFullPassID == nil,
           let lastEventCompletion, lastEventCompletion.duration(to: .now) < .seconds(30) {
            return max(configuration.fileEventDelay, configuration.sustainedEventDelay)
        }
        return configuration.fileEventDelay
    }

    private func drainFileEvents() async {
        // A stopped task must not clear a new runner created after restart.
        defer { if !Task.isCancelled { eventRunTask = nil } }
        while pendingEventRun && isStarted && !Task.isCancelled {
            // Runtime batches already waited before persisting. Urgent
            // applications and explicit wakeups retain their interruptible delay.
            if !pendingPrebatched || !pendingApplicationPaths.isEmpty {
                let extra = eventIngestDelay() - configuration.fileEventDelay
                if extra > .zero {
                    let wait = Task<Void, Never> { try? await Task.sleep(for: extra) }
                    eventBatchWait = wait
                    await wait.value
                    guard isStarted, !Task.isCancelled else { return }
                    eventBatchWait = nil
                }
                do { try await Task.sleep(for: configuration.fileEventDelay) }
                catch { return }
            }
            if !pendingApplicationPaths.isEmpty { preemptForApplicationChange() }
            while let activeRunTask, isStarted, !Task.isCancelled {
                _ = await activeRunTask.value
                await Task.yield()
            }
            guard isStarted, !Task.isCancelled else { return }
            // Events received during the delay are part of this batch. Clear
            // the flag before the next suspension, so later arrivals survive.
            pendingEventRun = false
            pendingPrebatched = false
            let applications = pendingApplicationPaths
            pendingApplicationPaths.removeAll()
            // After the urgent delta, finish the same full pass before an
            // ordinary delta can consume its dirty root and checkpoint.
            let resume = applications.isEmpty && interruptedFullPassID != nil
            if applications.isEmpty && !resume {
                // A running scan may already have consumed every notification.
                // Avoid leases, bookmark resolution and a full indexer startup.
                // On read failure let the indexer report the error as usual.
                if (try? await indexer.hasPendingChanges()) == false { continue }
                guard isStarted, !Task.isCancelled else { return }
                if activeRunTask != nil || !pendingApplicationPaths.isEmpty {
                    pendingEventRun = true
                    continue
                }
            }
            let result = await runIfPossible(requireStarted: true, forcedMode: resume ? .full : .incremental,
                resourceProfile: applications.isEmpty ? .automatic : .fast,
                requestedChangePaths: applications.isEmpty ? nil : applications,
                trigger: applications.isEmpty ? .fileEvents : .applicationChange)
            guard isStarted, !Task.isCancelled else { return }
            if case .deferred = result {
                if !pendingApplicationPaths.isEmpty { continue }
                // The normal background schedule retries blocked work. Do not
                // spin while capture, OCR or system pressure holds the gate.
                return
            }
            if interruptedFullPassID != nil {
                pendingEventRun = true
                continue
            }
            if applications.isEmpty {
                guard case .completed = result else { continue }
                if !resume { lastEventCompletion = .now }
            }
            if !pendingEventRun, (try? await indexer.hasPendingChanges()) == true, !Task.isCancelled {
                pendingEventRun = true
            }
        }
    }

    /// Explicit settings action. Unlike a query, this is a user-authorized
    /// complete rebuild and uses the bounded fast profile immediately.
    @discardableResult
    func rebuildNow() async -> FileSearchBackgroundIndexRunResult {
        await runIfPossible(
            requireStarted: false,
            forcedMode: .full,
            resourceProfile: .fast, trigger: .manual
        )
    }

    /// Refreshes exactly one configured root. Calls are serialized by the
    /// coordinator; callers may retry a deferred result to form a UI queue.
    @discardableResult
    func rebuildRootNow(path: String) async -> FileSearchBackgroundIndexRunResult {
        await runIfPossible(
            requireStarted: false,
            forcedMode: .incremental,
            resourceProfile: .fast,
            requestedRootPaths: [
                URL(fileURLWithPath: path, isDirectory: true)
                    .standardizedFileURL.path
            ], trigger: .manualRoot
        )
    }

    func setSearchPanelActive(_ isActive: Bool) async {
        await activityGate.setActivity(isActive, blocker: .searchPanel)
    }

    func setCaptureActive(_ isActive: Bool) async {
        await activityGate.setActivity(isActive, blocker: .capture)
    }

    func setOCRActive(_ isActive: Bool) async {
        await activityGate.setActivity(isActive, blocker: .ocr)
    }

    func setFileOperationActive(_ isActive: Bool) async {
        await activityGate.setActivity(isActive, blocker: .fileOperation)
    }

    private func runIfPossible(
        requireStarted: Bool,
        forcedMode: FileSearchBackgroundIndexMode? = nil,
        resourceProfile: FileSearchIndexResourceProfile = .automatic,
        requestedRootPaths: Set<String>? = nil,
        requestedChangePaths: Set<String>? = nil,
        trigger: FileSearchIndexTrigger = .direct
    ) async -> FileSearchBackgroundIndexRunResult {
        guard !requireStarted || isStarted else { return .deferred }
        guard activeRunTask == nil else { return .deferred }

        let mode: FileSearchBackgroundIndexMode
        var targets = requestedRootPaths
        if let forcedMode {
            mode = forcedMode
        } else if pendingFullIndex || interruptedFullPassID != nil {
            // A single explicit rebuild uses the ordinary recovery budgets.
            // The urgent delta itself must not consume the rebuild request.
            mode = .full
        } else if shouldRetryIndividually {
            mode = .incremental
        } else {
            let plan = await nextPlan(trigger: trigger, requireStarted: requireStarted)
            mode = plan.mode
            if let root = plan.auditRoot {
                // An application event may have arrived while reading the queue.
                // Do not start a new audit ahead of it or take a suspended pass.
                guard pendingApplicationPaths.isEmpty, interruptedFullPassID == nil,
                      eventMonitoringAvailable == true else { return .deferred }
                targets = [root]
            }
            // Mode lookup yields the actor. Do not replace a run that started meanwhile.
            guard activeRunTask == nil, !requireStarted || isStarted else { return .deferred }
        }
        if forcedMode == nil {
            previousTurnWasAudit = mode == .full && targets != nil
        }
        // Only an all-root pass owns the full-pass resume token and timestamp.
        // A cancelled single-root audit resumes via its own durable checkpoint.
        let passID = mode == .full && targets == nil && resourceProfile == .automatic
            ? (interruptedFullPassID ?? UUID()) : nil
        if mode == .full && targets == nil { interruptedFullPassID = nil }
        activeFullPassID = passID
        activeApplicationRun = trigger == .applicationChange
        let taskPriority: TaskPriority = resourceProfile == .fast
            ? .utility
            : .background
        let task = Task(priority: taskPriority) { [indexer, targets] in
            await indexer.run(
                mode: mode,
                resourceProfile: resourceProfile,
                requestedRootPaths: targets,
                requestedChangePaths: requestedChangePaths,
                trigger: trigger,
                fullPassID: passID
            )
        }
        let runID = UUID()
        activeRunTask = task
        activeRunID = runID
        let result = await task.value

        // `stop()` can cancel this run and a manual/restarted run can begin
        // while the cancelled indexer is still unwinding. Only the task that
        // still owns the slot may clear it or publish full-index metadata.
        guard activeRunID == runID else { return result }
        activeRunTask = nil
        activeRunID = nil
        activeFullPassID = nil
        activeApplicationRun = false

        if mode == .full && targets == nil {
            if result != .deferred {
                pendingFullIndex = false
                interruptedFullPassID = nil
            }
            // Healthy roots are already published. Keep a failed pass separate
            // from the last successful pass; dirty roots retry independently.
            switch result {
            case .failed:
                if await indexer.queuedFailedRoots {
                    defaultsStore.set(Date().timeIntervalSince1970, forKey: failedAttemptKey)
                }
            case .completed, .limited:
                if defaultsStore.double(forKey: failedAttemptKey) > 0 {
                    defaultsStore.set(0, forKey: failedAttemptKey)
                }
            case .deferred, .noChanges: break
            }
        }
        guard targets == nil else { return result }
        if case let .completed(mode: .full, roots, _) = result,
           roots > 0 {
            defaultsStore.set(
                Date().timeIntervalSince1970,
                forKey: configuration.lastFullIndexDefaultsKey
            )
            defaultsStore.set(Double(maximumIndexedItems), forKey: completedCapacityDefaultsKey)
        }
        if case .limited(mode: .full, _, _) = result {
            defaultsStore.set(Date().timeIntervalSince1970,
                forKey: configuration.lastFullIndexDefaultsKey + ".limitedAttempt")
            defaultsStore.set(Double(maximumIndexedItems), forKey: completedCapacityDefaultsKey)
        }
        return result
    }

    private var failedAttemptKey: String { configuration.lastFullIndexDefaultsKey + ".failedAttempt" }

    private var shouldRetryIndividually: Bool {
        let failedAt = defaultsStore.double(forKey: failedAttemptKey)
        guard failedAt > 0 else { return false }
        let age = Date().timeIntervalSince1970 - failedAt
        return age >= 0 && age < (eventMonitoringAvailable != false || !isStarted
            ? configuration.fullIndexInterval : configuration.fallbackFullIndexInterval)
    }

    private var completedCapacityDefaultsKey: String {
        configuration.lastFullIndexDefaultsKey + ".maximumIndexedItems"
    }

    private struct Plan {
        let mode: FileSearchBackgroundIndexMode
        var auditRoot: String?
    }

    private func nextPlan(trigger: FileSearchIndexTrigger, requireStarted: Bool) async -> Plan {
        let full = Plan(mode: .full)
        let incremental = Plan(mode: .incremental)
        let lastCommittedIndex: Date?
        do {
            lastCommittedIndex = try await indexer.lastSuccessfulIndexDate()
        } catch {
            return full
        }
        guard lastCommittedIndex != nil else { return full }
        // Capacity upgrades and pre-scheduler installs need a complete pass.
        if defaultsStore.double(forKey: completedCapacityDefaultsKey) < Double(maximumIndexedItems),
           (try? await indexer.hasReachedLimit()) == true {
            return full
        }
        let storedTimestamp = max(defaultsStore.double(
            forKey: configuration.lastFullIndexDefaultsKey
        ), defaultsStore.double(forKey: configuration.lastFullIndexDefaultsKey + ".limitedAttempt"))
        guard storedTimestamp > 0 else { return full }
        let lastFullDate = Date(timeIntervalSince1970: storedTimestamp)
        let now = Date()
        let unmonitored = requireStarted && eventMonitoringAvailable == false
        let interval = unmonitored ? configuration.fallbackFullIndexInterval : configuration.fullIndexInterval
        guard now.timeIntervalSince(lastFullDate) >= interval else { return incremental }
        if unmonitored { return full }
        // On launch catch up from the persisted cursor first. A seven-day
        // deadline alone must not make a healthy launch rewalk every grant.
        guard trigger != .startup else { return incremental }
        guard let auditRoots else { return full }
        guard eventMonitoringAvailable == true else { return incremental }
        do {
            let roots = try await auditRoots()
            // last_success is updated atomically with each root's publication.
            // It is the rotation cursor across restarts. A failed or interrupted
            // root stays due, without timestamping any of the other grants.
            let due = roots.filter {
                $0.hasCommittedGeneration
                    && now.timeIntervalSince($0.lastSuccessfulIndexAt ?? .distantPast) >= interval
            }.sorted {
                ($0.lastSuccessfulIndexAt ?? .distantPast) < ($1.lastSuccessfulIndexAt ?? .distantPast)
            }
            guard !due.isEmpty else { return incremental }
            let ready = try await sink.readyDirtyPaths(limit: dirtyPathLimit)
            // A busy or inaccessible grant cannot veto audits of other roots.
            // Conversely, reserve the next scheduler turn for pending recovery;
            // event callbacks and explicit rebuilds have their own triggers.
            if previousTurnWasAudit {
                if !ready.isEmpty { return incremental }
                for root in roots where !root.hasCommittedGeneration {
                    if try await !sink.isRetryDelayed(URL(fileURLWithPath: root.rootPath, isDirectory: true)) {
                        return incremental
                    }
                }
            }
            let owners = FileSearchChangeRoots(roots.map {
                .init(url: URL(fileURLWithPath: $0.rootPath, isDirectory: true), scope: .files)
            })
            let busy = Set(ready.compactMap { owners.owner(of: $0.path)?.path })
            for root in due where !busy.contains(root.rootPath) {
                // Leave resumable work to its queued owner. A crash before the
                // first checkpoint can leave only a staging token and no event.
                if root.isIndexing, try await sink.checkpoint(forRoot: root.rootPath) != nil { continue }
                if try await !sink.isRetryDelayed(URL(fileURLWithPath: root.rootPath, isDirectory: true)) {
                    return Plan(mode: .full, auditRoot: root.rootPath)
                }
            }
        } catch {
            // A failed audit lookup must not turn a healthy event stream into
            // an unbounded whole-machine scan. The normal scheduler retries.
            return incremental
        }
        return incremental
    }
}

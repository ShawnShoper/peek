import Carbon.HIToolbox
import CoreServices
import Combine
import SQLite3
import SwiftUI
import XCTest
@testable import PEEK

final class FileSearchTests: XCTestCase {
    func testInitialPassPreservesPerFileNamesAndLocalizedKinds() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = ["alpha.txt", "beta.txt", "gamma.md", "テスト.txt", "another.unknown-peek", "bare"]
            .map { root.appendingPathComponent($0) }
        for file in files { try Data("test".utf8).write(to: file) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), configuration: indexingTestConfiguration)
        let completed = await indexer.run(mode: .full)
        XCTAssertEqual(completed, .completed(mode: .full, roots: 1, items: files.count + 1))
        for file in files {
            let labels = try file.resourceValues(forKeys: [.localizedNameKey, .localizedTypeDescriptionKey])
            let displayName = labels.localizedName ?? file.lastPathComponent
            let matches = try await store.query(.init(query: displayName, includeHidden: true))
            let result = try XCTUnwrap(matches.results.first { $0.item.id == file.standardizedFileURL.path })
            XCTAssertEqual(result.item.displayName, displayName)
            if let kind = labels.localizedTypeDescription { XCTAssertEqual(result.item.typeDescription, kind) }
        }
        await store.close()
    }

    func testDenseRetentionSurvivesReopenAndLaterReplacement() async throws {
        let context = makeContext()
        let root = context.directory
        let files = (0..<128).map {
            item(path: root.path + "/unit-\($0)", name: "unit-\($0)", kind: .file)
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(files, in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        let saved = FileSearchScanCheckpoint(
            token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: files[99].id, descend: false,
            indexed: files.count, statistics: .init(indexedFiles: files.count)
        )
        try await store.upsert(files, in: token, checkpoint: saved)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 1)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_retained", at: context.databaseURL), 0)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM roots WHERE scan_checkpoint LIKE 'ranges:%'",
                                       at: context.databaseURL), 1)
        await store.close()
        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        let restored = try await reopened.checkpoint(forRoot: root.path)
        XCTAssertEqual(restored?.token, token)
        try await reopened.upsert([item(path: files[70].id, name: "new-name", kind: .folder)], in: token)
        let pending = try await reopened.query(.init(query: "new-name"))
        XCTAssertTrue(pending.results.isEmpty)
        try await reopened.commitRootGeneration(token)
        let metadata = try await reopened.metadata()
        XCTAssertEqual(metadata.statistics.indexedFiles, 127)
        XCTAssertEqual(metadata.statistics.indexedFolders, 1)
        let updated = try await reopened.query(.init(query: "new-name"))
        XCTAssertEqual(updated.results.first?.item.id, files[70].id)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 0)
        await reopened.close()
    }

    func testMoveIntoGapDoesNotInheritRetentionFromNeighboringKeys() async throws {
        let context = makeContext()
        let root = URL(fileURLWithPath: "/authorized", isDirectory: true)
        let files = (0..<20).map {
            item(path: root.path + "/entry-\($0 + 100)", name: "entry-\($0 + 100)", kind: .file)
        }
        let source = root.appendingPathComponent("outside")
        let destination = root.appendingPathComponent("entry-110b")
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(files + [item(path: source.path, name: "outside", kind: .file)], in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        let saved = FileSearchScanCheckpoint(
            token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: files[19].id, descend: false,
            indexed: files.count, statistics: .init(indexedFiles: files.count)
        )
        try await store.upsert(files, in: token, checkpoint: saved)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 1)
        try await store.movePathPrefix(from: source, to: destination)
        try await store.commitRootGeneration(token)
        let metadata = try await store.metadata()
        XCTAssertEqual(metadata.statistics.indexedFiles, files.count)
        let pending = try await store.dirtyRevision(for: destination.path)
        XCTAssertNotNil(pending)
        let changed = try await store.query(.init(query: "outside"))
        XCTAssertTrue(changed.results.isEmpty)
        await store.close()
    }

    func testLegacyDeltaResumesWithRangesAndRollsBackFailedPublication() async throws {
        let context = makeContext()
        let root = context.directory
        let files = (0..<33).map {
            item(path: root.path + "/key-\($0 + 100)", name: "key-\($0 + 100)", kind: .file)
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(files, in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        let partial = FileSearchScanCheckpoint(
            token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: files[0].id, descend: false,
            indexed: 1, statistics: .init(indexedFiles: 1)
        )
        try await store.upsert([files[0]], in: token, checkpoint: partial)
        await store.close()

        // Simulate the previous v9 store, suspended after one ordinary key.
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        let legacy = """
            DROP TABLE scan_ranges;
            UPDATE roots SET scan_checkpoint = 'delta:' || substr(scan_checkpoint, 8);
            """
        XCTAssertEqual(sqlite3_exec(writer, legacy, nil, nil, nil), SQLITE_OK)
        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        let restored = try await reopened.checkpoint(forRoot: root.path)
        XCTAssertEqual(restored?.token, token)
        let saved = FileSearchScanCheckpoint(
            token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: files[31].id, descend: false,
            indexed: 32, statistics: .init(indexedFiles: 32)
        )
        try await reopened.upsert(Array(files[1...31]), in: token, checkpoint: saved)
        let fail = """
            CREATE TRIGGER fail_publication BEFORE DELETE ON scan_retained
            BEGIN SELECT RAISE(ABORT, 'rollback ranges'); END;
            """
        XCTAssertEqual(sqlite3_exec(writer, fail, nil, nil, nil), SQLITE_OK)
        do {
            try await reopened.commitRootGeneration(token)
            XCTFail("Publication must roll back")
        } catch FileSearchIndexStoreError.sqlite(let message, _) {
            XCTAssertTrue(message.contains("rollback ranges"))
        }
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 1)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries", at: context.databaseURL), 33)
        XCTAssertEqual(sqlite3_exec(writer, "DROP TRIGGER fail_publication", nil, nil, nil), SQLITE_OK)
        try await reopened.commitRootGeneration(token)
        let stats = try await reopened.metadata().statistics
        XCTAssertEqual(stats.indexedFiles, 32)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 0)
        await reopened.close()
    }

    func testRetainedRangesNeverCoverHolesOrOvercountProtectedSubtrees() async throws {
        let context = makeContext()
        let root = context.directory
        let dir = root.path + "/外层_%"
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let files = (0..<96).map {
            item(path: dir + "/a/entry-\($0)", name: "entry-\($0)", kind: .file)
        }
        let parent = item(path: dir + "/a", name: "a", kind: .folder)
        let gap = item(path: dir + "/a-b", name: "must-disappear", kind: .file)
        let nearby = item(path: dir + "-sibling", name: "untouched", kind: .file)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(files + [parent, gap, nearby], in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        let saved = FileSearchScanCheckpoint(
            token: token, target: dir, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: files[9].id, descend: false,
            indexed: files.count + 1, statistics: .init(indexedFiles: files.count, indexedFolders: 1)
        )
        // A DFS walk visits a/entry before a-b. One duplicate must not
        // compensate for the deleted sibling in a range count.
        try await store.upsert([parent] + files + [files[0]], in: token, checkpoint: saved)
        XCTAssertGreaterThan(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 0)
        let protected = try await store.preserveCommittedEntries(
            under: dir + "/a", excluding: [], in: token, afterPath: nil, limit: 128)
        XCTAssertTrue(protected.entries.isEmpty)
        try await store.upsert([item(path: files[88].id, name: "changed", kind: .folder)], in: token)
        try await store.commitSubtreeGeneration(token, path: dir)
        let stats = try await store.metadata().statistics
        XCTAssertEqual(stats.indexedFiles, 96)
        XCTAssertEqual(stats.indexedFolders, 2)
        let removed = try await store.query(.init(query: "must-disappear"))
        let kept = try await store.query(.init(query: "untouched"))
        XCTAssertTrue(removed.results.isEmpty)
        XCTAssertEqual(kept.results.first?.item.id, nearby.id)
        await store.close()
    }

    func testRetainedPathCleanupRollsBackEarlierPagesAndIsolatesOtherRoots() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        let other = root.appendingPathComponent("Other", isDirectory: true)
        let batch = FileSearchCleanup.maximumBatchSize
        let last = item(path: root.path + "/zz-last", name: "zz-last", kind: .file)
        let files = (0..<batch).map {
            item(path: root.path + "/file-\($0)", name: "file-\($0)", kind: .file)
        } + [last]
        let sibling = item(path: other.path + "/keep", name: "keep", kind: .file)
        for (directory, items) in [(root, files), (other, [sibling])] {
            let token = try await store.beginRootGeneration(rootURL: directory)
            try await store.upsert(items, in: token)
            try await store.commitRootGeneration(token)
        }
        let pending = try await store.beginComparison(rootURL: other)
        try await store.upsert([sibling], in: pending)
        let token = try await store.beginComparison(rootURL: root)
        try await store.upsert(files, in: token)
        let count = "SELECT count(*) FROM scan_retained"
        XCTAssertEqual(try indexScalar(count, at: context.databaseURL), Int32(batch + 2))
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        let failLastPage = """
            CREATE TRIGGER fail_last BEFORE DELETE ON scan_retained
            WHEN OLD.path LIKE '%/zz-last' BEGIN SELECT RAISE(ABORT, 'last page'); END;
            """
        XCTAssertEqual(sqlite3_exec(writer, failLastPage, nil, nil, nil), SQLITE_OK)
        do {
            try await store.commitRootGeneration(token)
            XCTFail("The last page must fail")
        } catch FileSearchIndexStoreError.sqlite(let message, _) {
            XCTAssertTrue(message.contains("last page"))
        }
        XCTAssertEqual(try indexScalar(count, at: context.databaseURL), Int32(batch + 2))
        XCTAssertEqual(sqlite3_exec(writer, "DROP TRIGGER fail_last", nil, nil, nil), SQLITE_OK)
        try await store.commitRootGeneration(token)
        XCTAssertEqual(try indexScalar(count, at: context.databaseURL), 1)
        try await store.abortRootGeneration(pending)
        XCTAssertEqual(try indexScalar(count, at: context.databaseURL), 0)
        await store.close()
    }

    func testComparisonStagesOnlyChangesAndPublishesCountsAtomically() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let original = try await store.beginRootGeneration(rootURL: root)
        let stable = (0..<50).map { item(path: root.path + "/same\($0)", name: "same\($0)", kind: .file) }
        let old = item(path: root.path + "/change", name: "previous", kind: .file)
        let removed = item(path: root.path + "/removed", name: "removed", kind: .file)
        try await store.upsert(stable + [old, removed], in: original)
        try await store.commitRootGeneration(original)
        let next = stable + [
            item(path: old.id, name: "replacement", kind: .folder),
            item(path: root.path + "/added", name: "added", kind: .file)
        ]
        let trial = try await store.beginComparison(rootURL: root)
        try await store.upsert(next, in: trial)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_retained", at: context.databaseURL), 50)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE generation = \(trial.generation)",
                                       at: context.databaseURL), 2)
        let visible = try await store.query(.init(query: "previous"))
        XCTAssertEqual(visible.results.count, 1)
        let hidden = try await store.query(.init(query: "replacement"))
        XCTAssertTrue(hidden.results.isEmpty)
        try await store.abortRootGeneration(trial)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_retained", at: context.databaseURL), 0)
        let token = try await store.beginComparison(rootURL: root)
        XCTAssertGreaterThan(token.generation, trial.generation)
        try await store.upsert([old, old], in: token)
        try await store.upsert(next, in: token)
        try await store.markDirty(root.appendingPathComponent("arrived"))
        try await store.commitRootGeneration(token)
        let stats = try await store.metadata().statistics
        XCTAssertEqual(stats.indexedFiles, 51)
        XCTAssertEqual(stats.indexedFolders, 1)
        let fresh = try await store.query(.init(query: "replacement"))
        XCTAssertEqual(fresh.results.count, 1)
        let gone = try await store.query(.init(query: "removed"))
        XCTAssertTrue(gone.results.isEmpty)
        let dirty = try await store.dirtyPaths()
        XCTAssertEqual(dirty.map(\.lastPathComponent), ["arrived"])
        let later = try await store.beginComparison(rootURL: root)
        XCTAssertGreaterThan(later.generation, token.generation)
        do {
            try await store.commitRootGeneration(token)
            XCTFail("a stale token should never publish another comparison")
        } catch FileSearchIndexStoreError.staleGeneration {}
        try await store.abortRootGeneration(later)
        await store.close()
    }

    func testSubtreeComparisonLeavesPrefixNeighborsAndUnchangedRowsIntact() async throws {
        let context = makeContext()
        let root = context.directory
        let path = root.path + "/Module"
        let stable = item(path: path + "/same", name: "same", kind: .file)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([
            stable, item(path: path + "/gone", name: "gone", kind: .file),
            item(path: path + "-other", name: "neighbor", kind: .folder)
        ], in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        try await store.upsert([stable, item(path: path, name: "Module", kind: .folder)], in: token)
        try await store.commitSubtreeGeneration(token, path: path)
        let stats = try await store.metadata().statistics
        XCTAssertEqual(stats.indexedFolders, 2)
        XCTAssertEqual(stats.indexedFiles, 1)
        let stableCount = try await store.committedItemCount(under: path, rootPath: root.path)
        XCTAssertEqual(stableCount, 2)
        let unrelated = try await store.query(.init(query: "neighbor"))
        XCTAssertEqual(unrelated.results.count, 1)
        await store.close()
    }

    func testFailedFullPassRetriesOnlyFailedRootAfterRelaunch() async throws {
        let context = makeContext()
        let missing = context.directory.appendingPathComponent("Missing", isDirectory: true)
        let healthy = context.directory.appendingPathComponent("Healthy", isDirectory: true)
        try FileManager.default.createDirectory(at: healthy, withIntermediateDirectories: true)
        let suite = "PEEK-Retry-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let provider: FileSearchBackgroundRootProvider = { _ in .init(roots: [
            .init(url: missing, scope: .files), .init(url: healthy, scope: .files)
        ]) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let first = FileSearchIndexCoordinator(sink: store, rootProvider: provider, activityGate: .init(),
            indexerConfiguration: indexingTestConfiguration, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let failed = await first.runNow()
        guard case .failed = failed else { return XCTFail("expected a failed root: \(failed)") }
        let queued = try await store.dirtyPaths()
        XCTAssertEqual(queued.map(\.path), [missing.path])
        await store.close()

        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        let restarted = FileSearchIndexCoordinator(sink: reopened, rootProvider: provider, activityGate: .init(),
            indexerConfiguration: indexingTestConfiguration, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let waiting = await restarted.runNow()
        XCTAssertEqual(waiting, .noChanges)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        try await reopened.deferRetry(missing, now: Date(timeIntervalSinceNow: -86_500))
        let recovered = await restarted.runNow()
        XCTAssertEqual(recovered, .completed(mode: .incremental, roots: 1, items: 1))
        let dirty = try await reopened.dirtyPaths()
        XCTAssertTrue(dirty.isEmpty)
        let count = try await reopened.committedItemCount()
        XCTAssertEqual(count, 2)
        await reopened.close()
    }

    func testWriteMeterUsesDeltasAndWarnsOncePerLocalDay() throws {
        let suite = "PEEK-Writes-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persisted = FileSearchIndexDefaultsStore(defaults: defaults)
        let today = Date()
        let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: today))
        var meter = FileSearchWriteMeter()
        let threshold = FileSearchWriteMeter.warningBytes
        meter.begin(bytes: 100)
        XCTAssertFalse(meter.record(100, in: persisted, date: today))
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
        XCTAssertFalse(meter.record(threshold, in: persisted, date: today))
        XCTAssertTrue(meter.record(threshold + 100, in: persisted, date: today))
        meter.begin(bytes: 0)
        XCTAssertFalse(meter.record(50, in: persisted, date: today))
        XCTAssertEqual(meter.runBytes, 50)
        XCTAssertEqual(FileSearchWriteMeter.bytes(in: persisted, on: today), threshold + 50)
        XCTAssertEqual(FileSearchWriteMeter.bytes(in: persisted, on: tomorrow), 0)
        XCTAssertTrue(meter.record(threshold + 50, in: persisted, date: tomorrow))
        XCTAssertEqual(FileSearchWriteMeter.bytes(in: persisted, on: tomorrow), threshold)
    }

    func testEventAndScheduledMaintenanceBoundOldGenerationCleanup() async {
        let sink = MultiBatchCleanupSink(remainingBatches: 12)
        let indexer = FileSearchBackgroundIndexer(sink: sink, rootProvider: { _ in .init(roots: []) },
            activityGate: .init(), configuration: indexingTestConfiguration)
        let event = await indexer.run(mode: .incremental, trigger: .fileEvents)
        XCTAssertEqual(event, .noChanges)
        let afterEvent = await sink.orphanCleanupCallCount()
        XCTAssertEqual(afterEvent, 0)
        let scheduled = await indexer.run(mode: .incremental, trigger: .scheduled)
        XCTAssertEqual(scheduled, .noChanges)
        let afterSchedule = await sink.orphanCleanupCallCount()
        XCTAssertEqual(afterSchedule, 4)
    }

    func testIndexStatisticsDoNotTriggerAnotherScanOfPreferences() {
        let path = FileSearchEventStream.preferencesPath
        let root = URL(fileURLWithPath: path).deletingLastPathComponent()
        let other = root.appendingPathComponent("other.plist")
        let changes = FileSearchEventStream.changedURLs([
            .init(path: path, flags: 0, id: 1),
            .init(path: path + ".tmp", flags: 0, id: 2),
            .init(path: other.path, flags: 0, id: 3)
        ], roots: [.init(url: root, scope: .files)], policy: .init(paths: []))
        XCTAssertEqual(changes.map(\.path), [other.path])
    }

    func testOnlyExplicitInvalidationsEscalateDirectoryEvents() {
        let root = URL(fileURLWithPath: "/Users/Fixture", isDirectory: true)
        let roots = [FileSearchBackgroundRoot(url: root, scope: .files)]
        let leaf = root.appendingPathComponent("Edited.swift")
        let events: [FileSearchFileEvent] = [
            .init(path: root.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod), id: 1),
            .init(path: root.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified |
                kFSEventStreamEventFlagItemIsDir), id: 2),
            .init(path: leaf.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified), id: 3)
        ]
        let paths = FileSearchEventStream.changedURLs(events, roots: roots, policy: .init(paths: []))
        XCTAssertEqual(paths.map(\.path), [leaf.path])
        for flag in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagRootChanged,
                     kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagUserDropped] {
            let recovery = FileSearchEventStream.changedURLs(
                [.init(path: root.path, flags: FSEventStreamEventFlags(flag), id: 4)],
                roots: roots, policy: .init(paths: []))
            XCTAssertEqual(recovery.map(\.path), [root.path])
        }
    }

    func testDirectChildCreatedDuringScanQueuesOnlyThatChild() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent("Root", isDirectory: true)
        let child = root.appendingPathComponent("added-during-scan.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let sink = ObservingBackgroundIndexSink(store: store, afterUpsert: { _ in
            try Data().write(to: child)
            try await store.recordFileEvents([child], cursor: 17)
        })
        let provider: FileSearchBackgroundRootProvider = { _ in .init(roots: [.init(url: root, scope: .files)]) }
        let initial = FileSearchBackgroundIndexer(sink: sink, rootProvider: provider, activityGate: .init())
        let built = await initial.run(mode: .full)
        XCTAssertEqual(built, .completed(mode: .full, roots: 1, items: 1))
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(pending.map(\.path), [child.path])
        let delta = FileSearchBackgroundIndexer(sink: store, rootProvider: provider, activityGate: .init())
        let updated = await delta.run(mode: .incremental)
        XCTAssertEqual(updated, .completed(mode: .incremental, roots: 1, items: 1))
        let idle = await delta.run(mode: .incremental)
        XCTAssertEqual(idle, .noChanges)
        await store.close()
    }

    func testNewRootDoesNotPromoteAnUnrelatedLeafEvent() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let existing = context.directory.appendingPathComponent("Existing", isDirectory: true)
        let fresh = context.directory.appendingPathComponent("Fresh", isDirectory: true)
        for folder in [existing, fresh] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let changed = existing.appendingPathComponent("changed.txt")
        try Data().write(to: changed)
        try Data().write(to: existing.appendingPathComponent("unrelated.txt"))
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: existing)
        try await store.commitRootGeneration(token)
        try await store.markDirty(changed)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: existing, scope: .files), .init(url: fresh, scope: .files)])
        }, activityGate: .init())
        let outcome = await indexer.run(mode: .incremental)
        XCTAssertEqual(outcome, .completed(mode: .incremental, roots: 2, items: 2))
        let other = try await store.query(.init(query: "unrelated.txt"))
        XCTAssertTrue(other.results.isEmpty)
        let serial = try indexScalar("SELECT int_value FROM index_state WHERE key = 'scan_serial'", at: context.databaseURL)
        XCTAssertEqual(Int64(serial), token.generation + 1, "Only the new root should allocate a staging generation")
        await store.close()
    }

    func testInterruptedScanReopensAtCommittedBatchAndPreservesLaterEvents() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent("Root", isDirectory: true)
        let group = root.appendingPathComponent("Group", isDirectory: true)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        for n in 0..<95 { try Data().write(to: group.appendingPathComponent("file-\(n).txt")) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([item(path: root.appendingPathComponent("previous.txt").path,
                                     name: "previous.txt", kind: .file)], in: old)
        try await store.commitRootGeneration(old)
        try await store.markDirty(root)
        let provider: FileSearchBackgroundRootProvider = { _ in .init(roots: [.init(url: root, scope: .files)]) }
        let first = ObservingBackgroundIndexSink(store: store, afterUpsert: { _ in throw CancellationError() })
        let config = FileSearchBackgroundIndexerConfiguration(initialMicroBatchSize: 32)
        let indexer = FileSearchBackgroundIndexer(sink: first, rootProvider: provider,
            activityGate: .init(), configuration: config)
        let interrupted = await indexer.run(mode: .incremental)
        XCTAssertEqual(interrupted, .deferred)
        let saved = try await store.checkpoint(forRoot: root.path)
        XCTAssertEqual(saved?.indexed, 32)
        let previous = try await store.query(.init(query: "previous.txt"))
        let staged = try await store.query(.init(query: "file-0.txt"))
        XCTAssertEqual(previous.results.count, 1)
        XCTAssertTrue(staged.results.isEmpty)
        await store.close()

        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        try await reopened.reconcileRoots(retaining: [root])
        let later = group.appendingPathComponent("a-later.txt")
        try Data().write(to: later)
        try await reopened.recordFileEvents([later], cursor: 42)
        let reloaded = try await reopened.checkpoint(forRoot: root.path)
        XCTAssertEqual(reloaded?.token, saved?.token)
        XCTAssertTrue(reloaded?.lastPath.hasPrefix(root.path + "/") == true, "unexpected cursor under \(reloaded?.lastPath ?? "none")")
        let second = ObservingBackgroundIndexSink(store: reopened)
        let retry = FileSearchBackgroundIndexer(sink: second, rootProvider: provider, activityGate: .init(), configuration: config)
        let result = await retry.run(mode: .incremental)
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 97))
        let batches = await second.upsertBatchSizes()
        XCTAssertEqual(batches.reduce(0, +), 97 - 32, "a completed batch must never be written twice")
        let pending = try await reopened.dirtyPaths()
        XCTAssertEqual(pending.map(\.path), [later.path])
        let cleared = try await reopened.checkpoint(forRoot: root.path)
        XCTAssertNil(cleared)
        let delta = await retry.run(mode: .incremental)
        XCTAssertEqual(delta, .completed(mode: .incremental, roots: 1, items: 1))
        let total = try await reopened.committedItemCount()
        XCTAssertEqual(total, 98)
        await reopened.close()
    }

    func testNewRootInvalidationSupersedesCheckpointButNotActiveGeneration() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Dirty", isDirectory: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let active = try await store.beginRootGeneration(rootURL: root)
        let old = item(path: root.path + "/old", name: "old", kind: .file)
        try await store.upsert([old], in: active)
        try await store.commitRootGeneration(active)
        let token = try await store.beginRootGeneration(rootURL: root)
        let saved = FileSearchScanCheckpoint(
            token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: old.id, descend: false,
            indexed: 1, statistics: .init(indexedFiles: 1)
        )
        try await store.upsert([old], in: token, checkpoint: saved)
        let ready = try await store.checkpoint(forRoot: root.path)
        XCTAssertEqual(ready?.token, token)
        try await store.recordFileEvents([root], cursor: 220)
        let invalidated = try await store.checkpoint(forRoot: root.path)
        XCTAssertNil(invalidated)
        let visible = try await store.query(.init(query: "old"))
        XCTAssertEqual(visible.results.map(\.item.id), [old.id])
        await store.close()
    }

    func testFileMetadataRefreshDoesNotConsumeANewerEventOrChangeCounts() async throws {
        let context = makeContext()
        let root = context.directory
        let url = root.appendingPathComponent("status.txt")
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let active = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([item(path: url.path, name: "status.txt", kind: .file)], in: active)
        try await store.commitRootGeneration(active)
        try await store.markDirty(url)
        let initial = try await store.dirtyRevision(for: url.path)
        let cutoff = try XCTUnwrap(initial)
        try await store.markDirty(url)
        let fresh = FileSearchItem(url: url, displayName: "status.txt", kind: .file,
                                   typeDescription: "Text", isHidden: false, fileSize: 777)
        let updated = try await store.refreshFile(fresh, under: root.path, through: cutoff)
        XCTAssertTrue(updated)
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(pending.map(\.path), [url.path])
        let found = try await store.query(.init(query: "status"))
        XCTAssertEqual(found.results.first?.item.fileSize, 777)
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 1)
        let different = item(path: url.path, name: "localized name", kind: .file)
        let fallback = try await store.refreshFile(different, under: root.path, through: cutoff)
        XCTAssertFalse(fallback)
        await store.close()
    }

    func testUnchangedFileAcknowledgesOnlyItsRevisionWithoutUpdatingEntries() async throws {
        let context = makeContext()
        let root = context.directory
        let url = root.appendingPathComponent("stable.txt")
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        let file = item(path: url.path, name: "stable.txt", kind: .file)
        try await store.upsert([file], in: token)
        try await store.commitRootGeneration(token)
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        let forbid = """
            CREATE TRIGGER forbid_update BEFORE UPDATE ON entries
            BEGIN SELECT RAISE(ABORT, 'unexpected metadata write'); END;
            """
        XCTAssertEqual(sqlite3_exec(writer, forbid, nil, nil, nil), SQLITE_OK)
        try await store.markDirty(url)
        let first = try await store.dirtyRevision(for: url.path)
        try await store.markDirty(url)
        let last = try await store.dirtyRevision(for: url.path)
        let replay = try await store.refreshFile(file, under: root.path, through: XCTUnwrap(first))
        let pending = try await store.dirtyRevision(for: url.path)
        XCTAssertTrue(replay)
        XCTAssertEqual(pending, last)
        let acknowledged = try await store.refreshFile(file, under: root.path, through: XCTUnwrap(last))
        let remaining = try await store.dirtyPaths()
        XCTAssertTrue(acknowledged)
        XCTAssertTrue(remaining.isEmpty)
        await store.close()
    }

    func testTransientFileDoesNotAllocateAStagingGeneration() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(token)
        let url = root.appendingPathComponent("vanished.tmp")
        try await store.recordFileEvents([url], cursor: 1)
        let revision = try await store.dirtyRevision(for: url.path)
        try await store.recordFileEvents([url], cursor: 2)
        let replay = try await store.acknowledgeMissingPath(url.path, under: root.path, through: XCTUnwrap(revision))
        let newer = try await store.dirtyRevision(for: url.path)
        XCTAssertTrue(replay)
        XCTAssertGreaterThan(try XCTUnwrap(newer), try XCTUnwrap(revision))
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), configuration: indexingTestConfiguration)
        let result = await indexer.run(mode: .incremental)
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 0))
        let pending = try await store.dirtyPaths()
        XCTAssertTrue(pending.isEmpty)
        let serial = try indexScalar("SELECT int_value FROM index_state WHERE key = 'scan_serial'", at: context.databaseURL)
        XCTAssertEqual(Int64(serial), token.generation)
        await store.close()
    }

    func testMissingPathFastPathRejectsCommittedSubtreeOrActiveScan() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        let parent = root.appendingPathComponent("parent")
        let file = parent.appendingPathComponent("nested")
        let other = root.appendingPathComponent("vanished.tmp")
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([item(path: file.path, name: "nested", kind: .file)], in: token)
        try await store.commitRootGeneration(token)
        try await store.recordFileEvents([parent, file, other], cursor: 12)
        let event = try await store.dirtyRevision(for: parent.path)
        let cutoff = try XCTUnwrap(event)
        let subtree = try await store.acknowledgeMissingPath(parent.path, under: root.path, through: cutoff)
        XCTAssertFalse(subtree)
        let invalid = try await store.acknowledgeMissingPath(file.path, under: root.path, through: .max)
        XCTAssertFalse(invalid)
        let staging = try await store.beginComparison(rootURL: root)
        for target in [file, other] {
            let handled = try await store.acknowledgeMissingPath(target.path, under: root.path, through: cutoff)
            XCTAssertFalse(handled)
        }
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(Set(pending.map(\.path)), [parent.path, file.path, other.path])
        try await store.abortRootGeneration(staging)
        await store.close()
    }

    func testDirectDeletionHonorsNewerEventsAndDoesNotRemoveFolders() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        let folder = root.appendingPathComponent("dir")
        let file = root.appendingPathComponent("removed.txt")
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([item(path: folder.path, name: "dir", kind: .folder),
                                item(path: file.path, name: "removed.txt", kind: .file)], in: old)
        try await store.commitRootGeneration(old)
        try await store.recordFileEvents([file, folder], cursor: 3)
        let initial = try await store.dirtyRevision(for: file.path)
        let cutoff = try XCTUnwrap(initial)
        let rejected = try await store.acknowledgeMissingPath(folder.path, under: root.path, through: cutoff)
        XCTAssertFalse(rejected)
        try await store.recordFileEvents([file], cursor: 4)
        let stale = try await store.acknowledgeMissingPath(file.path, under: root.path, through: cutoff)
        XCTAssertTrue(stale)
        let unchanged = try await store.metadata()
        XCTAssertEqual(unchanged.statistics.indexedFiles, 1)
        let latest = try await store.dirtyRevision(for: file.path)
        XCTAssertGreaterThan(try XCTUnwrap(latest), cutoff)
        let removed = try await store.acknowledgeMissingPath(file.path, under: root.path, through: XCTUnwrap(latest))
        XCTAssertTrue(removed)
        let current = try await store.metadata()
        XCTAssertEqual(current.statistics.indexedFiles, 0)
        XCTAssertEqual(current.statistics.indexedFolders, 1)
        let result = try await store.query(.init(query: "removed"))
        XCTAssertTrue(result.results.isEmpty)
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(pending.map(\.path), [folder.path])
        await store.close()
    }

    func testNewRegularFileIsSearchableWithoutAStagingGeneration() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(token)
        let url = root.appendingPathComponent("directly-added.txt")
        try Data("new".utf8).write(to: url)
        try await store.markDirty(url)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), configuration: indexingTestConfiguration)
        let result = await indexer.run(mode: .incremental)
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 1))
        let serial = try indexScalar("SELECT int_value FROM index_state WHERE key = 'scan_serial'", at: context.databaseURL)
        XCTAssertEqual(Int64(serial), token.generation)
        let found = try await store.query(.init(query: "directly-added"))
        XCTAssertEqual(found.results.map(\.item.id), [url.path])
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 1)
        let pending = try await store.dirtyPaths()
        XCTAssertTrue(pending.isEmpty)
        await store.close()
    }

    func testDirectInsertGuardsCapacityGenerationAndEventCutoff() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        let parent = item(path: root.path + "/parent", name: "parent", kind: .file)
        let child = item(path: parent.id + "/child", name: "child", kind: .file)
        try await store.upsert([child], in: token)
        try await store.commitRootGeneration(token)
        let file = item(path: root.path + "/new", name: "new", kind: .file)
        let folder = item(path: root.path + "/folder", name: "folder", kind: .folder)
        try await store.recordFileEvents([parent.url, child.url, file.url, folder.url], cursor: 21)
        let observed = try await store.dirtyRevision(for: file.id)
        let cutoff = try XCTUnwrap(observed)
        for target in [parent, child, folder] {
            let accepted = try await store.insertNewFile(target, under: root.path, through: cutoff, maximumIndexedItems: 2)
            XCTAssertFalse(accepted)
        }
        let atCapacity = try await store.insertNewFile(file, under: root.path, through: cutoff, maximumIndexedItems: 1)
        XCTAssertFalse(atCapacity)
        let staging = try await store.beginComparison(rootURL: root)
        let busy = try await store.insertNewFile(file, under: root.path, through: cutoff, maximumIndexedItems: 2)
        XCTAssertFalse(busy)
        try await store.abortRootGeneration(staging)
        try await store.markDirty(file.url)
        let inserted = try await store.insertNewFile(file, under: root.path, through: cutoff, maximumIndexedItems: 2)
        XCTAssertTrue(inserted)
        let pending = try await store.dirtyRevision(for: file.id)
        XCTAssertGreaterThan(try XCTUnwrap(pending), cutoff)
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 2)
        await store.close()
    }

    func testSubtreeStatisticsAndPrefixBoundariesWithoutGenerationRecount() async throws {
        let context = makeContext()
        let path = context.directory.path + "/A_%"
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.upsert([
            item(path: path, name: "parent", kind: .folder),
            item(path: path + "/nested/file", name: "nested", kind: .file),
            item(path: path + ".swift", name: "neighbor", kind: .file),
            item(path: path + "-other", name: "neighbor2", kind: .folder)
        ], in: old)
        try await store.commitRootGeneration(old)
        let oldCount = try await store.committedItemCount(under: path, rootPath: old.rootPath)
        XCTAssertEqual(oldCount, 2)
        let replacement = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.upsert([item(path: path, name: "Example", kind: .application)], in: replacement)
        try await store.commitSubtreeGeneration(replacement, path: path)
        let counts = try await store.metadata().statistics
        XCTAssertEqual(counts.indexedApplications, 1)
        XCTAssertEqual(counts.indexedFolders, 1)
        XCTAssertEqual(counts.indexedFiles, 1)
        let neighbors = try await store.query(.init(query: "neighbor"))
        XCTAssertEqual(neighbors.results.count, 2)
        let deleted = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.commitSubtreeGeneration(deleted, path: path)
        let remaining = try await store.committedItemCount()
        XCTAssertEqual(remaining, 2)
        await store.close()
    }

    func testWalkerSkipsLinksAndNestedRootsAndRefreshesChangedFile() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Parent", isDirectory: true)
        let child = root.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)
        let leaf = root.appendingPathComponent("Version.txt")
        try Data("one".utf8).write(to: leaf)
        try Data().write(to: child.appendingPathComponent("separate.txt"))
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files), .init(url: child, scope: .files)])
        }, activityGate: .init())
        let initial = await indexer.run(mode: .full, resourceProfile: .fast)
        XCTAssertEqual(initial, .completed(mode: .full, roots: 2, items: 4))
        try Data("longer".utf8).write(to: leaf)
        try await store.markDirty(root)
        let refreshed = await indexer.run(mode: .incremental)
        XCTAssertEqual(refreshed, .completed(mode: .incremental, roots: 1, items: 2))
        let result = try await store.query(.init(query: "Version.txt"))
        XCTAssertEqual(result.results.first?.item.fileSize, 6)
        let stillSeparate = try await store.query(.init(query: "separate.txt"))
        XCTAssertEqual(stillSeparate.results.count, 1)
        await store.close()
    }

    func testDevelopmentCacheRuleIsOptInAndUsesComponentBoundaries() {
        let disabled = FileSearchExclusionPolicy(paths: [])
        let enabled = FileSearchExclusionPolicy(paths: ["/Users/demo/explicit"], excludeDevelopmentCaches: true)
        for pattern in FileSearchExclusionPolicy.cacheDirectories {
            let path = "/Users/demo" + pattern
            XCTAssertFalse(disabled.excludes(path: path))
            XCTAssertTrue(enabled.excludes(path: path))
            XCTAssertTrue(enabled.excludes(path: path + "/metadata/file"))
            XCTAssertFalse(enabled.excludes(path: path + "-source/file"))
        }
        XCTAssertFalse(enabled.excludes(path: "/Users/demo/.m2/settings.xml"))
        XCTAssertFalse(enabled.excludes(path: "/Users/demo/.docker/config.json"))
        XCTAssertTrue(enabled.excludes(path: "/Users/demo/explicit/a"))
        let root = URL(fileURLWithPath: "/Users/demo", isDirectory: true)
        let events = [FileSearchFileEvent(path: "/Users/demo/.m2/repository/a.jar",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated), id: 5)]
        let filtered = FileSearchEventStream.changedURLs(events, roots: [.init(url: root, scope: .files)], policy: enabled)
        XCTAssertTrue(filtered.isEmpty)
    }

    func testDefaultIndexCapacityIsOneMillionItems() {
        XCTAssertEqual(FileSearchBackgroundIndexerConfiguration().maximumIndexedItems, 1_000_000)
        XCTAssertEqual(FileSearchBackgroundIndexerConfiguration.standard.maximumIndexedItems, 1_000_000)
        XCTAssertEqual(FileSearchBackgroundIndexerConfiguration(maximumIndexedItems: 1_000).maximumIndexedItems, 1_000)
    }

    @MainActor
    func testCapacityStatusUsesCurrentConfiguredLimit() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.commitRootGeneration(token, reachedLimit: true)
        await FileSearchInitialIndexProgressTracker.shared.clear()
        let provider = FileSearchPanelProvider(service: FileSearchService(store: store))
        var message: String?
        for try await update in provider.search(query: "", category: .files, includeHidden: true) {
            message = update.statusMessage
            break
        }
        XCTAssertEqual(message, L10n.tr("索引已达到 %lld 项上限，结果可能不完整", Int64(1_000_000)))
        await store.close()
    }

    func testIncreasedCapacityRecoversLimitedIndexOnceIncludingLegacyInstalls() async throws {
        for keepsRecordedLimit in [true, false] {
            let context = makeContext()
            defer { try? FileManager.default.removeItem(at: context.directory) }
            let root = context.directory.appendingPathComponent("Files", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for index in 0..<1_001 {
                try Data().write(to: root.appendingPathComponent("file-\(index).txt"))
            }
            let suite = "PEEK-CapacityUpgrade-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let limitKey = FileSearchIndexCoordinatorConfiguration.standard.lastFullIndexDefaultsKey
                + ".maximumIndexedItems"
            let store = FileSearchIndexStore(databaseURL: context.databaseURL)
            let provider: FileSearchBackgroundRootProvider = { _ in
                FileSearchBackgroundRootLease(roots: [.init(url: root, scope: .files)])
            }
            let original = FileSearchIndexCoordinator(
                sink: store, rootProvider: provider,
                activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
                indexerConfiguration: indexingTestConfiguration,
                userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite))
            )
            let limited = await original.runNow()
            guard case .limited(mode: .full, roots: 1, items: 1_000) = limited else {
                await store.close()
                return XCTFail("Expected the original capacity to be reached: \(limited)")
            }
            XCTAssertEqual(defaults.double(forKey: limitKey), 1_000)
            let unchanged = await original.runNow()
            XCTAssertEqual(unchanged, .noChanges, "An unchanged capacity must not cause repeated full scans")

            if !keepsRecordedLimit { defaults.removeObject(forKey: limitKey) }
            let previousLimit = defaults.double(forKey: limitKey)
            let gate = FileSearchActivityGate(requiredIdleDuration: 0)
            let upgraded = FileSearchIndexCoordinator(
                sink: store, rootProvider: provider, activityGate: gate,
                indexerConfiguration: .init(initialMaximumEntriesPerSecond: 10_000, maximumActivityPause: 1),
                userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite))
            )
            await gate.setActivity(true, blocker: .capture)
            let deferred = await upgraded.runNow()
            XCTAssertEqual(deferred, .deferred)
            XCTAssertEqual(defaults.double(forKey: limitKey), previousLimit,
                "Deferring recovery must not consume the capacity-upgrade retry")
            let retainedCount = try await store.committedItemCount()
            XCTAssertEqual(retainedCount, 1_000, "The previous searchable index must remain available")
            await gate.setActivity(false, blocker: .capture)

            let recovered = await upgraded.runNow()
            XCTAssertEqual(recovered, .completed(mode: .full, roots: 1, items: 1_002))
            let metadata = try await store.metadata()
            XCTAssertEqual(metadata.phase, .ready)
            XCTAssertEqual(metadata.statistics.indexedItems, 1_002)
            XCTAssertEqual(defaults.double(forKey: limitKey), 1_000_000)

            let restarted = FileSearchIndexCoordinator(
                sink: store, rootProvider: provider,
                activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
                userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite))
            )
            let nextRun = await restarted.runNow()
            XCTAssertEqual(nextRun, .noChanges, "Restarting after recovery must return to incremental updates")
            await store.close()
        }
    }

    func testPriorityApplicationEventDoesNotWaitForDirtyPersonalRootRecovery() async throws {
        let context = makeContext()
        let apps = context.directory.appendingPathComponent("Applications")
        let home = context.directory.appendingPathComponent("UnavailablePersonalRoot")
        let application = apps.appendingPathComponent("New.app")
        try FileManager.default.createDirectory(at: application, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        for root in [apps, home] {
            let token = try await store.beginRootGeneration(rootURL: root)
            try await store.commitRootGeneration(token)
        }
        try await store.markDirty(home)
        try await store.markDirty(application)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: apps, scope: .applications), .init(url: home, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0))
        let result = await indexer.run(mode: .incremental, resourceProfile: .fast,
            requestedChangePaths: [application.path])
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 1))
        let matches = try await store.query(.init(query: "New"))
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(matches.results.first?.item.url.standardizedFileURL.path, application.standardizedFileURL.path)
        XCTAssertEqual(pending, [home])
        await store.close()
    }

    func testCapacityWarningRemainsVisibleDuringCountingAndPresentationChanges() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginCounting(rootCount: 1)
        let before = await tracker.snapshot()
        await tracker.setCapacityWarning(true)
        let after = await tracker.snapshot()
        XCTAssertTrue(after?.hasCapacityWarning == true)
        XCTAssertTrue(after?.localizedCompactTitle.contains("容量已满") == true)
        if let before, let after { XCTAssertFalse(before.hasSamePresentation(as: after)) }
    }

    func testParentCommitDoesNotAcknowledgeNestedRootEvents() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let parent = context.directory
        let child = parent.appendingPathComponent("Documents")
        let childGeneration = try await store.beginRootGeneration(rootURL: child)
        try await store.commitRootGeneration(childGeneration)
        let changed = child.appendingPathComponent("new.txt")
        try await store.markDirty(changed)
        let parentGeneration = try await store.beginRootGeneration(rootURL: parent)
        try await store.commitRootGeneration(parentGeneration)
        let dirty = try await store.dirtyPaths()
        XCTAssertEqual(dirty, [changed])
        await store.close()
    }

    func testOwnIndexEventsNeverCreateAFilesystemFeedbackLoopEvenIfExplicitlyAuthorized() {
        let root = FileSearchIndexStore.defaultDatabaseURL.deletingLastPathComponent()
        let events: [FileSearchFileEvent] = [.init(path: FileSearchIndexStore.defaultDatabaseURL.path + "-wal",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile), id: 1)]
        let urls = FileSearchEventStream.changedURLs(events, roots: [.init(url: root, scope: .files)], policy: .init(paths: []))
        XCTAssertTrue(urls.isEmpty)
    }

    func testFullIndexAtCapacityKeepsBothApplicationsAndReportsLimited() async throws {
        let context = makeContext()
        let apps = context.directory.appendingPathComponent("Applications")
        let docs = context.directory.appendingPathComponent("Documents")
        for root in [apps, docs] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let appURLs = ["Existing.app", "New.app"].map { apps.appendingPathComponent($0) }
        for app in appURLs { try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        defer { Task { await store.close() } }
        let appToken = try await store.beginRootGeneration(rootURL: apps)
        try await store.upsert([item(path: appURLs[0].path, name: "Existing", kind: .application)], in: appToken)
        try await store.commitRootGeneration(appToken)
        var files = [item(path: docs.path, name: "Documents", kind: .folder)]
        for index in 0..<998 {
            let file = docs.appendingPathComponent("file-\(index).txt")
            try Data().write(to: file)
            files.append(item(path: file.path, name: file.lastPathComponent, kind: .file))
        }
        let token = try await store.beginRootGeneration(rootURL: docs)
        try await store.upsert(files, in: token)
        try await store.commitRootGeneration(token)
        let tracker = FileSearchInitialIndexProgressTracker()
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: apps, scope: .applications), .init(url: docs, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0),
            configuration: .init(maximumIndexedItems: 1_000, initialMaximumEntriesPerSecond: 10_000),
            initialIndexProgress: tracker)
        for _ in 0..<2 {
            let result = await indexer.run(mode: .full, resourceProfile: .fast)
            guard case .limited = result else { return XCTFail("Expected explicit capacity result: \(result)") }
            let metadata = try await store.metadata()
            let progress = await tracker.snapshot()
            XCTAssertEqual(metadata.statistics.indexedApplications, 2)
            XCTAssertEqual(metadata.statistics.indexedItems, 1_000)
            XCTAssertEqual(progress?.phase, .limited)
        }
        await store.close()
    }

    func testIncrementalUpdatesOnlyChangedFileAndHandlesRenameAndDelete() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let changed = root.appendingPathComponent("changed.txt")
        let untouched = root.appendingPathComponent("untouched.txt")
        try Data("first".utf8).write(to: changed)
        try Data("keep".utf8).write(to: untouched)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0))
        _ = await indexer.run(mode: .full, resourceProfile: .fast)
        // Removing an unrelated file without an event proves a single-file
        // delta doesn't secretly re-enumerate or replace the complete root.
        try FileManager.default.removeItem(at: untouched)
        try Data("new content".utf8).write(to: changed)
        try await store.markDirty(changed)
        let updated = await indexer.run(mode: .incremental, resourceProfile: .fast)
        XCTAssertEqual(updated, .completed(mode: .incremental, roots: 1, items: 1))
        let unchangedResult = try await store.query(.init(query: "untouched"))
        XCTAssertEqual(unchangedResult.results.count, 1)
        let renamed = root.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: changed, to: renamed)
        try await store.markDirty(changed)
        try await store.markDirty(renamed)
        _ = await indexer.run(mode: .incremental, resourceProfile: .fast)
        let old = try await store.query(.init(query: "changed"))
        let new = try await store.query(.init(query: "renamed"))
        XCTAssertTrue(old.results.isEmpty)
        XCTAssertEqual(new.results.count, 1)
        try FileManager.default.removeItem(at: renamed)
        try await store.markDirty(renamed)
        _ = await indexer.run(mode: .incremental, resourceProfile: .fast)
        let removed = try await store.query(.init(query: "renamed"))
        XCTAssertTrue(removed.results.isEmpty)
        let idle = await indexer.run(mode: .incremental)
        XCTAssertEqual(idle, .noChanges)
        await store.close()
    }

    func testSubtreeCommitPreservesLaterEventsAndUnrelatedItems() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let path = context.directory.appendingPathComponent("changed")
        let other = context.directory.appendingPathComponent("other")
        let old = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.upsert([item(path: path.path, name: "old", kind: .file),
                               item(path: other.path, name: "other", kind: .file)], in: old)
        try await store.commitRootGeneration(old)
        try await store.recordFileEvents([path], cursor: 10)
        let delta = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.upsert([item(path: path.path, name: "updated", kind: .file)], in: delta)
        try await store.recordFileEvents([path], cursor: 11)
        try await store.commitSubtreeGeneration(delta, path: path.path)
        let dirty = try await store.dirtyPaths()
        let cursor = try await store.fileEventCursor()
        let count = try await store.committedItemCount()
        XCTAssertEqual(dirty.map(\.path), [path.path])
        XCTAssertEqual(cursor, 11)
        XCTAssertEqual(count, 2)
        await store.close()
    }

    func testLargeEventBatchCoalescesByOwnerAndKeepsApplicationPriority() {
        let root = URL(fileURLWithPath: "/Users/Example", isDirectory: true)
        let nested = root.appendingPathComponent("Projects", isDirectory: true)
        let roots: [FileSearchBackgroundRoot] = [
            .init(url: root, scope: .files, priority: 30),
            .init(url: nested, scope: .files, priority: 1)
        ]
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        var events: [FileSearchFileEvent] = []
        for i in 0..<512 {
            let path = nested.appendingPathComponent("A/file-\(i).swift").path
            events.append(.init(path: path, flags: flags, id: UInt64(i)))
            events.append(.init(path: path, flags: flags, id: UInt64(i + 512)))
        }
        for path in ["Packages/New.APP/Contents/Resources/Info", "Packages", "Packages/Sub",
                     "Packages-other/Keep", "Projects/A", "Projects/A-Other/Keep", "Projects/A/File.txt"] {
            events.append(.init(path: root.path + "/" + path, flags: flags, id: UInt64(events.count)))
        }
        let result = FileSearchEventStream.changedURLs(events, roots: roots, policy: .init(paths: []))
        XCTAssertEqual(result.map(\.path), ["Packages", "Projects/A", "Projects/A-Other/Keep", "Packages-other/Keep"]
            .map { root.path + "/" + $0 })
        let wide = FileSearchEventStream.changedURLs(Array(events.prefix(1024)), roots: roots, policy: .init(paths: []))
        XCTAssertEqual(wide.count, 512)
        XCTAssertEqual(Set(wide.map(\.path)), Set(events.prefix(1024).map(\.path)))
    }

    func testEventFilteringDoesNotLoseStructuralUpdatesOrExplicitNestedGrants() {
        let root = URL(fileURLWithPath: "/Users/Fixture", isDirectory: true)
        let nested = root.appendingPathComponent("Library/Containers/com.example", isDirectory: true)
        let roots: [FileSearchBackgroundRoot] = [
            .init(url: root, scope: .files), .init(url: nested, scope: .files)
        ]
        let changed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        let forced = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        let events: [FileSearchFileEvent] = [
            .init(path: root.path, flags: changed, id: 1),
            .init(path: root.path, flags: forced, id: 2),
            .init(path: nested.path + "/keep.swift", flags: changed, id: 3),
            .init(path: nested.path + "/.git/lfs/objects/3", flags: changed, id: 4),
            .init(path: nested.path + "/Library/Group Containers/private", flags: changed, id: 5),
            .init(path: nested.path + "/.build/temporary", flags: changed, id: 6),
            .init(path: nested.path + "/.git/objects-extra/file", flags: changed, id: 7),
            .init(path: nested.path + "/source.appx/Info", flags: changed, id: 8)
        ]
        let paths = FileSearchEventStream.changedURLs(events, roots: roots, policy: .init(paths: []))
        XCTAssertEqual(Set(paths.map(\.path)), [root.path, events[2].path, events[6].path, events[7].path])
    }

    func testFullComparisonKeepsEscapedAndHiddenPathsDistinct() async throws {
        let context = makeContext()
        let root = context.directory
        let nested = root.appendingPathComponent(".隐私 #? 100%", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let files = ["file%2Fname.txt", "file#name.txt", "file?name.txt", "file-é-🧩.txt"].map {
            nested.appendingPathComponent($0)
        }
        for file in files { try Data("old".utf8).write(to: file) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0), configuration: indexingTestConfiguration)
        for _ in 0..<2 {
            let pass = await indexer.run(mode: .full)
            XCTAssertEqual(pass, .completed(mode: .full, roots: 1, items: 6))
            let result = try await store.query(.init(query: "file", includeHidden: true))
            let entries = result.results.map(\.item).filter { $0.kind == .file }
            XCTAssertEqual(Set(entries.map(\.id)), Set(files.map { $0.standardizedFileURL.path }))
            XCTAssertTrue(entries.allSatisfy { $0.isHidden && $0.id == $0.url.standardizedFileURL.path })
        }
        try Data("changed".utf8).write(to: files[0])
        try FileManager.default.removeItem(at: files[1])
        let pass = await indexer.run(mode: .full)
        XCTAssertEqual(pass, .completed(mode: .full, roots: 1, items: 5))
        let result = try await store.query(.init(query: "file", includeHidden: true))
        let entries = result.results.map(\.item)
        XCTAssertEqual(entries.first { $0.id == files[0].path }?.fileSize, 7)
        XCTAssertNil(entries.first { $0.id == files[1].path })
        await store.close()
    }

    func testComparisonRebindsNullableMetadataAndKeepsLatestRow() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        func document(_ name: String, size: Int64?, hidden: Bool = false) -> FileSearchItem {
            .init(url: root.appendingPathComponent(name), displayName: name, kind: .file,
                typeDescription: "Text", isHidden: hidden, fileSize: size,
                createdAt: size == nil ? nil : stamp, modifiedAt: stamp, lastOpenedAt: hidden ? stamp : nil)
        }
        let a = document("unit-a", size: 2)
        let b = document("unit-b", size: nil)
        let c = document("unit-c", size: 0)
        let first = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([a,b,c], in: first)
        try await store.commitRootGeneration(first)
        let labels = try await store.cachedLabels(for: [a.id,b.id,c.id], root: root.path)
        XCTAssertEqual(labels.count, 3)
        XCTAssertEqual(labels[0]?.created, stamp.timeIntervalSince1970)
        XCTAssertNil(labels[1])
        XCTAssertEqual(labels[2]?.size, 0)
        let delta = try await store.beginComparison(rootURL: root)
        try await store.upsert([a, b, c, document("unit-a", size: nil, hidden: true),
                                document("unit-b", size: 10), c], in: delta)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_retained", at: context.databaseURL), 1)
        try await store.commitRootGeneration(delta)
        let result = try await store.query(.init(query: "unit", includeHidden: true))
        let items = Dictionary(uniqueKeysWithValues: result.results.map { ($0.item.id, $0.item) })
        XCTAssertEqual(items.count, 3)
        XCTAssertNil(items[a.id]?.fileSize)
        XCTAssertEqual(items[a.id]?.lastOpenedAt, stamp)
        XCTAssertEqual(items[b.id]?.fileSize, 10)
        XCTAssertEqual(items[c.id]?.fileSize, 0)
        await store.close()
    }

    func testEventCoalescingKeepsNestedRootsAndCollapsesAppInternals() {
        let root = URL(fileURLWithPath: "/Users/test")
        let docs = root.appendingPathComponent("Documents")
        let roots: [FileSearchBackgroundRoot] = [.init(url: root, scope: .files), .init(url: docs, scope: .files)]
        let urls = [root, docs.appendingPathComponent("note.txt"), root.appendingPathComponent("Demo.app/Contents/Info.plist")]
        let paths = FileSearchBackgroundIndexer<FileSearchIndexStore>.coalescedChangePaths(urls, roots: roots)
        XCTAssertEqual(Set(paths.map(\.path)), [root.path, docs.appendingPathComponent("note.txt").path])
        let appPaths = FileSearchBackgroundIndexer<FileSearchIndexStore>.coalescedChangePaths([urls[2]], roots: roots)
        XCTAssertEqual(appPaths.first?.lastPathComponent, "Demo.app")
    }

    func testRecoveryQueuePrioritizesNewAppsBeforeBroadPersonalRoot() {
        let home = URL(fileURLWithPath: "/Users/test")
        let downloads = home.appendingPathComponent("Downloads")
        let apps = URL(fileURLWithPath: "/Applications")
        let roots: [FileSearchBackgroundRoot] = [
            .init(url: home, scope: .files, priority: 1_000),
            .init(url: downloads, scope: .files, priority: 2),
            .init(url: apps, scope: .applications)
        ]
        let paths = FileSearchBackgroundIndexer<FileSearchIndexStore>.coalescedChangePaths(
            [home, downloads, apps, downloads.appendingPathComponent("New.app/Contents/Info.plist")], roots: roots)
        XCTAssertEqual(paths, [downloads, apps, home])
        let ordinary = FileSearchBackgroundIndexer<FileSearchIndexStore>.coalescedChangePaths(
            [home, downloads, apps], roots: roots)
        XCTAssertEqual(ordinary, [apps, downloads, home])
    }

    func testFileEventsIgnoreGeneratedTreesAndHandleDroppedEvents() {
        let root = URL(fileURLWithPath: "/Users/test")
        let roots: [FileSearchBackgroundRoot] = [.init(url: root, scope: .files)]
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
        let paths = FileSearchEventStream.changedURLs([
            .init(path: root.appendingPathComponent("node_modules/a.js").path, flags: flags, id: 1),
            .init(path: root.appendingPathComponent("Library/Containers/com.shawnshoper.peek/a.db").path, flags: flags, id: 2),
            .init(path: root.appendingPathComponent("note.txt").path, flags: flags, id: 3)
        ], roots: roots, policy: .init(paths: []))
        XCTAssertEqual(paths.map(\.lastPathComponent), ["note.txt"])
        let dropped = FileSearchEventStream.changedURLs([
            .init(path: root.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped), id: 4)
        ], roots: roots, policy: .init(paths: []))
        XCTAssertEqual(dropped, [root])
    }

    func testNativeFileEventStreamObservesNewFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PEEK-EventTest-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let found = expectation(description: "file event")
        found.assertForOverFulfill = false
        let stream = FileSearchEventStream(roots: [root], since: FSEventsGetCurrentEventId()) { events in
            if events.contains(where: { $0.path.hasSuffix("/created.txt") }) { found.fulfill() }
        }
        XCTAssertTrue(stream.start())
        defer { stream.stop() }
        try Data("fixture".utf8).write(to: root.appendingPathComponent("created.txt"))
        await fulfillment(of: [found], timeout: 8)
    }

    func testRootRefreshRetryPolicyUsesBoundedExponentialBackoff() {
        let policy = FileSearchRootRefreshRetryPolicy(
            maximumWait: 10,
            initialDelay: 0.25,
            maximumDelay: 1
        )

        XCTAssertEqual(policy.delay(afterDeferredAttempt: 0), 0.25)
        XCTAssertEqual(policy.delay(afterDeferredAttempt: 1), 0.5)
        XCTAssertEqual(policy.delay(afterDeferredAttempt: 2), 1)
        XCTAssertEqual(policy.delay(afterDeferredAttempt: 12), 1)
        XCTAssertTrue(policy.shouldRetry(elapsed: 9.99))
        XCTAssertFalse(policy.shouldRetry(elapsed: 10))
    }

    func testRootRefreshRetryPolicyRejectsNonFiniteAndExtremeInputs() {
        let policy = FileSearchRootRefreshRetryPolicy(
            maximumWait: .infinity,
            initialDelay: .nan,
            maximumDelay: .infinity
        )

        XCTAssertEqual(policy.maximumWait, 5 * 60)
        XCTAssertEqual(policy.initialDelay, 0.35)
        XCTAssertEqual(policy.maximumDelay, 2)
        XCTAssertTrue(policy.delay(afterDeferredAttempt: 1_000).isFinite)
        XCTAssertLessThanOrEqual(policy.delay(afterDeferredAttempt: 1_000), 10)
    }

    @MainActor
    func testBuiltInCommandsMatchChinesePinyinAndEnglishQueries() throws {
        let cases: [(query: String, behavior: SearchPanelLaunchBehavior)] = [
            ("剪贴板", .peekClipboardHistory),
            ("jiantieban", .peekClipboardHistory),
            ("scrolling screenshot", .peekScrollingCapture),
            ("ocr", .peekOCRCapture),
            ("kuaijiejian", .peekSettings(.shortcuts)),
            ("appearance", .peekSettings(.appearance)),
            ("用量", .peekSettings(.usage)),
            ("medals", .peekSettings(.usage))
        ]

        for testCase in cases {
            let items = PEEKBuiltInSearchRegistration.items(
                matching: testCase.query,
                category: .all
            )
            XCTAssertTrue(
                items.contains { $0.launchBehavior == testCase.behavior },
                "query=\(testCase.query)"
            )
        }
        XCTAssertTrue(
            PEEKBuiltInSearchRegistration.items(matching: "", category: .all).isEmpty
        )
        XCTAssertTrue(
            PEEKBuiltInSearchRegistration.items(matching: "OCR", category: .files).isEmpty
        )
    }

    func testHealthDiagnosticsReportContainsOnlyRedactedRuntimeFacts() {
        let snapshot = PEEKDiagnosticsSnapshot(
            generatedAt: Date(timeIntervalSince1970: 0),
            version: "0.3.0 (3)",
            bundleIdentifier: "com.shawnshoper.peek",
            systemVersion: "macOS Test",
            architecture: "arm64",
            displayDescriptions: ["display-1:1512x982@2.0x"],
            screenRecordingGranted: true,
            accessibilityGranted: false,
            hotKeyStatuses: ["search": "registered"],
            hotKeyFailureCount: 0,
            indexPhase: FileSearchIndexPhase.ready.rawValue,
            indexedItemCount: 42,
            committedRootCount: 2,
            indexingRootCount: 0,
            inaccessibleLocationCount: 0,
            authorizedDocumentRootCount: 3,
            configuredDocumentRootCount: 4,
            clipboardHistoryEnabled: true,
            clipboardItemCount: 7,
            clipboardByteCount: 512
        )

        let checks = PEEKHealthDiagnostics.checks(for: snapshot)
        XCTAssertEqual(checks.first { $0.id == "capture" }?.severity, .healthy)
        XCTAssertEqual(checks.first { $0.id == "scrolling" }?.severity, .warning)
        XCTAssertEqual(checks.first { $0.id == "directories" }?.severity, .warning)

        let report = PEEKHealthDiagnostics.report(for: snapshot)
        XCTAssertTrue(report.contains("Index items: 42"))
        XCTAssertTrue(report.contains("Clipboard records: 7"))
        XCTAssertFalse(report.contains("/Users/"))
        XCTAssertFalse(report.localizedCaseInsensitiveContains("api key"))
    }

    @MainActor
    func testTranslationSubAppMatchesChinesePinyinAndEnglishQueries() {
        for query in ["翻译", "fanyi", "fy", "translate", "PEEK Translate"] {
            let item = PEEKTranslateSearchRegistration.item(
                matching: query,
                category: .all
            )
            XCTAssertEqual(item?.id, PEEKTranslateSearchRegistration.itemIdentifier)
            XCTAssertEqual(item?.launchBehavior, .peekTranslation)
            XCTAssertEqual(item?.category, .applications)
        }
        XCTAssertNil(
            PEEKTranslateSearchRegistration.item(
                matching: "",
                category: .all
            )
        )
        XCTAssertNil(
            PEEKTranslateSearchRegistration.item(
                matching: "翻译",
                category: .files
            )
        )
    }

    @MainActor
    func testTranslationSubAppOnlyEnablesOpenAction() async throws {
        let item = try XCTUnwrap(
            PEEKTranslateSearchRegistration.item(
                matching: "翻译",
                category: .applications
            )
        )
        let capabilities = await DefaultSearchPanelActionHandler()
            .capabilities(for: item)
        XCTAssertEqual(capabilities[.open], .enabled)
        for action in SearchPanelFileAction.allCases where action != .open {
            XCTAssertEqual(capabilities[action]?.isEnabled, false)
        }
    }

    func testPinyinFullAndInitialQueriesMatchChineseApplication() {
        let notes = prepared(name: "备忘录", kind: .application)

        let full = FileSearchMatcher.rank(
            [notes],
            request: FileSearchRequest(query: "bei wang lu")
        )
        let initials = FileSearchMatcher.rank(
            [notes],
            request: FileSearchRequest(query: "bwl")
        )

        XCTAssertEqual(full.map(\.item.displayName), ["备忘录"])
        XCTAssertEqual(initials.map(\.item.displayName), ["备忘录"])
    }

    func testLocalizedApplicationAliasesMatchChinesePinyinInitialsAndPackageName() {
        let calculator = FileSearchPreparedItem(item: FileSearchItem(
            url: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
            displayName: "计算器",
            kind: .application,
            typeDescription: "应用程序",
            isHidden: false,
            searchAliases: ["Calculator", "計算機"]
        ))

        for query in ["计算器", "jisuanqi", "jsq", "calc"] {
            let results = FileSearchMatcher.rank(
                [calculator],
                request: FileSearchRequest(query: query)
            )
            XCTAssertEqual(
                results.first?.item.displayName,
                "计算器",
                "query=\(query)"
            )
        }
    }

    func testApplicationNameResolverReadsLocalizedInfoPlistTable() throws {
        let appURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "Calculator-\(UUID().uuidString).app",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: appURL) }
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(
            at: resourcesURL,
            withIntermediateDirectories: true
        )
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.calculator",
            "CFBundleName": "Calculator",
            "CFBundleDisplayName": "Calculator",
            "CFBundlePackageType": "APPL"
        ]
        let table: [String: Any] = [
            "en": ["CFBundleDisplayName": "Calculator"],
            "zh_CN": ["CFBundleDisplayName": "计算器"],
            "zh_TW": ["CFBundleDisplayName": "計算機"]
        ]
        try PropertyListSerialization.data(
            fromPropertyList: info,
            format: .xml,
            options: 0
        ).write(to: contentsURL.appendingPathComponent("Info.plist"))
        try PropertyListSerialization.data(
            fromPropertyList: table,
            format: .binary,
            options: 0
        ).write(to: resourcesURL.appendingPathComponent("InfoPlist.loctable"))

        let names = FileSearchApplicationNameResolver.resolve(
            url: appURL,
            preferredLanguages: ["zh-Hans-CN", "en"]
        )

        XCTAssertEqual(names.displayName, "计算器")
        XCTAssertTrue(names.aliases.contains("Calculator"))
        XCTAssertTrue(names.aliases.contains("計算機"))
    }

    func testApplicationNameResolverReadsLocalizedInfoPlistStringsForAnyApp() throws {
        let appURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LinguaDesk-\(UUID().uuidString).app",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: appURL) }
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(
            at: resourcesURL,
            withIntermediateDirectories: true
        )
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.linguadesk",
            "CFBundleName": "LinguaDesk",
            "CFBundleDisplayName": "LinguaDesk",
            "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(
            fromPropertyList: info,
            format: .xml,
            options: 0
        ).write(to: contentsURL.appendingPathComponent("Info.plist"))

        for (localization, displayName) in [
            "en": "LinguaDesk",
            "zh-Hans": "双语助手",
            "zh-Hant": "雙語助手"
        ] {
            let localizationURL = resourcesURL.appendingPathComponent(
                "\(localization).lproj",
                isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: localizationURL,
                withIntermediateDirectories: true
            )
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleDisplayName": displayName],
                format: .binary,
                options: 0
            ).write(to: localizationURL.appendingPathComponent("InfoPlist.strings"))
        }

        let names = FileSearchApplicationNameResolver.resolve(
            url: appURL,
            preferredLanguages: ["zh-Hans-CN", "en"]
        )
        let prepared = FileSearchPreparedItem(item: FileSearchItem(
            url: appURL,
            displayName: names.displayName,
            kind: .application,
            typeDescription: "应用程序",
            isHidden: false,
            searchAliases: names.aliases
        ))

        XCTAssertEqual(names.displayName, "双语助手")
        XCTAssertTrue(names.aliases.contains("LinguaDesk"))
        XCTAssertTrue(names.aliases.contains("雙語助手"))
        for query in ["双语助手", "shuangyuzhushou", "syzs", "lingua"] {
            XCTAssertEqual(
                FileSearchMatcher.rank(
                    [prepared],
                    request: FileSearchRequest(query: query)
                ).first?.item.displayName,
                "双语助手",
                "query=\(query)"
            )
        }
    }

    func testGenericLocalizedAliasesSupportMultipleChineseAndBilingualApps() {
        let applications = [
            FileSearchPreparedItem(item: FileSearchItem(
                url: URL(fileURLWithPath: "/Applications/TextLab.app"),
                displayName: "文字工作台",
                kind: .application,
                typeDescription: "应用程序",
                isHidden: false,
                searchAliases: ["TextLab", "文字工作臺"]
            )),
            FileSearchPreparedItem(item: FileSearchItem(
                url: URL(fileURLWithPath: "/Applications/Voice Notes.app"),
                displayName: "语音便签 Voice Notes",
                kind: .application,
                typeDescription: "应用程序",
                isHidden: false,
                searchAliases: ["Voice Notes", "語音便籤"]
            ))
        ]

        let expectations: [(String, String)] = [
            ("文字工作台", "文字工作台"),
            ("wenzigongzuotai", "文字工作台"),
            ("wzgzt", "文字工作台"),
            ("textl", "文字工作台"),
            ("语音便签", "语音便签 Voice Notes"),
            ("yuyinbianqian", "语音便签 Voice Notes"),
            ("yybq", "语音便签 Voice Notes"),
            ("voice", "语音便签 Voice Notes")
        ]
        for (query, expectedName) in expectations {
            XCTAssertEqual(
                FileSearchMatcher.rank(
                    applications,
                    request: FileSearchRequest(query: query)
                ).first?.item.displayName,
                expectedName,
                "query=\(query)"
            )
        }
    }

    func testSystemCalculatorResolvesChineseDisplayNameAndEnglishAlias() throws {
        let calculatorURL = URL(
            fileURLWithPath: "/System/Applications/Calculator.app",
            isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: calculatorURL.path) else {
            throw XCTSkip("当前 macOS 不包含系统计算器")
        }

        let names = FileSearchApplicationNameResolver.resolve(
            url: calculatorURL,
            preferredLanguages: ["zh-Hans-CN", "en"]
        )

        XCTAssertEqual(names.displayName, "计算器")
        XCTAssertTrue(names.aliases.contains("Calculator"))
    }

    func testOptimizedIndexKeysMatchOriginalNormalizationAndWordBoundaries() {
        let ascii = String(decoding: Array(UInt8(0)...UInt8(127)), as: UTF8.self)
        let ordinaryASCII = ascii.replacingOccurrences(of: "I", with: "")
        for name in [ascii, ordinaryASCII, "NOTES_42/SQL-code-v2.txt", "HTTPServerV2URL.txt", "HelloWorld.app", "I-İ.ı", "Ｗｉｄｔｈ１２", " A../Résumé  ",
                     "\t", "A.0_T-1X", "Zebra 42.txt", "目录/文 件", "notes-\(ascii).txt"] {
            let expected = name
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                .lowercased()
                .replacingOccurrences(of: "[^\\p{L}\\p{N}._-]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(FileSearchMatcher.normalize(name), expected)
            let result = FileSearchPreparedItem(item: item(path: "/tmp/item", name: name, kind: .file))
            XCTAssertEqual(result.wordInitials, FileSearchMatcher.wordInitials(name))
        }
    }

    func testEnglishFuzzyQueryMatchesWordInitials() {
        let code = prepared(name: "Visual Studio Code", kind: .application)

        let results = FileSearchMatcher.rank(
            [code],
            request: FileSearchRequest(query: "vsc")
        )

        XCTAssertEqual(results.first?.item.displayName, "Visual Studio Code")
    }

    func testSearchPanelLocalizesEveryResultKindInsteadOfShowingStoredRawType() {
        XCTAssertEqual(
            FileSearchPanelProvider.localizedKindDescription(.application),
            L10n.tr("应用程序")
        )
        XCTAssertEqual(
            FileSearchPanelProvider.localizedKindDescription(.file),
            L10n.tr("文件")
        )
        XCTAssertEqual(
            FileSearchPanelProvider.localizedKindDescription(.folder),
            L10n.tr("文件夹")
        )
    }

    func testAllResultsPlaceApplicationsBeforeDocumentsAndKeepDocumentRelevance() {
        let application = prepared(name: "Network Notes", kind: .application)
        let file = prepared(name: "note", kind: .file)
        let folder = prepared(name: "note", kind: .folder)

        let results = FileSearchMatcher.rank(
            [folder, file, application],
            request: FileSearchRequest(query: "note")
        )

        XCTAssertEqual(results.map(\.item.kind), [.application, .file, .folder])
    }

    func testApplicationWinsOnlyWhenNormalizedDisplayNamesAreEqual() {
        let items = [
            prepared(name: "Note", kind: .folder),
            prepared(name: "note", kind: .file),
            prepared(name: "NOTE", kind: .application)
        ]

        let results = FileSearchMatcher.rank(
            items,
            request: FileSearchRequest(query: "note")
        )

        XCTAssertEqual(results.map(\.item.kind), [.application, .file, .folder])
    }

    func testCategoryFilteringAndLimitAreDeterministic() {
        let items = [
            prepared(name: "Zulu", kind: .folder),
            prepared(name: "Alpha", kind: .folder),
            prepared(name: "Notes", kind: .application)
        ]

        let results = FileSearchMatcher.rank(
            items,
            request: FileSearchRequest(query: "", category: .folders, limit: 1)
        )

        XCTAssertEqual(results.map(\.item.displayName), ["Alpha"])
    }

    func testHiddenItemsAreOptIn() {
        let visible = prepared(name: "notes", kind: .file)
        let hidden = prepared(name: ".notes-private", kind: .file)

        let defaultResults = FileSearchMatcher.rank(
            [hidden, visible],
            request: FileSearchRequest(query: "notes")
        )
        let includingHidden = FileSearchMatcher.rank(
            [hidden, visible],
            request: FileSearchRequest(query: "notes", includeHidden: true)
        )

        XCTAssertEqual(defaultResults.map(\.item.displayName), ["notes"])
        XCTAssertEqual(
            Set(includingHidden.map(\.item.displayName)),
            ["notes", ".notes-private"]
        )
    }

    func testSearchDefaultIsControlSpaceAndLegacyConfigurationMigratesIt() throws {
        let defaultShortcut = ScreenshotGlobalHotKeyAction.search.defaultShortcut
        XCTAssertEqual(defaultShortcut.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(defaultShortcut.modifiers, UInt32(controlKey))
        XCTAssertEqual(defaultShortcut.displayString, "⌃空格")

        let region = ScreenshotGlobalHotKeyAction.region.defaultShortcut
        let scrolling = ScreenshotGlobalHotKeyAction.scrolling.defaultShortcut
        let ocr = ScreenshotGlobalHotKeyAction.ocr.defaultShortcut
        let legacy = """
        {
          "region": {"keyCode": \(region.keyCode), "modifiers": \(region.modifiers)},
          "scrolling": {"keyCode": \(scrolling.keyCode), "modifiers": \(scrolling.modifiers)},
          "ocr": {"keyCode": \(ocr.keyCode), "modifiers": \(ocr.modifiers)}
        }
        """
        let decoded = try JSONDecoder().decode(
            ScreenshotHotKeyConfiguration.self,
            from: Data(legacy.utf8)
        )
        XCTAssertEqual(decoded.search, defaultShortcut)
        XCTAssertEqual(
            decoded.translation,
            ScreenshotGlobalHotKeyAction.translation.defaultShortcut
        )
        XCTAssertEqual(
            decoded.clipboardHistory,
            ScreenshotGlobalHotKeyAction.clipboardHistory.defaultShortcut
        )
    }

    func testInitialApplicationIndexProgressProvidesReadableETAAndFraction() {
        let scheduled = FileSearchInitialIndexProgressSnapshot(
            phase: .scheduled,
            completedRoots: 0,
            totalRoots: 4,
            indexedApplications: 0,
            estimatedRemaining: 12
        )
        XCTAssertEqual(scheduled.fractionCompleted, 0)
        XCTAssertEqual(scheduled.progressBarValue, 0)
        XCTAssertEqual(scheduled.localizedCompactTitle, "准备索引")
        XCTAssertEqual(scheduled.localizedCompactDetail, "预计 12 秒")
        XCTAssertEqual(scheduled.localizedStatusMessage, "首次索引预计约 12 秒")

        let counting = FileSearchInitialIndexProgressSnapshot(
            phase: .counting,
            completedRoots: 1,
            totalRoots: 4,
            indexedApplications: 0,
            estimatedRemaining: nil,
            discoveredItems: 150,
            currentRootName: "/System/Applications"
        )
        XCTAssertNil(counting.fractionCompleted)
        XCTAssertEqual(counting.progressBarValue, 0)
        XCTAssertEqual(counting.localizedCompactTitle, "统计总量：系统应用")
        XCTAssertEqual(counting.localizedCompactDetail, "已发现 150 项")
        XCTAssertEqual(
            counting.localizedStatusMessage,
            "正在统计文件 · /System/Applications，已发现 150 项，正在统计目录 2/4"
        )

        let indexing = FileSearchInitialIndexProgressSnapshot(
            phase: .indexingApplications,
            completedRoots: 2,
            totalRoots: 4,
            indexedApplications: 120,
            estimatedRemaining: 65,
            discoveredItems: 150,
            indexedItems: 120,
            currentRootName: "/Applications"
        )
        XCTAssertEqual(indexing.fractionCompleted, 0.8)
        XCTAssertEqual(indexing.progressBarValue, 0.8)
        XCTAssertEqual(indexing.localizedCompactTitle, "索引：应用程序")
        XCTAssertEqual(
            indexing.localizedCompactDetail,
            "120 / 150 项 · 80% · 目录 3/4"
        )
        XCTAssertEqual(
            indexing.localizedStatusMessage,
            "应用索引中 · /Applications，已处理 120 / 150 项，正在处理目录 3/4，预计剩余 2 分钟"
        )

        let documents = FileSearchInitialIndexProgressSnapshot(
            phase: .counting,
            completedRoots: 1,
            totalRoots: 7,
            indexedApplications: 0,
            estimatedRemaining: nil,
            discoveredItems: 10_849,
            currentRootName: "/Users/test/Documents"
        )
        XCTAssertEqual(documents.localizedCompactTitle, "统计总量：文稿")
        XCTAssertEqual(documents.localizedCompactDetail, "已发现 10849 项")
    }

    func testUnfinishedIndexPhasesKeepAnEmptyTrackWithoutInventingPercentages() {
        for phase: FileSearchInitialIndexProgressPhase in [
            .scheduled, .counting, .waitingToRetry, .failed
        ] {
            let progress = FileSearchInitialIndexProgressSnapshot(
                phase: phase, completedRoots: 1, totalRoots: 7,
                indexedApplications: 0, estimatedRemaining: nil,
                discoveredItems: 10_849, indexedItems: 5_000,
                currentRootName: "/Users/test/Documents",
                failureMessage: "Permission denied"
            )
            XCTAssertEqual(progress.progressBarValue, 0, "\(phase)")
            XCTAssertFalse(progress.localizedCompactDetail.contains("%"), "\(phase)")
            XCTAssertFalse(progress.localizedStatusMessage.isEmpty)
        }
    }

    @MainActor
    func testIndexProgressRowRendersTrackForEveryUnfinishedPhaseInBothAppearances() throws {
        let phases: [FileSearchInitialIndexProgressPhase] = [
            .scheduled, .counting, .waitingToRetry, .failed,
            .indexingApplications, .indexingFiles
        ]
        for scheme in [ColorScheme.light, .dark] {
            for phase in phases {
                let progress = FileSearchInitialIndexProgressSnapshot(
                    phase: phase, completedRoots: 0, totalRoots: 2,
                    indexedApplications: 0, estimatedRemaining: nil,
                    discoveredItems: 100, indexedItems: 60,
                    currentRootName: "/Users/test/Documents",
                    failureMessage: "Permission denied"
                )
                let renderer = ImageRenderer(content:
                    SearchPanelIndexProgressRow(progress: progress)
                        .frame(width: SearchPanelLayout.minimumWidth)
                        .environment(\.colorScheme, scheme)
                        .background(scheme == .light ? Color.white : Color.black)
                )
                renderer.scale = 1
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(bitmap.pixelsHigh, Int(SearchPanelLayout.indexProgressHeight))
                let rightX = bitmap.pixelsWide - 30
                // The right side is unfilled at 60%. Locate the fixed track
                // below the text without depending on font rasterization.
                let trackY = try XCTUnwrap((bitmap.pixelsHigh / 2 ..< bitmap.pixelsHigh).first { y in
                    guard let color = bitmap.colorAt(x: rightX, y: y)?.usingColorSpace(.deviceRGB) else {
                        return false
                    }
                    return color.redComponent > 0.05 && color.redComponent < 0.95
                        && abs(color.redComponent - color.blueComponent) < 0.02
                }, "Missing track: \(phase), \(scheme)")
                let left = try XCTUnwrap(bitmap.colorAt(x: 30, y: trackY)?.usingColorSpace(.deviceRGB))
                let right = try XCTUnwrap(bitmap.colorAt(x: rightX, y: trackY)?.usingColorSpace(.deviceRGB))
                let middle = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: trackY)?.usingColorSpace(.deviceRGB))
                if progress.progressBarValue == 0 {
                    XCTAssertEqual(left.redComponent, right.redComponent, accuracy: 0.02)
                    XCTAssertEqual(middle.redComponent, right.redComponent, accuracy: 0.02)
                    XCTAssertEqual(left.blueComponent, right.blueComponent, accuracy: 0.02)
                } else {
                    XCTAssertGreaterThan(left.blueComponent - left.redComponent, 0.2)
                    XCTAssertGreaterThan(middle.blueComponent - middle.redComponent, 0.2)
                    let unfilled = try XCTUnwrap(bitmap.colorAt(
                        x: Int(Double(bitmap.pixelsWide) * 0.8), y: trackY
                    )?.usingColorSpace(.deviceRGB))
                    XCTAssertEqual(unfilled.redComponent, right.redComponent, accuracy: 0.02)
                }
            }
        }
    }

    func testSearchWithNoCommittedIndexReturnsImmediatelyWithoutScanning() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        try FileManager.default.createDirectory(
            at: context.directory,
            withIntermediateDirectories: true
        )
        let unindexedFile = context.directory.appendingPathComponent("not-indexed.txt")
        try Data("exists".utf8).write(to: unindexedFile)

        let snapshots = await context.service.search(FileSearchRequest(query: "not-indexed"))
        var received: [FileSearchSnapshot] = []
        for await snapshot in snapshots { received.append(snapshot) }

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.phase, .idle)
        XCTAssertEqual(received.first?.results, [])
        XCTAssertEqual(received.first?.statistics.indexedItems, 0)
        let metadata = try await context.service.indexMetadata()
        XCTAssertEqual(metadata.committedRootCount, 0)
        XCTAssertEqual(metadata.indexingRootCount, 0)
        XCTAssertEqual(metadata.dirtyPathCount, 0)
    }

    func testSQLiteStoreConstructionIsLazyUntilFirstActorAccess() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }

        XCTAssertFalse(FileManager.default.fileExists(atPath: context.databaseURL.path))

        _ = try await context.service.indexMetadata()

        XCTAssertTrue(FileManager.default.fileExists(atPath: context.databaseURL.path))
    }

    func testSingleCharacterQueryUsesBoundedIndexedPrefixPolicy() {
        XCTAssertTrue(FileSearchIndexStore.shouldUseBoundedPrefixQuery(
            compactQuery: "j"
        ))
        XCTAssertTrue(FileSearchIndexStore.shouldUseBoundedPrefixQuery(
            compactQuery: "计"
        ))
        XCTAssertFalse(FileSearchIndexStore.shouldUseBoundedPrefixQuery(
            compactQuery: ""
        ))
        XCTAssertFalse(FileSearchIndexStore.shouldUseBoundedPrefixQuery(
            compactQuery: "js"
        ))
    }

    func testSQLiteStartupFailureIsRetryableOnTheSameStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-RetryableIndexStartup-\(UUID().uuidString)",
            isDirectory: true
        )
        let databaseURL = directory.appendingPathComponent("SearchIndex.sqlite3")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: databaseURL,
            withIntermediateDirectories: true
        )
        let store = FileSearchIndexStore(databaseURL: databaseURL)

        do {
            _ = try await store.metadata()
            XCTFail("a directory at the database path must fail")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }

        try FileManager.default.removeItem(at: databaseURL)
        let recovered = try await store.metadata()
        XCTAssertEqual(recovered.committedRootCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.path))
    }

    func testOneCharacterPrefixStillMatchesChineseNameAndPinyin() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(
            items: [item(
                path: "/Applications/Calculator.app",
                name: "计算器",
                kind: .application,
                searchAliases: ["Calculator"]
            )],
            generation: generation
        )
        try await context.service.commitRootGeneration(generation)

        for query in ["计", "j", "c", "a"] {
            let snapshot = await context.service.currentSnapshot(
                for: FileSearchRequest(query: query)
            )
            XCTAssertEqual(snapshot.results.first?.item.displayName, "计算器")
        }
    }

    func testSQLiteProgressHandlerInterruptsAnActiveFuzzyQuery() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        _ = try await context.service.indexMetadata()
        try seedLargeCommittedIndex(at: context.databaseURL, itemCount: 120_000)
        let store = FileSearchIndexStore(
            databaseURL: context.databaseURL,
            queryTimeLimit: 1
        )
        let startedAt = ProcessInfo.processInfo.systemUptime
        let task = Task {
            try await store.query(FileSearchRequest(
                query: "zz-not-present",
                category: .files,
                limit: 80
            ))
        }
        try await Task<Never, Never>.sleep(nanoseconds: 10_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("the active SQLite query should be interrupted")
        } catch is CancellationError {
            // Expected: cancellation crosses sqlite3_step through the progress handler.
        }
        XCTAssertLessThan(
            ProcessInfo.processInfo.systemUptime - startedAt,
            1,
            "cancelled fuzzy scans must not keep the search actor occupied"
        )
    }

    func testLargeUncancelledFuzzyQueryHonorsWallClockBudget() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        _ = try await context.service.indexMetadata()
        try seedLargeCommittedIndex(at: context.databaseURL, itemCount: 40_000)
        let store = FileSearchIndexStore(
            databaseURL: context.databaseURL,
            queryTimeLimit: 0.03
        )
        let startedAt = ProcessInfo.processInfo.systemUptime

        let result = try await store.query(FileSearchRequest(
            query: "zz-not-present",
            category: .files,
            limit: 80
        ))

        XCTAssertTrue(result.results.isEmpty)
        XCTAssertEqual(result.metadata.statistics.indexedFiles, 40_000)
        XCTAssertLessThan(
            ProcessInfo.processInfo.systemUptime - startedAt,
            0.5,
            "a no-hit fuzzy scan must yield before it can stall the search UI"
        )
    }

    func testLiteralAndEmptyPagesSurviveTightQueryBudget() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        _ = try await context.service.indexMetadata()
        try seedLargeCommittedIndex(at: context.databaseURL, itemCount: 40_000)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL, queryTimeLimit: 0.02)
        let middle = try await store.query(FileSearchRequest(query: "039997", category: .files))
        XCTAssertEqual(middle.results.map(\.item.displayName), ["document-039997.txt"])
        let initial = try await store.query(FileSearchRequest(query: "", category: .files, limit: 20))
        XCTAssertEqual(initial.results.count, 20)
        XCTAssertFalse(initial.isQueryPartial)
        await store.close()
        await context.service.shutdown()
    }

    func testIndexedCandidatesRespectVisibilityGenerationAndLiteralUnderscores() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let service = context.service
        let generation = try await service.beginRootGeneration(rootURL: root)
        try await service.upsert(items: [
            item(path: "/authorized/.hidden", name: ".a_x", kind: .file),
            item(path: "/authorized/visible", name: "file-a_x", kind: .file),
            item(path: "/authorized/other", name: "file-abx", kind: .file),
            item(path: "/authorized/translated", name: "Alpha", kind: .application, searchAliases: ["中文"])
        ], generation: generation)
        try await service.commitRootGeneration(generation)
        let next = try await service.beginRootGeneration(rootURL: root)
        try await service.upsert(items: [
            item(path: "/authorized/staged", name: "draft-a_x", kind: .file)
        ], generation: next)

        let middle = await service.currentSnapshot(for: FileSearchRequest(query: "a_x"))
        XCTAssertEqual(middle.results.map(\.item.displayName), ["file-a_x"])
        let hidden = await service.currentSnapshot(for: FileSearchRequest(query: "a_x", includeHidden: true))
        XCTAssertEqual(Set(hidden.results.map(\.item.displayName)), [".a_x", "file-a_x"])
        let page = await service.currentSnapshot(for: FileSearchRequest(query: "", category: .files))
        XCTAssertEqual(Set(page.results.map(\.item.displayName)), ["file-a_x", "file-abx"])
        let alias = await service.currentSnapshot(for: FileSearchRequest(query: "中"))
        XCTAssertEqual(alias.results.map(\.item.displayName), ["Alpha"])
        await service.shutdown()
    }

    func testLargeIndexKeepsNameMatchesWhenFuzzyScanTimesOut() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        _ = try await context.service.indexMetadata()
        try seedLargeCommittedIndex(at: context.databaseURL, itemCount: 40_000)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL, queryTimeLimit: 0.02)

        for category in [FileSearchCategory.files, .all] {
            let exact = try await store.query(FileSearchRequest(
                query: "DOCUMENT-040000.TXT", category: category
            ))
            XCTAssertEqual(exact.results.map(\.item.displayName), ["document-040000.txt"])
        }

        let prefix = try await store.query(FileSearchRequest(query: "document-03999", category: .files))
        let expected = (39_990...39_999).map { String(format: "document-%06d.txt", $0) }
        XCTAssertTrue(Set(expected).isSubset(of: prefix.results.map(\.item.displayName)))
        XCTAssertEqual(Set(prefix.results.map(\.id)).count, prefix.results.count)
        await store.close()
    }

    @MainActor
    func testPartialSearchRetriesOnceAndPreservesIncompleteStateWhenBothReadsTimeOut() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        _ = try await context.service.indexMetadata()
        // The indexed name pass and reduced fuzzy predicates can complete
        // 40k rows inside the 20 ms deadline. Keep the timeout path exercised.
        try seedLargeCommittedIndex(at: context.databaseURL, itemCount: 150_000)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL, queryTimeLimit: 0.02)
        let service = FileSearchService(store: store)
        let provider = FileSearchPanelProvider(service: service)
        var middle: [SearchPanelSearchUpdate] = []
        for try await frame in provider.search(query: "039997", category: .files, includeHidden: false) {
            middle.append(frame)
        }
        XCTAssertEqual(middle.map(\.isQueryPartial), [true, false])
        XCTAssertEqual(middle.last?.items.map(\.displayName), ["document-039997.txt"])
        await service.shutdown()

        let cappedService = FileSearchService(store: store, extendedQueryTimeLimit: 0.02)
        let cappedProvider = FileSearchPanelProvider(service: cappedService)
        for name in ["missing-search-term", "document-040000.txt"] {
            var frames: [SearchPanelSearchUpdate] = []
            for try await frame in cappedProvider.search(query: name, category: .files, includeHidden: false) {
                frames.append(frame)
            }
            XCTAssertEqual(frames.map(\.isQueryPartial), [true, true])
            XCTAssertEqual(frames.last?.items.map(\.displayName), name == "missing-search-term" ? [] : [name])
        }
        await cappedService.shutdown()
    }

    func testSQLiteQueryFailureIsExplicitInsteadOfLookingLikeEmptyIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-BrokenIndex-\(UUID().uuidString)",
            isDirectory: true
        )
        let databaseURL = directory.appendingPathComponent(
            "SearchIndex.sqlite3",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: databaseURL,
            withIntermediateDirectories: true
        )
        let service = FileSearchService(
            store: FileSearchIndexStore(databaseURL: databaseURL)
        )

        let snapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "anything")
        )
        XCTAssertNotNil(snapshot.failure)
        XCTAssertTrue(snapshot.results.isEmpty)

        let stream = await service.search(FileSearchRequest(query: "anything"))
        var streamedFailure: FileSearchFailure?
        for await update in stream {
            streamedFailure = update.failure
        }
        XCTAssertNotNil(streamedFailure)
    }

    func testCommittedApplicationIsQueryableWhileFileRootIsStillIndexing() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let applicationRoot = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let fileRoot = URL(fileURLWithPath: "/authorized", isDirectory: true)

        let applicationGeneration = try await context.service.beginRootGeneration(
            rootURL: applicationRoot
        )
        try await context.service.upsert(
            items: [item(
                path: "/Applications/Notes.app",
                name: "备忘录",
                kind: .application
            )],
            generation: applicationGeneration
        )
        try await context.service.commitRootGeneration(
            applicationGeneration,
            statistics: .init(indexedApplications: 1)
        )

        let fileGeneration = try await context.service.beginRootGeneration(rootURL: fileRoot)
        try await context.service.upsert(
            items: [item(
                path: "/authorized/draft.txt",
                name: "draft.txt",
                kind: .file
            )],
            generation: fileGeneration
        )

        let available = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "bei wang")
        )
        let stagedFile = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "draft")
        )
        let metadata = try await context.service.indexMetadata()

        XCTAssertEqual(available.results.map(\.item.kind), [.application])
        XCTAssertTrue(stagedFile.results.isEmpty)
        XCTAssertEqual(metadata.committedRootCount, 1)
        XCTAssertEqual(metadata.indexingRootCount, 1)
    }

    func testInitialApplicationIndexShowsDynamicETAAndHidesAfterCommit() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.schedule(applicationRootCount: 3, delay: 5)
        let scheduled = await tracker.snapshot()
        XCTAssertEqual(scheduled?.phase, .scheduled)
        XCTAssertNotNil(scheduled?.estimatedRemaining)
        XCTAssertTrue(scheduled?.localizedStatusMessage.contains("预计") == true)

        await tracker.beginCounting(rootCount: 3)
        await tracker.beginRoot(named: "/Applications")
        await tracker.recordDiscovered(40)
        await tracker.completeRoot()
        let counted = await tracker.snapshot()
        XCTAssertEqual(counted?.phase, .counting)
        XCTAssertEqual(counted?.completedRoots, 1)
        XCTAssertEqual(counted?.discoveredItems, 40)
        XCTAssertNil(counted?.fractionCompleted)

        await tracker.beginIndexing(rootCount: 3, totalItemCount: 40)
        await tracker.beginRoot(named: "/Applications")
        await tracker.recordEncountered(40)
        await tracker.recordIndexed(24)
        await tracker.completeRoot()
        let indexing = await tracker.snapshot()
        XCTAssertEqual(indexing?.phase, .indexingApplications)
        XCTAssertEqual(indexing?.completedRoots, 1)
        XCTAssertEqual(indexing?.indexedApplications, 24)
        XCTAssertEqual(indexing?.discoveredItems, 40)
        XCTAssertEqual(indexing?.indexedItems, 24)
        XCTAssertEqual(indexing?.fractionCompleted, 0.6)
        XCTAssertNotNil(indexing?.estimatedRemaining)

        await tracker.completeRoot()
        await tracker.completeRoot()
        await tracker.finish()
        let completed = await tracker.snapshot()
        XCTAssertNil(completed)
    }

    func testLiveIndexProgressAllowsDiscoveredTotalToGrowDuringScan() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginIndexing(
            rootCount: 2,
            totalItemCount: 20,
            phase: .indexingFiles
        )
        await tracker.beginRoot(named: "/Users/test/Desktop", phase: .indexingFiles)
        await tracker.recordEncountered(20)
        await tracker.recordIndexed(16)
        let first = await tracker.snapshot()

        await tracker.recordEncountered(15, newlyDiscovered: 15)
        await tracker.recordIndexed(8)
        let second = await tracker.snapshot()

        XCTAssertEqual(first?.discoveredItems, 20)
        XCTAssertEqual(first?.indexedItems, 16)
        XCTAssertEqual(second?.discoveredItems, 35)
        XCTAssertEqual(second?.indexedItems, 24)
        XCTAssertTrue(
            second?.localizedStatusMessage.contains(
                "已处理 24 / 35 项"
            ) == true
        )
    }

    func testIndexProgressNeverReportsCompleteWhileLaterRootsRemain() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginIndexing(rootCount: 7, totalItemCount: 35)
        await tracker.completeRoot()
        await tracker.beginRoot(named: "/System/Applications")
        await tracker.recordEncountered(35)
        await tracker.recordIndexed(35)

        let caughtUp = await tracker.snapshot()
        XCTAssertEqual(caughtUp?.completedRoots, 1)
        XCTAssertEqual(caughtUp?.fractionCompleted, 0.995)
        XCTAssertTrue(
            caughtUp?.localizedStatusMessage.contains("正在处理目录 2/7") == true
        )

        await tracker.recordEncountered(30, newlyDiscovered: 30)
        let grown = await tracker.snapshot()
        XCTAssertEqual(grown?.discoveredItems, 65)
        XCTAssertEqual(grown?.indexedItems, 35)
        XCTAssertEqual(grown?.fractionCompleted, 35.0 / 65.0)
    }

    func testNewItemsGrowTotalBeforeEarlierRootExceedsGlobalCount() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginIndexing(rootCount: 2, totalItemCount: 100)
        await tracker.beginRoot(named: "/A", countedItemCount: 10)
        await tracker.recordEncountered(50, newlyDiscovered: 40)
        await tracker.recordIndexed(50)
        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot?.discoveredItems, 140)
        XCTAssertEqual(snapshot?.fractionCompleted, 50.0 / 140.0)
        XCTAssertTrue(snapshot?.localizedCompactDetail.contains("35%") == true)
    }

    func testCompletedRootRemovesDisappearedItemsFromTotal() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginIndexing(rootCount: 2, totalItemCount: 100)
        await tracker.beginRoot(named: "/A", countedItemCount: 10)
        await tracker.recordEncountered(6)
        await tracker.recordIndexed(6)
        await tracker.completeRoot(unencounteredItems: 4)
        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot?.discoveredItems, 96)
        XCTAssertEqual(snapshot?.indexedItems, 6)
        XCTAssertEqual(snapshot?.completedRoots, 1)
    }

    func testAbortedRootRemovesItsStagingProgressButRetainsEarlierWork() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginIndexing(rootCount: 3, totalItemCount: 100)
        await tracker.beginRoot(named: "/A", countedItemCount: 10)
        await tracker.recordEncountered(10)
        await tracker.recordIndexed(10)
        await tracker.completeRoot()
        await tracker.beginRoot(named: "/B", countedItemCount: 20)
        await tracker.recordEncountered(15, newlyDiscovered: 5)
        await tracker.recordIndexed(15)
        await tracker.completeRoot(failed: true)
        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot?.discoveredItems, 80)
        XCTAssertEqual(snapshot?.indexedItems, 10)
        XCTAssertEqual(snapshot?.completedRoots, 2)
    }

    func testIndexPercentageUsesExactOverflowSafeIntegerArithmetic() {
        let cases: [(processed: Int, total: Int, expected: Int)] = [
            (57, 100, 57), (29, 100, 29), (0, 100, 0),
            (100, 100, 99), (Int.max - 1, Int.max, 99), (1, 3, 33)
        ]
        for entry in cases {
            let snapshot = FileSearchInitialIndexProgressSnapshot(
                phase: .indexingFiles,
                completedRoots: 0,
                totalRoots: 1,
                indexedApplications: 0,
                estimatedRemaining: nil,
                discoveredItems: entry.total,
                indexedItems: entry.processed
            )
            XCTAssertTrue(
                snapshot.localizedCompactDetail.contains("· \(entry.expected)% ·"),
                snapshot.localizedCompactDetail
            )
        }
    }

    func testIndexFailureShowsActualCauseInsteadOfWaitingForIdle() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginCounting(rootCount: 2)
        await tracker.fail("/Documents: permission denied")
        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot?.phase, .failed)
        XCTAssertEqual(snapshot?.localizedCompactTitle, "索引未完成")
        XCTAssertEqual(snapshot?.localizedStatusMessage, "/Documents: permission denied")
        XCTAssertEqual(snapshot?.progressBarValue, 0)
        await tracker.beginCounting(rootCount: 2)
        let retry = await tracker.snapshot()
        XCTAssertEqual(retry?.phase, .counting)
        XCTAssertNil(retry?.failureMessage)
    }

    func testLiveIndexProgressKeepsRecentPathsForSettingsLog() async {
        let tracker = FileSearchInitialIndexProgressTracker()
        await tracker.beginIndexing(
            rootCount: 1,
            totalItemCount: 1,
            phase: .indexingFiles
        )
        await tracker.beginRoot(named: "/Documents", phase: .indexingFiles)
        await tracker.recordPaths((0 ..< 16).map { "/Documents/item-\($0).txt" })

        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot?.currentRootName, "/Documents")
        XCTAssertEqual(snapshot?.recentPaths.count, 12)
        XCTAssertEqual(snapshot?.recentPaths.first, "/Documents/item-4.txt")
        XCTAssertEqual(snapshot?.recentPaths.last, "/Documents/item-15.txt")
    }

    func testCommittedSQLiteIndexUsesApplicationGroupPriorityAndDocumentRelevance() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(items: [
            item(path: "/authorized/备忘录.app", name: "备忘录", kind: .application),
            item(path: "/authorized/bwl.txt", name: "bwl", kind: .file),
            item(path: "/authorized/bwl", name: "bwl", kind: .folder)
        ], generation: generation)
        try await context.service.commitRootGeneration(generation)

        let snapshot = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "bwl")
        )

        XCTAssertEqual(snapshot.phase, .ready)
        XCTAssertEqual(
            snapshot.results.map(\.item.kind),
            [.application, .file, .folder]
        )
        XCTAssertEqual(snapshot.results.first?.item.displayName, "备忘录")

        let sameNameGeneration = try await context.service.beginRootGeneration(
            rootURL: URL(fileURLWithPath: "/same-name")
        )
        try await context.service.upsert(items: [
            item(path: "/same-name/note.app", name: "note", kind: .application),
            item(path: "/same-name/note.txt", name: "note", kind: .file),
            item(path: "/same-name/note", name: "note", kind: .folder)
        ], generation: sameNameGeneration)
        try await context.service.commitRootGeneration(sameNameGeneration)
        let sameNameSnapshot = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "note")
        )
        XCTAssertEqual(
            sameNameSnapshot.results.map(\.item.kind),
            [.application, .file, .folder]
        )
    }

    func testCommittedSQLiteApplicationAliasesSupportLocalizedAndEnglishQueries() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/System/Applications", isDirectory: true)
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(items: [
            item(
                path: "/System/Applications/Calculator.app",
                name: "计算器",
                kind: .application,
                searchAliases: ["Calculator", "計算機"]
            )
        ], generation: generation)
        try await context.service.commitRootGeneration(
            generation,
            statistics: .init(indexedApplications: 1)
        )

        for query in ["计算器", "jisuanqi", "jsq", "calc"] {
            let snapshot = await context.service.currentSnapshot(
                for: FileSearchRequest(query: query)
            )
            XCTAssertEqual(
                snapshot.results.first?.item.displayName,
                "计算器",
                "query=\(query)"
            )
        }
    }

    func testStagedGenerationIsInvisibleAndAbortPreservesPreviousGeneration() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let first = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(
            items: [item(path: "/authorized/old.txt", name: "old", kind: .file)],
            generation: first
        )
        try await context.service.commitRootGeneration(first)

        let staging = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(
            items: [item(path: "/authorized/new.txt", name: "new", kind: .file)],
            generation: staging
        )
        let beforeAbort = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "")
        )
        XCTAssertEqual(beforeAbort.results.map(\.item.displayName), ["old"])

        try await context.service.abortRootGeneration(staging)
        let afterAbort = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "")
        )
        XCTAssertEqual(afterAbort.results.map(\.item.displayName), ["old"])
    }

    func testCommitAtomicallyReplacesOnlyTheTargetRootGeneration() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let firstRoot = URL(fileURLWithPath: "/first")
        let secondRoot = URL(fileURLWithPath: "/second")
        let first = try await context.service.beginRootGeneration(rootURL: firstRoot)
        try await context.service.upsert(
            items: [item(path: "/first/old.txt", name: "old", kind: .file)],
            generation: first
        )
        try await context.service.commitRootGeneration(first)
        let second = try await context.service.beginRootGeneration(rootURL: secondRoot)
        try await context.service.upsert(
            items: [item(path: "/second/stable.txt", name: "stable", kind: .file)],
            generation: second
        )
        try await context.service.commitRootGeneration(second)

        let replacement = try await context.service.beginRootGeneration(rootURL: firstRoot)
        try await context.service.upsert(
            items: [item(path: "/first/new.txt", name: "new", kind: .file)],
            generation: replacement
        )
        try await context.service.commitRootGeneration(replacement)

        let snapshot = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "")
        )
        XCTAssertEqual(Set(snapshot.results.map(\.item.displayName)), ["new", "stable"])
        XCTAssertFalse(snapshot.results.contains { $0.item.displayName == "old" })
    }

    func testSupersededStagingTokenCannotWriteOrReplaceCommittedIndex() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let committed = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(
            items: [item(path: "/authorized/stable", name: "stable", kind: .folder)],
            generation: committed
        )
        try await context.service.commitRootGeneration(committed)

        let stale = try await context.service.beginRootGeneration(rootURL: root)
        let current = try await context.service.beginRootGeneration(rootURL: root)
        do {
            try await context.service.upsert(
                items: [item(path: "/authorized/stale", name: "stale", kind: .folder)],
                generation: stale
            )
            XCTFail("stale generation must fail")
        } catch FileSearchIndexStoreError.staleGeneration {
            // Expected.
        }
        try await context.service.abortRootGeneration(current)

        let snapshot = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "")
        )
        XCTAssertEqual(snapshot.results.map(\.item.displayName), ["stable"])
    }

    func testMoveAndDeleteMutateCommittedRowsWithoutFilesystemScan() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let source = URL(fileURLWithPath: "/authorized/Source", isDirectory: true)
        let destination = URL(
            fileURLWithPath: "/authorized/Destination/Source",
            isDirectory: true
        )
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(items: [
            item(path: source.path, name: "Source", kind: .folder),
            item(
                path: source.appendingPathComponent("child.txt").path,
                name: "child",
                kind: .file
            )
        ], generation: generation)
        try await context.service.commitRootGeneration(generation)

        try await context.service.replaceMovedItem(from: source, to: destination)
        let moved = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "child")
        )
        XCTAssertEqual(
            moved.results.map(\.item.url.path),
            [destination.appendingPathComponent("child.txt").path]
        )

        try await context.service.removeItem(at: destination)
        let deleted = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "child")
        )
        XCTAssertEqual(deleted.results, [])
    }

    func testCopyOnlyMarksDirtyAndRemainsInvisibleUntilBackgroundCommit() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(
            items: [item(path: "/authorized/source.txt", name: "source", kind: .file)],
            generation: generation
        )
        try await context.service.commitRootGeneration(generation)
        let copied = URL(fileURLWithPath: "/authorized/copied.txt")

        try await context.service.indexItemTree(at: copied)

        let query = await context.service.currentSnapshot(
            for: FileSearchRequest(query: "copied")
        )
        XCTAssertEqual(query.results, [])
        let dirtyPaths = try await context.service.dirtyPaths()
        XCTAssertEqual(dirtyPaths, [copied])
    }

    func testIndexPersistsAcrossStoreInstancesAndUsesWAL() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(
            items: [item(path: "/authorized/persistent.txt", name: "persistent", kind: .file)],
            generation: generation
        )
        try await context.service.commitRootGeneration(generation)

        let reopened = FileSearchService(store: FileSearchIndexStore(
            databaseURL: context.databaseURL
        ))
        let snapshot = await reopened.currentSnapshot(
            for: FileSearchRequest(query: "persistent")
        )
        XCTAssertEqual(snapshot.results.first?.item.displayName, "persistent")
        XCTAssertEqual(try journalMode(at: context.databaseURL), "wal")
    }

    func testSQLiteWriterUsesFileTempStorageAndBoundedCache() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let configuration = try await store.writerStorageConfiguration()
        XCTAssertEqual(configuration.tempStore, 1, "SQLITE_TEMP_STORE_FILE")
        XCTAssertEqual(configuration.cacheSize, -16_384, "negative cache_size is KiB")
    }

    func testWriterSpillsDirtyPagesWithinCacheBudgetOnCreationAndReopen() async throws {
        let context = makeContext()
        for _ in 0..<2 {
            let store = FileSearchIndexStore(databaseURL: context.databaseURL)
            let settings = try await store.writerStorageConfiguration()
            XCTAssertGreaterThan(settings.pageSize, 0)
            XCTAssertGreaterThan(settings.spillPages, 0, "Dirty page spilling must remain enabled")
            XCTAssertLessThanOrEqual(
                settings.spillPages * settings.pageSize, -settings.cacheSize * 1024,
                "The effective spill threshold must follow the writer's KiB budget"
            )
            await store.close()
        }
    }

    func testMetadataReflectsCommittedStatisticsNotStagingRows() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = URL(fileURLWithPath: "/authorized")
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await context.service.upsert(items: [
            item(path: "/authorized/App.app", name: "App", kind: .application),
            item(path: "/authorized/file", name: "file", kind: .file),
            item(path: "/authorized/folder", name: "folder", kind: .folder)
        ], generation: generation)
        try await context.service.commitRootGeneration(
            generation,
            statistics: FileSearchRootCommitStatistics(
                skippedGeneratedDirectories: 7,
                inaccessibleLocations: 3
            ),
            reachedLimit: true
        )

        let metadata = try await context.service.indexMetadata()
        XCTAssertEqual(metadata.phase, .limited)
        XCTAssertEqual(metadata.committedRootCount, 1)
        XCTAssertEqual(metadata.statistics.indexedApplications, 1)
        XCTAssertEqual(metadata.statistics.indexedFiles, 1)
        XCTAssertEqual(metadata.statistics.indexedFolders, 1)
        XCTAssertEqual(metadata.statistics.skippedGeneratedDirectories, 7)
        XCTAssertEqual(metadata.statistics.inaccessibleLocations, 3)
        XCTAssertNotNil(metadata.lastSuccessfulIndexAt)
    }

    func testActivityGateTracksEveryInteractiveIndexerBlocker() async {
        let gate = FileSearchActivityGate(requiredIdleDuration: 0)
        let blockers: [FileSearchActivityBlocker] = [
            .searchPanel, .capture, .ocr, .fileOperation
        ]

        for blocker in blockers {
            await gate.setActivity(true, blocker: blocker)
            let active = await gate.snapshot()
            XCTAssertTrue(active.blockers.contains(blocker))
            await gate.setActivity(false, blocker: blocker)
            let inactive = await gate.snapshot()
            XCTAssertFalse(inactive.blockers.contains(blocker))
        }
    }

    func testIndexerChecksInteractiveActivityEverySixteenVisits() {
        let policy = FileSearchActivityCheckpointPolicy.standard

        XCTAssertEqual(policy.entryInterval, 16)
        XCTAssertFalse(policy.shouldCheck(afterVisitedEntries: 1))
        XCTAssertFalse(policy.shouldCheck(afterVisitedEntries: 15))
        XCTAssertTrue(policy.shouldCheck(afterVisitedEntries: 16))
        XCTAssertFalse(policy.shouldCheck(afterVisitedEntries: 17))
        XCTAssertTrue(policy.shouldCheck(afterVisitedEntries: 32))

        let clamped = FileSearchActivityCheckpointPolicy(entryInterval: 1_000)
        XCTAssertEqual(clamped.entryInterval, 64)
    }

    func testSearchPanelMayBeIgnoredWithoutIgnoringCaptureOrSystemPressure() async {
        let gate = FileSearchActivityGate(requiredIdleDuration: 0)
        await gate.setActivity(true, blocker: .searchPanel)

        let normal = await gate.snapshot()
        let fast = await gate.snapshot(ignoring: [.userActive, .searchPanel])

        XCTAssertFalse(normal.canIndex)
        XCTAssertTrue(fast.canIndex)

        for blocker: FileSearchActivityBlocker in [
            .capture, .ocr, .fileOperation, .lowPower, .thermalPressure, .systemDeferral
        ] {
            await gate.setActivity(true, blocker: blocker)
            let protected = await gate.snapshot(ignoring: [.userActive, .searchPanel])
            XCTAssertFalse(protected.canIndex)
            XCTAssertTrue(protected.blockers.contains(blocker))
            await gate.setActivity(false, blocker: blocker)
        }
    }

    func testBackgroundFullRunCommitsWithSearchPanelOpenAndReleasesLease() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent("Authorized", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        try Data("indexed".utf8).write(
            to: root.appendingPathComponent("periodic-index.txt")
        )

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let releaseRecorder = FileSearchLeaseReleaseRecorder()
        let gate = FileSearchActivityGate(requiredIdleDuration: 0)
        await gate.setActivity(true, blocker: .searchPanel)
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(
                    roots: [FileSearchBackgroundRoot(url: root, scope: .files)],
                    release: { await releaseRecorder.recordRelease() }
                )
            },
            activityGate: gate,
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            )
        )

        let result = await indexer.run(mode: .full)
        guard case let .completed(mode, roots, items) = result else {
            return XCTFail("expected completed full run, got \(result)")
        }
        XCTAssertEqual(mode, .full)
        XCTAssertEqual(roots, 1)
        XCTAssertGreaterThanOrEqual(items, 2)
        let releaseCount = await releaseRecorder.releaseCount()
        XCTAssertEqual(releaseCount, 1)

        let service = FileSearchService(store: store)
        let snapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "periodic-index")
        )
        XCTAssertEqual(snapshot.results.first?.item.displayName, "periodic-index.txt")
        let metadata = try await service.indexMetadata()
        XCTAssertEqual(metadata.indexingRootCount, 0)
    }

    func testApplicationRootIndexesOnlyApplicationsAndSkipsOtherSystemFiles() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent("Applications", isDirectory: true)
        let app = root.appendingPathComponent("Demo.app", isDirectory: true)
        let utilityFolder = root.appendingPathComponent("Utilities", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: utilityFolder,
            withIntermediateDirectories: true
        )
        try Data("system-file".utf8).write(
            to: root.appendingPathComponent("README.txt")
        )
        try Data("nested".utf8).write(
            to: utilityFolder.appendingPathComponent("helper.conf")
        )

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(roots: [
                    FileSearchBackgroundRoot(url: root, scope: .applications)
                ])
            },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                initialUserIdleDuration: 0,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            )
        )

        let result = await indexer.run(mode: .full)
        guard case let .completed(_, roots, items) = result else {
            return XCTFail("expected completed application pass, got \(result)")
        }
        XCTAssertEqual(roots, 1)
        XCTAssertEqual(items, 1)

        let service = FileSearchService(store: store)
        let all = await service.currentSnapshot(for: FileSearchRequest(query: ""))
        XCTAssertEqual(all.results.map(\.item.kind), [.application])
        XCTAssertEqual(all.results.map(\.item.url.path), [app.path])
        let systemFile = await service.currentSnapshot(
            for: FileSearchRequest(query: "README")
        )
        XCTAssertTrue(systemFile.results.isEmpty)
    }

    func testInitialIndexConfigurationStartsQuicklyAndPeriodicBudgetRemainsBelowOnePercent() {
        let coordinator = FileSearchIndexCoordinatorConfiguration.standard
        let indexer = FileSearchBackgroundIndexerConfiguration.standard

        XCTAssertEqual(coordinator.firstRunDelay, 3)
        XCTAssertEqual(indexer.initialUserIdleDuration, 0)
        XCTAssertEqual(indexer.userIdleDuration, 0)
        XCTAssertLessThan(indexer.targetCPUFraction, 0.01)
        XCTAssertEqual(indexer.initialTargetCPUFraction, 0.20)
        XCTAssertEqual(indexer.recoveryTargetCPUFraction, 0.095, accuracy: 0.0001)
        XCTAssertGreaterThan(indexer.recoveryTargetCPUFraction, indexer.targetCPUFraction)
        XCTAssertLessThan(indexer.recoveryTargetCPUFraction, indexer.initialTargetCPUFraction)
        XCTAssertEqual(indexer.initialMicroBatchSize, 128)
        XCTAssertGreaterThan(indexer.initialMicroBatchSize, indexer.microBatchSize)
        XCTAssertGreaterThan(
            indexer.initialMaximumEntriesPerSecond,
            indexer.incrementalMaximumEntriesPerSecond
        )
    }

    func testIncrementalIndexContinuesWhileUserIsActiveAndSearchPanelIsOpen() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent(
            "AlwaysBackground",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let previous = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(previous, statistics: .init())
        try Data("background".utf8).write(
            to: root.appendingPathComponent("continues-while-active.txt")
        )
        try await store.markDirty(root.appendingPathComponent("continues-while-active.txt"))

        let gate = FileSearchActivityGate(requiredIdleDuration: 3_600)
        await gate.setActivity(true, blocker: .userActive)
        await gate.setActivity(true, blocker: .searchPanel)
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(roots: [
                    FileSearchBackgroundRoot(url: root, scope: .files)
                ])
            },
            activityGate: gate,
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                incrementalMaximumEntriesPerSecond: 500,
                userIdleDuration: 3_600,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            )
        )

        let result = await indexer.run(mode: .incremental)
        guard case let .completed(mode, roots, items) = result else {
            return XCTFail("expected active-user indexing to complete, got \(result)")
        }
        XCTAssertEqual(mode, .incremental)
        XCTAssertEqual(roots, 1)
        XCTAssertEqual(items, 1)

        let snapshot = await FileSearchService(store: store).currentSnapshot(
            for: FileSearchRequest(query: "continues-while-active")
        )
        XCTAssertEqual(
            snapshot.results.first?.item.displayName,
            "continues-while-active.txt"
        )
    }

    func testManualCoordinatorRunForcesCompleteFastIndex() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent(
            "ManualAuthorized",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        try Data("manual".utf8).write(
            to: root.appendingPathComponent("manual-index.txt")
        )

        let suiteName = "PEEK-ManualIndex-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = FileSearchIndexModeRecorder()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let activityGate = FileSearchActivityGate(requiredIdleDuration: 0)
        let coordinator = FileSearchIndexCoordinator(
            sink: store,
            rootProvider: { mode in
                await recorder.record(mode)
                return FileSearchBackgroundRootLease(roots: [
                    FileSearchBackgroundRoot(url: root, scope: .files)
                ])
            },
            activityGate: activityGate,
            indexerConfiguration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                initialMicroBatchSize: 64,
                initialTargetCPUFraction: 0.25,
                incrementalMaximumEntriesPerSecond: 500,
                initialMaximumEntriesPerSecond: 10_000,
                initialUserIdleDuration: 0,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            ),
            userDefaults: defaults
        )

        let result = await coordinator.rebuildNow()
        guard case let .completed(mode, roots, items) = result else {
            return XCTFail("expected completed manual index, got \(result)")
        }
        XCTAssertEqual(mode, .full)
        XCTAssertEqual(roots, 1)
        XCTAssertEqual(items, 2)
        let recordedModes = await recorder.recordedModes()
        XCTAssertEqual(recordedModes, [.full])

        let snapshot = await FileSearchService(store: store).currentSnapshot(
            for: FileSearchRequest(query: "manual-index")
        )
        XCTAssertEqual(snapshot.results.first?.item.displayName, "manual-index.txt")
    }

    func testManualRootRefreshIndexesOnlyRequestedConfiguredRoot() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let first = context.directory.appendingPathComponent("First", isDirectory: true)
        let second = context.directory.appendingPathComponent("Second", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: first.appendingPathComponent("first-only.txt"))
        try Data("two".utf8).write(to: second.appendingPathComponent("second-only.txt"))

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let coordinator = FileSearchIndexCoordinator(
            sink: store,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(roots: [
                    FileSearchBackgroundRoot(url: first, scope: .files),
                    FileSearchBackgroundRoot(url: second, scope: .files)
                ])
            },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            indexerConfiguration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                initialTargetCPUFraction: 0.05,
                initialMaximumEntriesPerSecond: 10_000,
                initialUserIdleDuration: 0,
                userIdleDuration: 0,
                maximumActivityPause: 1
            )
        )

        let result = await coordinator.rebuildRootNow(path: first.path)
        guard case let .completed(mode, roots, _) = result else {
            return XCTFail("expected one completed root, got \(result)")
        }
        XCTAssertEqual(mode, .incremental)
        XCTAssertEqual(roots, 1)
        let service = FileSearchService(store: store)
        let firstSnapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "first-only")
        )
        let secondSnapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "second-only")
        )
        XCTAssertEqual(firstSnapshot.results.first?.item.displayName, "first-only.txt")
        XCTAssertTrue(secondSnapshot.results.isEmpty)
    }

    func testMissingCountRootDoesNotBlockApplicationsOrReplaceOldGeneration() async throws {
        let context = makeContext()
        let apps = context.directory.appendingPathComponent("Applications", isDirectory: true)
        let app = apps.appendingPathComponent("Demo.app", isDirectory: true)
        let missing = context.directory.appendingPathComponent("Missing", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: missing)
        try await store.upsert([
            item(path: missing.appendingPathComponent("old-result.txt").path,
                 name: "old-result.txt", kind: .file)
        ], in: old)
        try await store.commitRootGeneration(old, statistics: .init())
        let tracker = FileSearchInitialIndexProgressTracker()
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [
                FileSearchBackgroundRoot(url: apps, scope: .applications),
                FileSearchBackgroundRoot(url: missing, scope: .files)
            ]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration,
            initialIndexProgress: tracker
        )
        let result = await indexer.run(mode: .full, resourceProfile: .fast)
        guard case let .failed(message) = result else {
            return XCTFail("expected root failure, got \(result)")
        }
        XCTAssertTrue(message.contains(missing.path))
        let service = FileSearchService(store: store)
        let appsSnapshot = await service.currentSnapshot(for: .init(query: "Demo"))
        let oldSnapshot = await service.currentSnapshot(for: .init(query: "old-result"))
        XCTAssertEqual(appsSnapshot.results.first?.item.url.path, app.path)
        XCTAssertEqual(oldSnapshot.results.count, 1)
        let metadata = try await service.indexMetadata()
        XCTAssertEqual(metadata.committedRootCount, 2)
        XCTAssertEqual(metadata.indexingRootCount, 0)
        let dirty = try await store.dirtyPaths(limit: 10)
        XCTAssertTrue(dirty.contains { $0.path == missing.path })
        let progress = await tracker.snapshot()
        XCTAssertEqual(progress?.phase, .failed)
        XCTAssertEqual(progress?.failureMessage, message)
    }

    func testUnreadableChildStillCommitsReadableSiblingsAndHidesProgress() async throws {
        let context = makeContext()
        let denied = context.directory.appendingPathComponent("A-Denied", isDirectory: true)
        let child = denied.appendingPathComponent("Restricted", isDirectory: true)
        let healthy = context.directory.appendingPathComponent("Z-Healthy", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: healthy, withIntermediateDirectories: true)
        try Data().write(to: healthy.appendingPathComponent("healthy.txt"))
        try Data().write(to: denied.appendingPathComponent("sibling.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: child.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
        }
        guard !FileManager.default.isReadableFile(atPath: child.path) else {
            throw XCTSkip("test runner can read permission-restricted directories")
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let tracker = FileSearchInitialIndexProgressTracker()
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [
                FileSearchBackgroundRoot(url: denied, scope: .files),
                FileSearchBackgroundRoot(url: healthy, scope: .files)
            ]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration,
            initialIndexProgress: tracker
        )
        let result = await indexer.run(mode: .full)
        guard case let .completed(_, roots, _) = result else {
            return XCTFail("expected completed pass with a restricted descendant, got \(result)")
        }
        XCTAssertEqual(roots, 2)
        let service = FileSearchService(store: store)
        let snapshot = await service.currentSnapshot(for: .init(query: "healthy.txt"))
        XCTAssertEqual(snapshot.results.count, 1)
        let sibling = await service.currentSnapshot(for: .init(query: "sibling.txt"))
        XCTAssertEqual(sibling.results.count, 1)
        let statuses = try await store.rootStatuses()
        XCTAssertEqual(statuses.first { $0.rootPath == denied.path }?.inaccessibleLocationCount, 1)
        let metadata = try await store.metadata()
        XCTAssertEqual(metadata.committedRootCount, 2)
        XCTAssertEqual(metadata.indexingRootCount, 0)
        let progress = await tracker.snapshot()
        XCTAssertNil(progress)
    }

    func testDeviceFSInvalidArgumentIsLocalOnlyForVirtualDescendants() {
        let home = URL(fileURLWithPath: "/Users/fixture", isDirectory: true)
        let child = home.appendingPathComponent("Library/Developer/CoreDevice/DeviceFS/phone.localized/DiagnosticReports")
        let invalidArgument = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))])
        let issues = FileSearchTraversalIssues()
        XCTAssertTrue(issues.continueAfter(invalidArgument, at: child, root: home))
        XCTAssertNil(issues.fatalError)
        XCTAssertEqual(issues.distinctInaccessiblePaths, [child.path])
        XCTAssertTrue(FileSearchTraversalIssues.isInaccessibleChange(invalidArgument, target: child, owner: home))
        XCTAssertFalse(FileSearchTraversalIssues.isInaccessibleChange(invalidArgument, target: child, owner: child))
        let neighbor = home.appendingPathComponent("Library/Developer/CoreDevice/DeviceFS-copy/sub")
        XCTAssertFalse(FileSearchTraversalIssues().continueAfter(invalidArgument, at: neighbor, root: home))
        XCTAssertFalse(FileSearchTraversalIssues().continueAfter(invalidArgument, at: child, root: child))
        let ioError = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))])
        XCTAssertFalse(FileSearchTraversalIssues.isInaccessibleChange(ioError, target: child, owner: home))
        XCTAssertFalse(FileSearchTraversalIssues().continueAfter(ioError, at: child, root: home))
    }

    func testInaccessibleChangePreservesOldRowsAndRetriesOnlyThatSubtree() async throws {
        let context = makeContext()
        let root = context.directory
        let denied = root.appendingPathComponent("A-Denied", isDirectory: true)
        let old = denied.appendingPathComponent("retained.txt")
        let sibling = root.appendingPathComponent("healthy.txt")
        let manager = FileManager.default
        try manager.createDirectory(at: denied, withIntermediateDirectories: true)
        try Data().write(to: old)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let tracker = FileSearchInitialIndexProgressTracker()
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0), configuration: indexingTestConfiguration,
           initialIndexProgress: tracker)
        let full = await indexer.run(mode: .full)
        XCTAssertEqual(full, .completed(mode: .full, roots: 1, items: 3))
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
        guard !manager.isReadableFile(atPath: denied.path) else { throw XCTSkip("runner can read restricted folders") }
        try Data().write(to: sibling)
        try await store.markDirty(denied)
        try await store.markDirty(sibling)
        let delta = await indexer.run(mode: .incremental, trigger: .fileEvents)
        XCTAssertEqual(delta, .completed(mode: .incremental, roots: 1, items: 1))
        let progress = await tracker.snapshot()
        XCTAssertNil(progress)
        let retained = try await store.query(.init(query: "retained.txt"))
        let updated = try await store.query(.init(query: "healthy.txt"))
        let queued = try await store.dirtyPaths()
        let ready = try await store.readyDirtyPaths(limit: 10)
        let metadata = try await store.metadata()
        XCTAssertEqual(retained.results.count, 1)
        XCTAssertEqual(updated.results.count, 1)
        XCTAssertEqual(queued.map(\.path), [denied.path])
        XCTAssertTrue(ready.isEmpty)
        XCTAssertEqual(metadata.indexingRootCount, 0)
        try await store.deferRetry(denied, now: Date(timeIntervalSinceNow: -86_500))
        let onlyDenied = await indexer.run(mode: .incremental)
        XCTAssertEqual(onlyDenied, .noChanges)
        let delayed = try await store.isRetryDelayed(denied)
        XCTAssertTrue(delayed)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
        try manager.removeItem(at: old)
        try Data().write(to: denied.appendingPathComponent("restored.txt"))
        try await store.deferRetry(denied, now: Date(timeIntervalSinceNow: -86_500))
        let recovered = await indexer.run(mode: .incremental)
        XCTAssertEqual(recovered, .completed(mode: .incremental, roots: 1, items: 2))
        let restored = try await store.query(.init(query: "restored.txt"))
        let removed = try await store.query(.init(query: "retained.txt"))
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(restored.results.count, 1)
        XCTAssertTrue(removed.results.isEmpty)
        XCTAssertTrue(pending.isEmpty)
        await store.close()
    }

    func testPriorityAppChangeResumesFullPassWithoutRevisitingCommittedRoots() async throws {
        let context = makeContext()
        let suite = "PEEK-Preemption-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let first = context.directory.appendingPathComponent("A", isDirectory: true)
        let second = context.directory.appendingPathComponent("B", isDirectory: true)
        for root in [first, second] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        for i in 0..<70 { try Data().write(to: second.appendingPathComponent("sample-\(i)")) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let modes = FileSearchIndexModeRecorder()
        let checkpoint = expectation(description: "First batch of second root")
        let sink = ObservingBackgroundIndexSink(store: store, afterUpsert: { token in
            if token.rootPath == second.path, await modes.recordedModes() == [.full] {
                checkpoint.fulfill()
                try await Task.sleep(nanoseconds: 15_000_000_000)
            }
        })
        let config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        var indexing = indexingTestConfiguration
        indexing.initialMicroBatchSize = 32
        let coordinator = FileSearchIndexCoordinator(sink: sink, rootProvider: { mode in
            await modes.record(mode)
            return .init(roots: [.init(url: first, scope: .files, priority: 0),
                                 .init(url: second, scope: .files, priority: 1)])
        }, activityGate: .init(requiredIdleDuration: 0), indexerConfiguration: indexing,
            coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            requestFullIndexAtStart: true)
        await coordinator.setEventMonitoringAvailable(true)
        await coordinator.start()
        let initial = Task { await coordinator.runNow() }
        await fulfillment(of: [checkpoint], timeout: 5)
        let app = first.appendingPathComponent("Removed.app")
        try await store.markDirty(app)
        await coordinator.fileEventsDidArrive(applicationPaths: [app.path])
        let interrupted = await initial.value
        XCTAssertEqual(interrupted, .deferred)
        let deadline = Date(timeIntervalSinceNow: 10)
        while Date() < deadline, UserDefaults(suiteName: suite)?.double(forKey: config.lastFullIndexDefaultsKey) == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await coordinator.stop()
        let recorded = await modes.recordedModes()
        XCTAssertEqual(recorded, [.full, .incremental, .full])
        XCTAssertGreaterThan(UserDefaults(suiteName: suite)?.double(forKey: config.lastFullIndexDefaultsKey) ?? 0, 0)
        let sizes = await sink.upsertBatchSizes()
        XCTAssertEqual(sizes.reduce(0, +), 72, "Each of the two directories and 70 files is scanned once")
        let remaining = try await store.dirtyPaths()
        XCTAssertTrue(remaining.isEmpty)
        let next = await coordinator.runNow()
        XCTAssertEqual(next, .noChanges)
        await store.close()
    }

    func testResumedFullPassRevisitsEarlierRootsAfterGrantChanges() async throws {
        let context = makeContext()
        let first = context.directory.appendingPathComponent("A", isDirectory: true)
        let nested = first.appendingPathComponent("Nested", isDirectory: true)
        let second = context.directory.appendingPathComponent("B", isDirectory: true)
        for root in [nested, second] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try Data().write(to: nested.appendingPathComponent("inside.txt"))
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let modes = FileSearchIndexModeRecorder()
        let sink = ObservingBackgroundIndexSink(store: store, beforeBegin: { url in
            if url == second, await modes.recordedModes() == [.full] { throw CancellationError() }
        })
        let indexer = FileSearchBackgroundIndexer(sink: sink, rootProvider: { mode in
            await modes.record(mode)
            var roots = [FileSearchBackgroundRoot(url: first, scope: .files, priority: 0),
                         FileSearchBackgroundRoot(url: second, scope: .files, priority: 1)]
            if await modes.recordedModes().count > 1 {
                roots.append(.init(url: nested, scope: .files, priority: 2))
            }
            return .init(roots: roots)
        }, activityGate: .init(), configuration: indexingTestConfiguration)
        let passID = UUID()
        let initial = await indexer.run(mode: .full, fullPassID: passID)
        XCTAssertEqual(initial, .deferred)
        try Data().write(to: first.appendingPathComponent("newly-visible.txt"))
        let resumed = await indexer.run(mode: .full, fullPassID: passID)
        guard case .completed(.full, 3, _) = resumed else { return XCTFail("Unexpected result \(resumed)") }
        let refreshed = try await store.query(.init(query: "newly-visible"))
        XCTAssertEqual(refreshed.results.count, 1)
        let metadata = try await store.metadata()
        XCTAssertEqual(metadata.statistics.indexedFiles, 2)
        await store.close()
    }

    func testOneShotRebuildOverridesPreviousFailureOnlyOnce() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let suite = "PEEK-OneShot-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let key = FileSearchIndexCoordinatorConfiguration.standard.lastFullIndexDefaultsKey + ".failedAttempt"
        UserDefaults(suiteName: suite)?.set(Date().timeIntervalSince1970, forKey: key)
        let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0), indexerConfiguration: indexingTestConfiguration,
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), requestFullIndexAtStart: true)
        let rebuilt = await coordinator.runNow()
        XCTAssertEqual(rebuilt, .completed(mode: .full, roots: 1, items: 1))
        XCTAssertEqual(UserDefaults(suiteName: suite)?.double(forKey: key), 0)
        let next = await coordinator.runNow()
        XCTAssertEqual(next, .noChanges)
        await store.close()
    }

    func testRecoveryCleanupStaysBoundedAndProtectsActiveAndStagingRows() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        let abandoned = try await store.beginRootGeneration(rootURL: root)
        let count = FileSearchCleanup.maximumBatchSize
        let fixtures = (0..<(count + 1)).map {
            item(path: root.path + "/file\($0)", name: "file\($0)", kind: .file)
        }
        try await store.upsert(fixtures, in: abandoned)
        try await store.abortRootGeneration(abandoned)
        let active = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([fixtures[0]], in: active)
        try await store.commitRootGeneration(active)
        let staged = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([fixtures[1]], in: staged)
        let first = try await store.purgeOrphanedEntries(limit: .max)
        let last = try await store.purgeOrphanedEntries(limit: 256)
        let done = try await store.purgeOrphanedEntries(limit: .max)
        let before = try await store.query(.init(query: "file0"))
        XCTAssertEqual(first, count)
        XCTAssertEqual(last, 1)
        XCTAssertEqual(done, 0)
        XCTAssertEqual(before.results.count, 1)
        try await store.commitRootGeneration(staged)
        let after = try await store.query(.init(query: "file1"))
        XCTAssertEqual(after.results.count, 1)
        await store.close()
    }

    func testTraversalDistinguishesTemporaryChildErrorsFromUnderlyingIOFailure() {
        let root = URL(fileURLWithPath: "/Root", isDirectory: true)
        let child = root.appendingPathComponent("Cloud")
        for error in [
            NSError(domain: "NSFileProviderErrorDomain", code: -1000),
            NSError(domain: NSPOSIXErrorDomain, code: Int(ESTALE)),
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue)
        ] {
            let issues = FileSearchTraversalIssues()
            XCTAssertTrue(issues.continueAfter(error, at: child, root: root))
            XCTAssertEqual(issues.distinctInaccessiblePaths, [child.path])
            XCTAssertFalse(issues.continueAfter(error, at: root, root: root))
        }
        let replaced = FileSearchTraversalIssues()
        XCTAssertTrue(replaced.continueAfter(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR)),
                                              at: child, root: root))
        XCTAssertTrue(replaced.inaccessiblePaths.isEmpty)
        let ioError = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))])
        XCTAssertFalse(FileSearchTraversalIssues().continueAfter(ioError, at: child, root: root))
    }

    func testRelaunchDuringPreservationCountsEachProtectedRowOnce() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let privatePath = root.path + "/Private"
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        let protected = (0..<5).map { item(path: privatePath + "/\($0)", name: "protected\($0)", kind: .file) }
        try await store.upsert(protected, in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        let scanned = item(path: root.path, name: "Workspace", kind: .folder)
        let saved = FileSearchScanCheckpoint(token: token, target: root.path,
            scope: FileSearchBackgroundRootScope.files.rawValue, excludedSubtrees: [], exclusions: .init(paths: []),
            lastPath: privatePath, descend: false, indexed: 1,
            statistics: .init(indexedApplications: 0, indexedFiles: 0, indexedFolders: 1),
            inaccessiblePaths: [privatePath])
        try await store.upsert([scanned], in: token, checkpoint: saved)
        let first = try await store.preserveCommittedEntries(under: privatePath, excluding: [],
                                                              in: token, afterPath: nil, limit: 2)
        XCTAssertTrue(first.hasMore)
        await store.close()
        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        let restored = try await reopened.checkpoint(forRoot: root.path)
        XCTAssertEqual(restored?.indexed, 3)
        XCTAssertEqual(restored?.statistics.indexedFiles, 2)
        let retry = FileSearchBackgroundIndexer(sink: reopened, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), configuration: indexingTestConfiguration)
        let result = await retry.run(mode: .incremental)
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 6))
        let stats = try await reopened.metadata().statistics
        XCTAssertEqual(stats.indexedFiles, 5)
        XCTAssertEqual(stats.inaccessibleLocations, 1)
        let visible = try await reopened.query(.init(query: "protected"))
        XCTAssertEqual(visible.results.count, 5)
        await reopened.close()
    }

    func testRestrictedChildSurvivesInterruptedComparison() async throws {
        let context = makeContext()
        let root = context.directory
        let restricted = root.appendingPathComponent("A-Private", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: restricted, withIntermediateDirectories: true)
        for i in 0..<70 { try Data().write(to: root.appendingPathComponent("visible-\(i)")) }
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
        guard !manager.isReadableFile(atPath: restricted.path) else {
            throw XCTSkip("test runner can read permission-restricted directories")
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([
            item(path: restricted.path + "/hidden", name: "protected", kind: .file),
            item(path: root.path + "/deleted", name: "deleted", kind: .file)
        ], in: old)
        try await store.commitRootGeneration(old)
        let provider: FileSearchBackgroundRootProvider = { _ in .init(roots: [.init(url: root, scope: .files)]) }
        let sink = ObservingBackgroundIndexSink(store: store, afterUpsert: { _ in throw CancellationError() })
        let config = FileSearchBackgroundIndexerConfiguration(initialMicroBatchSize: 32)
        let interrupted = FileSearchBackgroundIndexer(sink: sink, rootProvider: provider,
                                                       activityGate: .init(), configuration: config)
        let stopped = await interrupted.run(mode: .full)
        XCTAssertEqual(stopped, .deferred)
        let saved = try await store.checkpoint(forRoot: root.path)
        XCTAssertEqual(saved?.inaccessiblePaths, [restricted.path])
        XCTAssertEqual(saved?.token.reuseGeneration, old.generation)
        await store.close()
        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        let retry = FileSearchBackgroundIndexer(sink: reopened, rootProvider: provider,
                                                 activityGate: .init(), configuration: config)
        let done = await retry.run(mode: .incremental)
        guard case .completed = done else { return XCTFail("expected a resumed comparison: \(done)") }
        let stats = try await reopened.metadata().statistics
        XCTAssertEqual(stats.inaccessibleLocations, 1)
        XCTAssertEqual(stats.indexedFiles, 71)
        let visible = try await reopened.query(.init(query: "protected"))
        XCTAssertEqual(visible.results.count, 1)
        let gone = try await reopened.query(.init(query: "deleted"))
        XCTAssertTrue(gone.results.isEmpty)
        await reopened.close()
    }

    func testTraversalRecoversFromDescendantPermissionAndRemovalErrors() {
        let root = URL(fileURLWithPath: "/TestRoot")
        let child = root.appendingPathComponent("Restricted")
        for error in [
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
        ] {
            let issues = FileSearchTraversalIssues()
            XCTAssertTrue(issues.continueAfter(error, at: child, root: root))
            XCTAssertEqual(issues.distinctInaccessiblePaths, [child.path])
            XCTAssertNil(issues.fatalError)
            XCTAssertFalse(FileSearchTraversalIssues().continueAfter(error, at: root, root: root))
            XCTAssertFalse(FileSearchTraversalIssues().continueAfter(
                error, at: URL(fileURLWithPath: "/TestRootSibling"), root: root
            ))
        }
        let vanished = FileSearchTraversalIssues()
        XCTAssertTrue(vanished.continueAfter(CocoaError(.fileReadNoSuchFile), at: child, root: root))
        XCTAssertTrue(vanished.inaccessiblePaths.isEmpty)
        let ioFailure = FileSearchTraversalIssues()
        XCTAssertFalse(ioFailure.continueAfter(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)), at: child, root: root))
        XCTAssertNotNil(ioFailure.fatalError)
        let nested = FileSearchTraversalIssues()
        for url in [child.appendingPathComponent("Nested"), child, root.appendingPathComponent("Restricted-Sibling")] {
            XCTAssertTrue(nested.continueAfter(CocoaError(.fileReadNoPermission), at: url, root: root))
        }
        XCTAssertEqual(nested.distinctInaccessiblePaths, [child.path, root.appendingPathComponent("Restricted-Sibling").path])
    }

    func testRemovingPendingRootDuringFullScanDoesNotRepublishIt() async throws {
        let context = makeContext()
        let a = context.directory.appendingPathComponent("A", isDirectory: true)
        let b = context.directory.appendingPathComponent("B", isDirectory: true)
        for root in [a, b] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let file = b.appendingPathComponent("removed-grant.txt")
        try Data().write(to: file)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        try await store.reconcileRoots(retaining: [a, b], revision: 1)
        let old = try await store.beginRootGeneration(rootURL: b)
        try await store.upsert([item(path: file.path, name: file.lastPathComponent, kind: .file)], in: old)
        try await store.commitRootGeneration(old)
        let before = try await store.query(.init(query: "removed-grant", includeHidden: true))
        XCTAssertEqual(before.results.count, 1)

        let sink = ObservingBackgroundIndexSink(store: store, afterUpsert: { token in
            guard token.rootPath == a.standardizedFileURL.path else { return }
            try await store.reconcileRoots(retaining: [a], revision: 2)
        })
        let indexer = FileSearchBackgroundIndexer(
            sink: sink, rootProvider: { _ in
                .init(roots: [.init(url: a, scope: .files), .init(url: b, scope: .files)])
            }, activityGate: .init(requiredIdleDuration: 0), configuration: indexingTestConfiguration,
            initialIndexProgress: .init()
        )
        let result = await indexer.run(mode: .full)
        XCTAssertEqual(result, .deferred)
        let after = try await store.query(.init(query: "removed-grant", includeHidden: true))
        XCTAssertTrue(after.results.isEmpty)
        let roots = try await store.rootStatuses()
        XCTAssertEqual(roots.map(\.rootPath), [a.standardizedFileURL.path])
        let pending = try await store.dirtyPaths()
        XCTAssertTrue(pending.isEmpty)
        await store.close()
    }

    func testStaleResolutionCannotUndoRevocationOrQueueRetriesButRegrantWorks() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Grant", isDirectory: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        try await store.reconcileRoots(retaining: [root], revision: 1)
        let active = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(active)
        let path = root.appendingPathComponent("in-flight.txt").standardizedFileURL
        try await store.markDirty(path)
        let read = try await store.leafSnapshot([path.path], under: active.rootPath)
        let snapshot = try XCTUnwrap(read)
        let revision = try XCTUnwrap(snapshot.revisions.first ?? nil)
        let pending = try await store.beginComparison(rootURL: root)
        try await store.reconcileRoots(retaining: [], revision: 2)
        do {
            try await store.reconcileRoots(retaining: [root], revision: 1)
            XCTFail("A late bookmark resolution must not restore the old grant")
        } catch is CancellationError {}
        do {
            _ = try await store.beginRootGeneration(rootURL: root)
            XCTFail("An old lease must not recreate the removed root")
        } catch is CancellationError {}
        do {
            try await store.commitRootGeneration(pending)
            XCTFail("An in-flight scan must not publish a removed root")
        } catch is CancellationError {}
        do {
            _ = try await store.applyLeafBatch(
                [.init(path: path.path, revision: revision, item: nil)],
                under: active.rootPath, generation: snapshot.generation, maximumIndexedItems: 10
            )
            XCTFail("A revoked leaf batch must be cancelled")
        } catch is CancellationError {}
        try await store.postponeRetry(path)
        let dirty = try await store.dirtyPaths()
        XCTAssertTrue(dirty.isEmpty)
        try await store.reconcileRoots(retaining: [root], revision: 3)
        let fresh = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(fresh)
        let roots = try await store.rootStatuses()
        XCTAssertEqual(roots.map(\.rootPath), [fresh.rootPath])
        await store.close()
    }

    func testRestrictedPreservationFiltersDevelopmentCachesBeforePaging() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Root", isDirectory: true)
        let restricted = root.appendingPathComponent("Restricted_%_中", isDirectory: true).standardizedFileURL.path
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        let anchors = FileSearchExclusionPolicy.cacheDirectories.map { restricted + $0 }
        let cached = anchors.flatMap { path in
            [item(path: path, name: "cache-dir", kind: .folder),
             item(path: path + "/cached.dat", name: "cached.dat", kind: .file)]
        }
        let kept = [restricted + "/.m2/repository-other/file", restricted + "/.m2/settings.xml"]
        try await store.upsert(cached + kept.map { item(path: $0, name: "keep", kind: .file) }, in: old)
        try await store.commitRootGeneration(old)
        let scan = try await store.beginComparison(rootURL: root)
        let first = try await store.preserveCommittedEntries(
            under: restricted, excluding: [], excludeDevelopmentCaches: true,
            in: scan, afterPath: nil, limit: 1
        )
        XCTAssertEqual(first.entries.map(\.path), [kept[0]])
        XCTAssertTrue(first.hasMore)
        let second = try await store.preserveCommittedEntries(
            under: restricted, excluding: [], excludeDevelopmentCaches: true,
            in: scan, afterPath: first.entries.last?.path, limit: 1
        )
        XCTAssertEqual(second.entries.map(\.path), [kept[1]])
        XCTAssertFalse(second.hasMore)
        try await store.commitRootGeneration(scan)
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, kept.count)
        let hits = try await store.query(.init(query: "cached.dat", includeHidden: true))
        XCTAssertTrue(hits.results.isEmpty)
        await store.close()
    }

    func testPreservedEntryBatchesRespectBoundariesExclusionsAndNewerMetadata() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Root")
        let restricted = root.appendingPathComponent("Restricted_%_中")
        let excluded = restricted.appendingPathComponent("Excluded")
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        let files = (0..<5).map { number in
            item(path: restricted.appendingPathComponent("file-\(number).txt").path,
                 name: "old-\(number).txt", kind: .file)
        }
        try await store.upsert(files + [
            item(path: excluded.appendingPathComponent("secret.txt").path, name: "excluded.txt", kind: .file),
            item(path: root.appendingPathComponent("Restricted_%_中-sibling/other.txt").path, name: "other.txt", kind: .file)
        ], in: old)
        try await store.commitRootGeneration(old)
        let replacement = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([
            item(path: files[0].url.path, name: "newer-name.txt", kind: .file)
        ], in: replacement)
        let probe = try await store.preserveCommittedEntries(
            under: restricted.path, excluding: [excluded.path], in: replacement, afterPath: nil, limit: 0
        )
        XCTAssertTrue(probe.entries.isEmpty)
        XCTAssertTrue(probe.hasMore)
        let meter = FileSearchCPUWorkMeter()
        var copied: [FileSearchPreservedEntry] = []
        var cursor: String?
        repeat {
            let batch = try await FileSearchCPUWork.$meter.withValue(meter) {
                try await store.preserveCommittedEntries(
                    under: restricted.path, excluding: [excluded.path], in: replacement,
                    afterPath: cursor, limit: 2
                )
            }
            XCTAssertLessThanOrEqual(batch.entries.count, 2)
            copied += batch.entries
            cursor = batch.entries.last?.path
            if !batch.hasMore { break }
        } while copied.count < 10
        XCTAssertEqual(copied.count, 4)
        XCTAssertGreaterThan(meter.totalCPUTime, 0)
        try await store.commitRootGeneration(replacement)
        let service = FileSearchService(store: store)
        let fresh = await service.currentSnapshot(for: .init(query: "newer-name"))
        XCTAssertEqual(fresh.results.first?.item.url.path, files[0].url.path)
        let gone = await service.currentSnapshot(for: .init(query: "excluded"))
        XCTAssertTrue(gone.results.isEmpty)
        let other = await service.currentSnapshot(for: .init(query: "other.txt"))
        XCTAssertTrue(other.results.isEmpty)
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 5)
        do {
            _ = try await store.preserveCommittedEntries(
                under: restricted.path, excluding: [], in: old, afterPath: nil, limit: 2
            )
            XCTFail("stale generation must not receive preserved rows")
        } catch FileSearchIndexStoreError.staleGeneration {}
    }

    func testPermissionLostAtScanStartPreservesOnlyRestrictedEntriesAndRecovers() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Root", isDirectory: true)
        let restricted = root.appendingPathComponent("Restricted", isDirectory: true)
        try FileManager.default.createDirectory(at: restricted, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("readable-new.txt"))
        try Data().write(to: restricted.appendingPathComponent("newly-readable.txt"))
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([
            item(path: restricted.appendingPathComponent("old-protected.txt").path, name: "old-protected.txt", kind: .file),
            item(path: root.appendingPathComponent("deleted-elsewhere.txt").path, name: "deleted-elsewhere.txt", kind: .file)
        ], in: old)
        try await store.commitRootGeneration(old)
        let tracker = FileSearchInitialIndexProgressTracker()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
        guard !FileManager.default.isReadableFile(atPath: restricted.path) else {
            throw XCTSkip("test runner can read permission-restricted directories")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path)
        let sink = ObservingBackgroundIndexSink(store: store, beforeBegin: { _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        })
        let roots: FileSearchBackgroundRootProvider = { _ in
            FileSearchBackgroundRootLease(roots: [.init(url: root, scope: .files)])
        }
        let indexer = FileSearchBackgroundIndexer(
            sink: sink, rootProvider: roots, activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration, initialIndexProgress: tracker
        )
        let result = await indexer.run(mode: .full)
        guard case .completed = result else { return XCTFail("expected partial-access completion, got \(result)") }
        let service = FileSearchService(store: store)
        let preserved = await service.currentSnapshot(for: .init(query: "old-protected"))
        let removed = await service.currentSnapshot(for: .init(query: "deleted-elsewhere"))
        let readable = await service.currentSnapshot(for: .init(query: "readable-new"))
        XCTAssertEqual(preserved.results.count, 1)
        XCTAssertTrue(removed.results.isEmpty)
        XCTAssertEqual(readable.results.count, 1)
        let completedProgress = await tracker.snapshot()
        XCTAssertNil(completedProgress)
        let statuses = try await store.rootStatuses()
        XCTAssertEqual(statuses.first?.inaccessibleLocationCount, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path)
        let recovery = FileSearchBackgroundIndexer(
            sink: store, rootProvider: roots, activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration
        )
        let recovered = await recovery.run(mode: .full)
        guard case .completed = recovered else { return XCTFail("expected recovery, got \(recovered)") }
        let stale = await service.currentSnapshot(for: .init(query: "old-protected"))
        let current = await service.currentSnapshot(for: .init(query: "newly-readable"))
        XCTAssertTrue(stale.results.isEmpty)
        XCTAssertEqual(current.results.count, 1)
        let recoveredStatus = try await store.rootStatuses()
        XCTAssertEqual(recoveredStatus.first?.inaccessibleLocationCount, 0)
    }

    func testPermissionRestoredAtScanStartLeavesNoStaleWarning() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Root", isDirectory: true)
        let restricted = root.appendingPathComponent("Restricted", isDirectory: true)
        try FileManager.default.createDirectory(at: restricted, withIntermediateDirectories: true)
        try Data().write(to: restricted.appendingPathComponent("recovered.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
        guard !FileManager.default.isReadableFile(atPath: restricted.path) else {
            throw XCTSkip("test runner can read permission-restricted directories")
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let tracker = FileSearchInitialIndexProgressTracker()
        let sink = ObservingBackgroundIndexSink(store: store, beforeBegin: { _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path)
        }, afterUpsert: { _ in
            let progress = await tracker.snapshot()
            XCTAssertEqual(progress?.discoveredItems, 3)
        })
        let indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [.init(url: root, scope: .files)]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration, initialIndexProgress: tracker
        )
        let result = await indexer.run(mode: .full)
        XCTAssertEqual(result, .completed(mode: .full, roots: 1, items: 3))
        let statuses = try await store.rootStatuses()
        XCTAssertEqual(statuses.first?.inaccessibleLocationCount, 0)
        let progress = await tracker.snapshot()
        XCTAssertNil(progress)
    }

    func testRestrictedDescendantCompletionPersistsAndNextLaunchUsesIncrementalIndex() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("A-Root", isDirectory: true)
        let restricted = root.appendingPathComponent("Restricted", isDirectory: true)
        let healthy = context.directory.appendingPathComponent("Z-Healthy", isDirectory: true)
        try FileManager.default.createDirectory(at: restricted, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: healthy, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("readable.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
        guard !FileManager.default.isReadableFile(atPath: restricted.path) else {
            throw XCTSkip("test runner can read permission-restricted directories")
        }
        let suite = "PEEK-PermissionCompletion-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let modes = FileSearchIndexModeRecorder()
        let provider: FileSearchBackgroundRootProvider = { mode in
            await modes.record(mode)
            return FileSearchBackgroundRootLease(roots: [
                .init(url: root, scope: .files), .init(url: healthy, scope: .files)
            ])
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let first = FileSearchIndexCoordinator(
            sink: store, rootProvider: provider, activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            indexerConfiguration: indexingTestConfiguration,
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite))
        )
        let firstRun = await first.runNow()
        guard case let .completed(.full, roots, _) = firstRun else {
            return XCTFail("restricted child must not fail the full pass: \(firstRun)")
        }
        XCTAssertEqual(roots, 2)
        XCTAssertGreaterThan(UserDefaults(suiteName: suite)?.double(forKey: "fileSearch.lastCompletedFullIndex.v1") ?? 0, 0)
        await store.close()
        let reopened = FileSearchIndexStore(databaseURL: context.databaseURL)
        let persisted = try await reopened.rootStatuses()
        XCTAssertEqual(persisted.first { $0.rootPath == root.path }?.inaccessibleLocationCount, 1)
        let second = FileSearchIndexCoordinator(
            sink: reopened, rootProvider: provider, activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            indexerConfiguration: indexingTestConfiguration,
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite))
        )
        let nextRun = await second.runNow()
        XCTAssertEqual(nextRun, .noChanges, "No filesystem events: keep the committed index without another scan")
        let recorded = await modes.recordedModes()
        XCTAssertEqual(recorded, [.full, .incremental])
    }

    func testPreservationCapacityLimitKeepsOldCommittedGenerationIntact() async throws {
        let context = makeContext()
        let root = context.directory.appendingPathComponent("Root", isDirectory: true)
        let restricted = root.appendingPathComponent("Restricted", isDirectory: true)
        try FileManager.default.createDirectory(at: restricted, withIntermediateDirectories: true)
        for index in 0..<10 {
            try Data().write(to: root.appendingPathComponent("new-\(index).txt"))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
        guard !FileManager.default.isReadableFile(atPath: restricted.path) else {
            throw XCTSkip("test runner can read permission-restricted directories")
        }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert((0..<995).map { index in
            item(path: restricted.appendingPathComponent("old-\(index).txt").path,
                 name: "old-\(index).txt", kind: .file)
        }, in: old)
        try await store.commitRootGeneration(old)
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [.init(url: root, scope: .files)]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration
        )
        let result = await indexer.run(mode: .full)
        guard case .limited = result else { return XCTFail("must signal capacity without losing protected rows: \(result)") }
        let limited = try await store.hasReachedLimit()
        XCTAssertTrue(limited)
        let statuses = try await store.rootStatuses()
        XCTAssertEqual(statuses.first?.indexedItemCount, 995)
        XCTAssertEqual(statuses.first?.isIndexing, false)
        let snapshot = await FileSearchService(store: store).currentSnapshot(for: .init(query: "old-994"))
        XCTAssertEqual(snapshot.results.count, 1)
    }

    func testFailedScanAbortsOnlyItsRootAndContinuesLaterRoots() async throws {
        let context = makeContext()
        let failing = context.directory.appendingPathComponent("A-Failing", isDirectory: true)
        let healthy = context.directory.appendingPathComponent("Z-Healthy", isDirectory: true)
        try FileManager.default.createDirectory(at: failing, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: healthy, withIntermediateDirectories: true)
        try Data().write(to: failing.appendingPathComponent("staged.txt"))
        try Data().write(to: healthy.appendingPathComponent("healthy.txt"))
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let old = try await store.beginRootGeneration(rootURL: failing)
        try await store.upsert([
            item(path: failing.appendingPathComponent("old.txt").path, name: "old.txt", kind: .file)
        ], in: old)
        try await store.commitRootGeneration(old, statistics: .init())
        let tracker = FileSearchInitialIndexProgressTracker()
        let sink = ObservingBackgroundIndexSink(store: store, afterUpsert: { token in
            if token.rootPath == failing.path { throw CocoaError(.fileReadNoPermission) }
        })
        let indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [
                FileSearchBackgroundRoot(url: failing, scope: .files),
                FileSearchBackgroundRoot(url: healthy, scope: .files)
            ]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration,
            initialIndexProgress: tracker
        )
        let result = await indexer.run(mode: .full, resourceProfile: .fast)
        guard case .failed = result else { return XCTFail("expected failure, got \(result)") }
        let service = FileSearchService(store: store)
        let oldResult = await service.currentSnapshot(for: .init(query: "old.txt"))
        let stagedResult = await service.currentSnapshot(for: .init(query: "staged.txt"))
        let healthyResult = await service.currentSnapshot(for: .init(query: "healthy.txt"))
        XCTAssertEqual(oldResult.results.count, 1)
        XCTAssertTrue(stagedResult.results.isEmpty)
        XCTAssertEqual(healthyResult.results.count, 1)
        let metadata = try await service.indexMetadata()
        XCTAssertEqual(metadata.indexingRootCount, 0)
        let dirty = try await store.dirtyPaths(limit: 10)
        XCTAssertTrue(dirty.contains { $0.path == failing.path })
    }

    func testSinglePassIndexesLiveChangesWithoutInventingATotal() async throws {
        let context = makeContext()
        let first = context.directory.appendingPathComponent("A-First", isDirectory: true)
        let second = context.directory.appendingPathComponent("B-Second", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let removed = first.appendingPathComponent("removed.txt")
        try Data().write(to: removed)
        for number in 0 ..< 9 {
            try Data().write(to: second.appendingPathComponent("item-\(number).txt"))
        }
        let tracker = FileSearchInitialIndexProgressTracker()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let sink = ObservingBackgroundIndexSink(store: store, beforeBegin: { root in
            if root == first {
                try Data().write(to: first.appendingPathComponent("added.txt"))
                try FileManager.default.removeItem(at: removed)
                let progress = await tracker.snapshot()
                XCTAssertEqual(progress?.discoveredItems, 0)
                XCTAssertEqual(progress?.phase, .indexingFiles)
                XCTAssertNil(progress?.fractionCompleted)
                XCTAssertNil(progress?.estimatedRemaining)
            } else if root == second {
                let progress = await tracker.snapshot()
                XCTAssertEqual(progress?.discoveredItems, 2, "only the completed root has been walked")
                XCTAssertEqual(progress?.indexedItems, 2)
            }
        }, afterUpsert: { token in
            if token.rootPath == first.path {
                let progress = await tracker.snapshot()
                XCTAssertEqual(progress?.discoveredItems, 2, "count only the root and its current child")
            }
        })
        let indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [
                FileSearchBackgroundRoot(url: first, scope: .files),
                FileSearchBackgroundRoot(url: second, scope: .files)
            ]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: indexingTestConfiguration,
            initialIndexProgress: tracker
        )
        let result = await indexer.run(mode: .full)
        XCTAssertEqual(result, .completed(mode: .full, roots: 2, items: 12))
        let finished = await tracker.snapshot()
        XCTAssertNil(finished)
        let added = await FileSearchService(store: store).currentSnapshot(for: .init(query: "added.txt"))
        XCTAssertEqual(added.results.count, 1)
    }

    func testSearchPanelOpenStillDefersIndexForCapture() async throws {
        let context = makeContext()
        let gate = FileSearchActivityGate(requiredIdleDuration: 0)
        await gate.setActivity(true, blocker: .searchPanel)
        await gate.setActivity(true, blocker: .capture)
        let indexer = FileSearchBackgroundIndexer(
            sink: FileSearchIndexStore(databaseURL: context.databaseURL),
            rootProvider: { _ in
                XCTFail("must not acquire roots while capture is active")
                return FileSearchBackgroundRootLease(roots: [])
            },
            activityGate: gate,
            configuration: indexingTestConfiguration,
            initialIndexProgress: FileSearchInitialIndexProgressTracker()
        )
        let result = await indexer.run(mode: .full, resourceProfile: .fast)
        XCTAssertEqual(result, .deferred)
    }

    private var indexingTestConfiguration: FileSearchBackgroundIndexerConfiguration {
        FileSearchBackgroundIndexerConfiguration(
            maximumIndexedItems: 1_000,
            initialMaximumEntriesPerSecond: 10_000,
            userIdleDuration: 0,
            maximumActivityPause: 1
        )
    }

    func testBackgroundCancellationAbortsStagingAndNeverCommits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-BackgroundCancel-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("cancel".utf8).write(to: root.appendingPathComponent("cancel.txt"))

        let sink = CancellingBackgroundIndexSink()
        let releaseRecorder = FileSearchLeaseReleaseRecorder()
        let indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(
                    roots: [FileSearchBackgroundRoot(url: root, scope: .files)],
                    release: { await releaseRecorder.recordRelease() }
                )
            },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            )
        )

        let result = await indexer.run(mode: .full)
        XCTAssertEqual(result, .deferred)
        let counts = await sink.counts()
        XCTAssertEqual(counts.begin, 1)
        XCTAssertEqual(counts.abort, 1)
        XCTAssertEqual(counts.commit, 0)
        let releaseCount = await releaseRecorder.releaseCount()
        XCTAssertEqual(releaseCount, 1)
    }

    func testCPUBudgetPolicyClampsBelowOnePercentAndUsesMicroBatches() async {
        let configuration = FileSearchBackgroundIndexerConfiguration(
            maximumIndexedItems: 1,
            microBatchSize: 100,
            targetCPUFraction: 1,
            userIdleDuration: 0,
            maximumActivityPause: 1,
            dirtyPathLimit: 1
        )
        XCTAssertEqual(configuration.targetCPUFraction, 0.009, accuracy: 0.000_001)
        XCTAssertEqual(configuration.microBatchSize, 32)

        let budget = FileSearchCPUBudget(
            targetFraction: 1,
            microBatchSize: 1,
            windowDuration: 10
        )
        let snapshot = await budget.snapshot()
        let batchSize = await budget.microBatchSize
        XCTAssertEqual(snapshot.targetFraction, 0.009, accuracy: 0.000_001)
        XCTAssertEqual(batchSize, 16)

        let fastBudget = FileSearchCPUBudget(
            targetFraction: 1,
            microBatchSize: 1_000,
            maximumTargetFraction: 0.25,
            maximumMicroBatchSize: 512
        )
        let fastSnapshot = await fastBudget.snapshot()
        let fastBatchSize = await fastBudget.microBatchSize
        XCTAssertEqual(fastSnapshot.targetFraction, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(fastBatchSize, 512)
    }

    func testCPUBudgetNeverCarriesDebtPastCurrentAccountingWindow() {
        XCTAssertEqual(
            FileSearchCPUBudget.requiredThrottleDelay(
                elapsedWall: 1,
                elapsedCPU: 2.48,
                targetFraction: 0.006,
                windowDuration: 60
            ),
            59,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            FileSearchCPUBudget.requiredThrottleDelay(
                elapsedWall: 10,
                elapsedCPU: 0.1,
                targetFraction: 0.05,
                windowDuration: 60
            ),
            0,
            accuracy: 0.000_001
        )
    }

    func testUnrelatedCPUWorkDoesNotCreateIndexingThrottleDebt() async throws {
        let meter = FileSearchCPUWorkMeter()
        let budget = FileSearchCPUBudget(workMeter: meter)
        await budget.reset()
        let deadline = ProcessInfo.processInfo.systemUptime + 0.03
        while ProcessInfo.processInfo.systemUptime < deadline {}
        let start = ProcessInfo.processInfo.systemUptime
        try await budget.throttleAfterBatch()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5)
        let snapshot = await budget.snapshot()
        XCTAssertEqual(meter.totalCPUTime, 0)
        XCTAssertEqual(snapshot.measuredFraction, 0)
    }

    func testCPUWorkMeterRecordsOnlySynchronousMeasuredWorkIncludingThrows() {
        let meter = FileSearchCPUWorkMeter()
        enum FixtureError: Error { case expected }
        XCTAssertThrowsError(try meter.measure {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.01
            while ProcessInfo.processInfo.systemUptime < deadline {}
            throw FixtureError.expected
        })
        let measured = meter.totalCPUTime
        XCTAssertGreaterThan(measured, 0)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.01
        while ProcessInfo.processInfo.systemUptime < deadline {}
        XCTAssertEqual(meter.totalCPUTime, measured)
    }

    func testIndexingTaskLocalMeterFollowsSQLiteActorWithoutChargingOtherWrites() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let meter = FileSearchCPUWorkMeter()
        let root = context.directory.appendingPathComponent("Metered")
        let fixture = item(path: root.appendingPathComponent("文稿.txt").path, name: "文稿.txt", kind: .file)
        try await FileSearchCPUWork.$meter.withValue(meter) {
            let generation = try await store.beginRootGeneration(rootURL: root)
            try await store.upsert([fixture], in: generation)
            try await store.commitRootGeneration(generation)
        }
        let measured = meter.totalCPUTime
        XCTAssertGreaterThan(measured, 0)
        try await store.markDirty(root)
        XCTAssertEqual(meter.totalCPUTime, measured)
        XCTAssertNil(FileSearchCPUWork.meter)
    }

    func testIncompleteRootIsDetectedEvenAfterAnotherRootCommits() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let first = context.directory.appendingPathComponent("First")
        let pending = context.directory.appendingPathComponent("Pending")
        let token = try await store.beginRootGeneration(rootURL: first)
        try await store.commitRootGeneration(token)
        let complete = try await store.hasUnindexedRoots([first])
        let incomplete = try await store.hasUnindexedRoots([first, pending])
        XCTAssertFalse(complete)
        XCTAssertTrue(incomplete)
        let staging = try await store.beginRootGeneration(rootURL: pending)
        let stillIncomplete = try await store.hasUnindexedRoots([pending])
        XCTAssertTrue(stillIncomplete)
        try await store.commitRootGeneration(staging)
        let finished = try await store.hasUnindexedRoots([first, pending])
        XCTAssertFalse(finished)
    }

    func testGenerationCleanupContributesToIndexingCPUWork() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory.appendingPathComponent("Cleanup")
        let fixture = item(path: root.appendingPathComponent("old.txt").path, name: "old.txt", kind: .file)
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([fixture], in: old)
        try await store.commitRootGeneration(old)
        let current = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(current)
        let obsoleteMeter = FileSearchCPUWorkMeter()
        let deleted = try await FileSearchCPUWork.$meter.withValue(obsoleteMeter) {
            try await store.purgeObsoleteEntries(for: current, limit: 256)
        }
        XCTAssertEqual(deleted, 1)
        XCTAssertGreaterThan(obsoleteMeter.totalCPUTime, 0)

        let abandoned = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([fixture], in: abandoned)
        try await store.abortRootGeneration(abandoned)
        let orphanMeter = FileSearchCPUWorkMeter()
        let orphaned = try await FileSearchCPUWork.$meter.withValue(orphanMeter) {
            try await store.purgeOrphanedEntries(limit: 256)
        }
        XCTAssertEqual(orphaned, 1)
        XCTAssertGreaterThan(orphanMeter.totalCPUTime, 0)
    }

    func testIncrementalPassUsesFastBatchesForUnfinishedRoot() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let complete = context.directory.appendingPathComponent("Complete")
        let pending = context.directory.appendingPathComponent("Pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        for number in 0..<64 {
            try Data().write(to: pending.appendingPathComponent("item-\(number).txt"))
        }
        let committed = try await store.beginRootGeneration(rootURL: complete)
        try await store.commitRootGeneration(committed)
        let sink = ObservingBackgroundIndexSink(store: store)
        let indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: [.init(url: pending, scope: .files)]) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: .standard,
            initialIndexProgress: FileSearchInitialIndexProgressTracker()
        )
        let result = await indexer.run(mode: .incremental)
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 65))
        let sizes = await sink.upsertBatchSizes()
        XCTAssertGreaterThan(sizes.max() ?? 0, 32)
    }

    func testDirtyRootRecoveryUsesBoundedBatchesForCommittedIndex() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for number in 0..<64 { try Data().write(to: root.appendingPathComponent("fixture-\(number).txt")) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(token)
        try await store.markDirty(root)
        let sink = ObservingBackgroundIndexSink(store: store)
        let indexer = FileSearchBackgroundIndexer(sink: sink, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0))
        let result = await indexer.run(mode: .incremental)
        XCTAssertEqual(result, .completed(mode: .incremental, roots: 1, items: 65))
        let batches = await sink.upsertBatchSizes()
        XCTAssertGreaterThan(batches.max() ?? 0, FileSearchBackgroundIndexerConfiguration.standard.microBatchSize)
        await store.close()
    }

    func testCPUWorkMeterDoesNotChargeThreadSleepAsCPU() {
        let meter = FileSearchCPUWorkMeter()
        meter.measure { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertLessThan(meter.totalCPUTime, 0.015)
    }

    func testProgressPresentationIgnoresSubsecondETAChangesButNotCounts() {
        func snapshot(_ remaining: TimeInterval, count: Int = 40) -> FileSearchInitialIndexProgressSnapshot {
            .init(phase: .indexingFiles, completedRoots: 1, totalRoots: 3,
                  indexedApplications: 0, estimatedRemaining: remaining,
                  discoveredItems: 100, indexedItems: count)
        }
        XCTAssertTrue(snapshot(28.9).hasSamePresentation(as: snapshot(28.1)))
        XCTAssertFalse(snapshot(28.9).hasSamePresentation(as: snapshot(27.9)))
        XCTAssertFalse(snapshot(28.9).hasSamePresentation(as: snapshot(28.9, count: 41)))
    }

    func testCommitPreservesDirtyWriteRecordedAfterGenerationBegan() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent("Authorized", isDirectory: true)
        let dirtyFile = root.appendingPathComponent("arrived-during-scan.txt")
        let generation = try await context.service.beginRootGeneration(rootURL: root)
        try await Task<Never, Never>.sleep(nanoseconds: 20_000_000)
        try await context.service.markDirty(dirtyFile)
        try await context.service.commitRootGeneration(generation)

        let dirtyPaths = try await context.service.dirtyPaths()
        XCTAssertEqual(dirtyPaths, [dirtyFile])
    }

    func testRootReconciliationQueuesNewRootAndImmediatelyHidesRemovedRoot() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let service = FileSearchService(store: store)
        let oldRoot = URL(fileURLWithPath: "/old-authorized", isDirectory: true)
        let newRoot = URL(fileURLWithPath: "/new-authorized", isDirectory: true)
        let generation = try await service.beginRootGeneration(rootURL: oldRoot)
        try await service.upsert(
            items: [item(
                path: "/old-authorized/visible.txt",
                name: "visible",
                kind: .file
            )],
            generation: generation
        )
        try await service.commitRootGeneration(generation)

        try await store.reconcileRoots(retaining: [oldRoot, newRoot])
        let dirtyPathsAfterAddingRoot = try await store.dirtyPaths()
        XCTAssertTrue(dirtyPathsAfterAddingRoot.map(\.standardizedFileURL.path).contains(
            newRoot.standardizedFileURL.path
        ))
        try await store.reconcileRoots(retaining: [newRoot])

        let snapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "visible")
        )
        XCTAssertTrue(snapshot.results.isEmpty)
        let remainingDirtyPaths = try await store.dirtyPaths()
        XCTAssertEqual(
            remainingDirtyPaths.map(\.standardizedFileURL.path),
            [newRoot.standardizedFileURL.path]
        )
    }

    func testIncrementalRunRefreshesOneCleanRootWithoutDirtyMarker() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let root = context.directory.appendingPathComponent(
            "CleanAuthorized",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        try Data("external".utf8).write(
            to: root.appendingPathComponent("finder-created.txt")
        )

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let defaultsSuite = "PEEK-CleanRootRotation-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: defaultsSuite) else {
            return XCTFail("unable to create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(roots: [
                    FileSearchBackgroundRoot(url: root, scope: .files)
                ])
            },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            ),
            defaultsStore: FileSearchIndexDefaultsStore(defaults: defaults)
        )

        let dirtyPathsBeforeRun = try await store.dirtyPaths()
        XCTAssertEqual(dirtyPathsBeforeRun, [])
        let result = await indexer.run(mode: .incremental)
        guard case let .completed(mode, roots, _) = result else {
            return XCTFail("expected clean-root incremental refresh, got \(result)")
        }
        XCTAssertEqual(mode, .incremental)
        XCTAssertEqual(roots, 1)

        let service = FileSearchService(store: store)
        let snapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "finder-created")
        )
        XCTAssertEqual(snapshot.results.first?.item.displayName, "finder-created.txt")
    }

    func testIncrementalRunDoesNotClearLimitWithoutRefreshingEveryRoot() async throws {
        let context = makeContext()
        defer { try? FileManager.default.removeItem(at: context.directory) }
        let roots = ["RootA", "RootB"].map {
            context.directory.appendingPathComponent($0, isDirectory: true)
        }
        for root in roots {
            try FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: true
            )
            try Data(root.lastPathComponent.utf8).write(
                to: root.appendingPathComponent("item.txt")
            )
            let generation = try await context.service.beginRootGeneration(rootURL: root)
            try await context.service.upsert(
                items: [item(
                    path: root.appendingPathComponent("old.txt").path,
                    name: "old.txt",
                    kind: .file
                )],
                generation: generation
            )
            try await context.service.commitRootGeneration(generation)
        }

        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        try await store.setGlobalLimitReached(true)
        let indexer = FileSearchBackgroundIndexer(
            sink: store,
            rootProvider: { _ in
                FileSearchBackgroundRootLease(roots: roots.map {
                    FileSearchBackgroundRoot(url: $0, scope: .files)
                })
            },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            )
        )

        let result = await indexer.run(mode: .incremental)
        XCTAssertEqual(result, .noChanges, "An unchanged completed root must not be walked on every periodic tick")
        let metadata = try await context.service.indexMetadata()
        XCTAssertEqual(metadata.phase, .limited)
    }

    func testBackgroundCleanupDrainsEveryInvisibleBatchBeforeIndexing() async {
        let sink = MultiBatchCleanupSink(remainingBatches: 12)
        let indexer = FileSearchBackgroundIndexer(
            sink: sink,
            rootProvider: { _ in FileSearchBackgroundRootLease(roots: []) },
            activityGate: FileSearchActivityGate(requiredIdleDuration: 0),
            configuration: FileSearchBackgroundIndexerConfiguration(
                maximumIndexedItems: 1_000,
                microBatchSize: 16,
                targetCPUFraction: 0.009,
                userIdleDuration: 0,
                maximumActivityPause: 1,
                dirtyPathLimit: 10
            )
        )

        let result = await indexer.run(mode: .incremental)
        XCTAssertEqual(result, .noChanges)
        let cleanupCalls = await sink.orphanCleanupCallCount()
        XCTAssertEqual(cleanupCalls, 13)
        let maximumCleanupLimit = await sink.maximumRequestedCleanupLimit()
        XCTAssertEqual(maximumCleanupLimit, 256)
    }

    func testSearchPanelPreferencesUseDefaultsAndClampStoredLimit() throws {
        let suiteName = "PEEK-SearchPreferencesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = SearchPanelPreferences.current(defaults: defaults)
        XCTAssertEqual(initial.defaultCategory, .all)
        XCTAssertEqual(initial.resultLimit, 80)
        XCTAssertTrue(initial.showsPreview)
        XCTAssertEqual(initial.screen, .mouse)
        XCTAssertEqual(initial.position, .centered)

        defaults.set(
            SearchPanelCategory.applications.rawValue,
            forKey: PEEKPreferenceKey.searchDefaultCategory
        )
        defaults.set(500, forKey: PEEKPreferenceKey.searchResultLimit)
        defaults.set(true, forKey: PEEKPreferenceKey.searchIncludeHidden)
        defaults.set(false, forKey: PEEKPreferenceKey.searchShowsPreview)
        defaults.set(
            SearchResultDensity.compact.rawValue,
            forKey: PEEKPreferenceKey.searchResultDensity
        )

        let customized = SearchPanelPreferences.current(defaults: defaults)
        XCTAssertEqual(customized.defaultCategory, .all)
        XCTAssertEqual(customized.resultLimit, 200)
        XCTAssertTrue(customized.includesHiddenFiles)
        XCTAssertFalse(customized.showsPreview)
        XCTAssertEqual(customized.density, .compact)
    }

    func testFileSearchExclusionPolicyStartsEmptyAndOnlyMatchesUserPaths() throws {
        let suiteName = "PEEK-ExclusionPolicyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(FileSearchExclusionPolicy.current(defaults: defaults).paths, [])

        let policy = FileSearchExclusionPolicy(
            paths: [" /Users/test/Archive/../Archive ", "relative/path"]
        )

        XCTAssertEqual(policy.paths, ["/Users/test/Archive"])
        XCTAssertTrue(policy.excludes(
            URL(fileURLWithPath: "/Users/test/Archive/report.pdf"),
            isDirectory: false
        ))
        XCTAssertFalse(policy.excludes(
            URL(fileURLWithPath: "/Users/test/Archive-Other"),
            isDirectory: true
        ))
        XCTAssertFalse(policy.excludes(
            URL(fileURLWithPath: "/Users/test/output/readme.md"),
            isDirectory: false
        ))
    }

    @MainActor
    func testApplicationRootDefaultsCanBeRemovedAndRestored() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-ApplicationRoots-\(UUID().uuidString)",
            isDirectory: true
        )
        let firstRoot = directory.appendingPathComponent("Applications-A", isDirectory: true)
        let secondRoot = directory.appendingPathComponent("Applications-B", isDirectory: true)
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let suiteName = "PEEK-ApplicationRootDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = FileSearchApplicationRootStore(
            defaults: defaults,
            pathsKey: "application-roots",
            customStorageKey: "custom-application-roots",
            defaultPaths: [firstRoot.path, secondRoot.path]
        )

        XCTAssertEqual(store.roots.map(\.path), [firstRoot.path, secondRoot.path])
        store.removeRoot(store.roots[0])
        XCTAssertEqual(store.roots.map(\.path), [secondRoot.path])

        let reloaded = FileSearchApplicationRootStore(
            defaults: defaults,
            pathsKey: "application-roots",
            customStorageKey: "custom-application-roots",
            defaultPaths: [firstRoot.path, secondRoot.path]
        )
        XCTAssertEqual(reloaded.roots.map(\.path), [secondRoot.path])
        reloaded.restoreDefaults()
        XCTAssertEqual(reloaded.roots.map(\.path), [firstRoot.path, secondRoot.path])
    }

    @MainActor
    func testDocumentDefaultRootsCanBeRemovedAndRestoredWithoutGrantingAccess() throws {
        let suiteName = "PEEK-DocumentRootDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configured = [
            FileSearchDocumentDefaultRoot(title: "文稿", path: "/Users/test/Documents"),
            FileSearchDocumentDefaultRoot(title: "桌面", path: "/Users/test/Desktop"),
            FileSearchDocumentDefaultRoot(title: "下载", path: "/Users/test/Downloads")
        ]
        let store = FileSearchDocumentDefaultRootStore(
            defaults: defaults,
            pathsKey: "document-default-roots",
            defaultRoots: configured
        )

        XCTAssertEqual(store.roots.map(\.title), ["文稿", "桌面", "下载"])
        store.removeRoot(path: "/Users/test/Desktop")
        XCTAssertEqual(store.roots.map(\.title), ["文稿", "下载"])

        let reloaded = FileSearchDocumentDefaultRootStore(
            defaults: defaults,
            pathsKey: "document-default-roots",
            defaultRoots: configured
        )
        XCTAssertEqual(reloaded.roots.map(\.title), ["文稿", "下载"])
        reloaded.restoreDefaults()
        XCTAssertEqual(reloaded.roots.map(\.title), ["文稿", "桌面", "下载"])
    }

    func testAccountHomeResolverRemovesPEEKSandboxContainerSuffix() {
        let containerHome = "/Users/test/Library/Containers/com.shawnshoper.peek/Data"
        let resolved = FileSearchAccountHome.resolve(
            sandboxHomePath: containerHome,
            directoryServicePath: containerHome
        )

        XCTAssertEqual(resolved.path, "/Users/test")
    }

    @MainActor
    func testLegacySandboxDocumentDefaultsMigrateWithoutCatchAllHome() throws {
        let suiteName = "PEEK-DocumentRootMigration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "document-default-roots"
        let legacy = "/Users/test/Library/Containers/com.shawnshoper.peek/Data"
        defaults.set([
            legacy + "/Documents",
            legacy + "/Desktop",
            legacy + "/Downloads",
            legacy
        ], forKey: key)
        let configured = [
            FileSearchDocumentDefaultRoot(title: "文稿", path: "/Users/test/Documents"),
            FileSearchDocumentDefaultRoot(title: "桌面", path: "/Users/test/Desktop"),
            FileSearchDocumentDefaultRoot(title: "下载", path: "/Users/test/Downloads")
        ]

        let store = FileSearchDocumentDefaultRootStore(
            defaults: defaults,
            pathsKey: key,
            defaultRoots: configured
        )

        XCTAssertEqual(store.roots, configured)
        XCTAssertEqual(
            defaults.stringArray(forKey: key),
            configured.map(\.path)
        )
        XCTAssertFalse(store.roots.contains { $0.title == "用户目录" })
    }

    func testExactDefaultAuthorizationUsesCanonicalPathToAvoidLocalizedDuplicate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-DefaultRootAlias-\(UUID().uuidString)",
            isDirectory: true
        )
        let target = directory.appendingPathComponent("Documents", isDirectory: true)
        let alias = directory.appendingPathComponent("文稿", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: target,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let defaultRoot = FileSearchDocumentDefaultRoot(
            title: "文稿",
            path: alias.path
        )
        let authorized = FileSearchAuthorizedRoot(
            id: UUID(),
            url: target,
            displayName: "Documents",
            lastKnownPath: target.path,
            status: .authorized
        )

        XCTAssertEqual(
            FileSearchDocumentRootAuthorization.exactRoot(
                for: defaultRoot,
                in: [authorized]
            )?.id,
            authorized.id
        )
    }

    func testUserHomeAuthorizationCoversEveryDefaultDocumentRootWithoutRemovingDefaults() {
        let configured = [
            FileSearchDocumentDefaultRoot(title: "文稿", path: "/Users/test/Documents"),
            FileSearchDocumentDefaultRoot(title: "桌面", path: "/Users/test/Desktop"),
            FileSearchDocumentDefaultRoot(title: "下载", path: "/Users/test/Downloads")
        ]
        let homeAuthorization = FileSearchAuthorizedRoot(
            id: UUID(),
            url: URL(fileURLWithPath: "/Users/test", isDirectory: true),
            displayName: "test",
            lastKnownPath: "/Users/test",
            status: .authorized
        )

        let missing = FileSearchDocumentRootAuthorization.missingRoots(
            from: configured,
            authorizedRoots: [homeAuthorization]
        )

        XCTAssertTrue(missing.isEmpty)
        XCTAssertEqual(configured.map(\.title), ["文稿", "桌面", "下载"])
        for root in configured {
            XCTAssertEqual(
                FileSearchDocumentRootAuthorization.coveringAuthorizedRoot(
                    for: root,
                    in: [homeAuthorization]
                )?.id,
                homeAuthorization.id
            )
        }
        XCTAssertNil(
            FileSearchDocumentRootAuthorization.exactRoot(
                for: configured[0],
                in: [homeAuthorization]
            )
        )
    }

    func testHomeAuthorizationPlansHighValueChildrenBeforeCatchAllRoot() {
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)

        let planned = FileSearchIndexRuntime.plannedFileRoots(
            authorizedRootURLs: [home],
            preferredRootURLs: [desktop, documents, downloads, home]
        )

        XCTAssertEqual(
            planned.map(\.url.path),
            [desktop.path, documents.path, downloads.path, home.path]
        )
        XCTAssertEqual(planned.map(\.priority), [0, 1, 2, 3])
        XCTAssertTrue(planned.allSatisfy { $0.scope == .files })
    }

    @MainActor
    func testRuntimeUsesCanonicalHighValueFoldersEvenWhenVisibleDefaultsWereReduced() throws {
        let suiteName = "PEEK-PriorityRootsIgnoreVisibleDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        let configured = [
            FileSearchDocumentDefaultRoot(
                title: "桌面",
                path: home.appendingPathComponent("Desktop").path
            ),
            FileSearchDocumentDefaultRoot(title: "用户目录", path: home.path)
        ]
        let visibleStore = FileSearchDocumentDefaultRootStore(
            defaults: defaults,
            pathsKey: "visible-defaults",
            defaultRoots: configured
        )
        visibleStore.removeRoot(path: configured[0].path)
        XCTAssertEqual(visibleStore.roots.map(\.title), ["用户目录"])

        let planned = FileSearchIndexRuntime.plannedFileRoots(
            authorizedRootURLs: [home],
            preferredRootURLs: configured.map(\.url)
        )
        XCTAssertEqual(
            planned.map(\.url.path),
            ["/Users/test/Desktop", "/Users/test"]
        )
    }

    func testBackgroundRootOrderKeepsApplicationsThenPriorityFoldersThenHome() {
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        let roots = [
            FileSearchBackgroundRoot(url: home, scope: .files, priority: 1_000),
            FileSearchBackgroundRoot(
                url: home.appendingPathComponent("Documents", isDirectory: true),
                scope: .files,
                priority: 1
            ),
            FileSearchBackgroundRoot(
                url: URL(fileURLWithPath: "/Applications", isDirectory: true),
                scope: .applications
            ),
            FileSearchBackgroundRoot(
                url: home.appendingPathComponent("Desktop", isDirectory: true),
                scope: .files,
                priority: 0
            )
        ]

        XCTAssertEqual(
            FileSearchBackgroundIndexer<FileSearchIndexStore>
                .orderedDistinctRoots(roots)
                .map(\.url.path),
            [
                "/Applications",
                "/Users/test/Desktop",
                "/Users/test/Documents",
                "/Users/test"
            ]
        )
    }

    func testFirstLaunchAuthorizationPromptIsRecordedOnlyOnce() throws {
        let suiteName = "PEEK-FirstLaunchAuthorization-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(FileSearchFirstLaunchAuthorizationPromptPolicy.shouldPresent(
            missingRootCount: 3,
            defaults: defaults
        ))
        XCTAssertFalse(FileSearchFirstLaunchAuthorizationPromptPolicy.shouldPresent(
            missingRootCount: 3,
            defaults: defaults
        ))
        XCTAssertTrue(defaults.bool(
            forKey: PEEKPreferenceKey.didPresentDocumentAuthorization
        ))
    }

    func testFirstLaunchAuthorizationPromptIsSilentlyCompletedWhenNothingIsMissing() throws {
        let suiteName = "PEEK-FirstLaunchAuthorizationComplete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(FileSearchFirstLaunchAuthorizationPromptPolicy.shouldPresent(
            missingRootCount: 0,
            defaults: defaults
        ))
        XCTAssertFalse(FileSearchFirstLaunchAuthorizationPromptPolicy.shouldPresent(
            missingRootCount: 2,
            defaults: defaults
        ))
    }

    func testLegacyV2IndexIsHiddenAndQueuedForBackgroundRebuild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-LegacyV2-\(UUID().uuidString)",
            isDirectory: true
        )
        let databaseURL = directory.appendingPathComponent("SearchIndex.sqlite3")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try createLegacyV2Index(at: databaseURL)

        let store = FileSearchIndexStore(databaseURL: databaseURL)
        let service = FileSearchService(store: store)
        let snapshot = await service.currentSnapshot(
            for: FileSearchRequest(query: "legacy-visible")
        )
        let metadata = try await service.indexMetadata()
        let dirtyPaths = try await service.dirtyPaths()

        XCTAssertTrue(snapshot.results.isEmpty)
        XCTAssertEqual(metadata.committedRootCount, 0)
        XCTAssertEqual(metadata.phase, .idle)
        XCTAssertEqual(
            dirtyPaths.map(\.standardizedFileURL.path),
            ["/legacy-authorized"]
        )
        XCTAssertEqual(try userVersion(at: databaseURL), 9)
    }

    func testV8MigrationKeepsSearchableAliasesAndSkipsEmptyKeys() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert([
            item(path: root.path + "/Math.app", name: "计算器", kind: .application, searchAliases: ["Calculator"]),
            item(path: root.path + "/plain", name: "plain", kind: .file)
        ], in: token)
        try await store.commitRootGeneration(token)
        await store.close()
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &writer), SQLITE_OK)
        let legacy = """
            DROP TABLE scan_retained;
            ALTER TABLE dirty_paths DROP COLUMN retry_after;
            ALTER TABLE dirty_paths DROP COLUMN failures;
            DROP INDEX entries_aliases;
            CREATE INDEX entries_aliases ON entries(kind, normalized_aliases);
            PRAGMA user_version = 8;
            """
        XCTAssertEqual(sqlite3_exec(writer, legacy, nil, nil, nil), SQLITE_OK)
        sqlite3_close(writer)
        let migrated = FileSearchIndexStore(databaseURL: context.databaseURL)
        let aliases = try await migrated.query(.init(query: "c"))
        XCTAssertEqual(aliases.results.first?.item.displayName, "计算器")
        let count = try await migrated.committedItemCount()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try userVersion(at: context.databaseURL), 9)
        let partial = "SELECT count(*) FROM sqlite_schema WHERE name LIKE 'entries_alias%' AND sql LIKE '%WHERE%'"
        XCTAssertEqual(try indexScalar(partial, at: context.databaseURL), 4)
        try await migrated.deferRetry(root)
        let delayed = try await migrated.isRetryDelayed(root)
        XCTAssertTrue(delayed)
        await migrated.close()
    }

    func testV4MigrationRebuildsApplicationRootsButKeepsDocumentsQueryable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-LegacyV4Aliases-\(UUID().uuidString)",
            isDirectory: true
        )
        let databaseURL = directory.appendingPathComponent("SearchIndex.sqlite3")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try createLegacyV4Index(at: databaseURL)

        let service = FileSearchService(
            store: FileSearchIndexStore(databaseURL: databaseURL)
        )
        let application = await service.currentSnapshot(
            for: FileSearchRequest(query: "calculator")
        )
        let document = await service.currentSnapshot(
            for: FileSearchRequest(query: "draft")
        )
        let metadata = try await service.indexMetadata()
        let dirtyPaths = try await service.dirtyPaths()

        XCTAssertTrue(application.results.isEmpty)
        XCTAssertEqual(document.results.first?.item.displayName, "draft.txt")
        XCTAssertEqual(metadata.committedRootCount, 1)
        XCTAssertNil(metadata.lastSuccessfulIndexAt)
        XCTAssertEqual(
            dirtyPaths.map(\.standardizedFileURL.path),
            ["/System/Applications"]
        )
        XCTAssertEqual(try userVersion(at: databaseURL), 9)
    }

    private func makeContext() -> (
        directory: URL,
        databaseURL: URL,
        service: FileSearchService
    ) {
        let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-SQLiteIndexTests-\(UUID().uuidString)",
            isDirectory: true
        )
        // Keep files created by individual tests separate from the SQLite files.
        // Existing per-test cleanup may remove the workspace before local variables
        // are released; the database is removed only after its service is closed.
        let directory = fixtureDirectory.appendingPathComponent(
            "Workspace",
            isDirectory: true
        )
        let databaseURL = fixtureDirectory
            .appendingPathComponent("Database", isDirectory: true)
            .appendingPathComponent("SearchIndex.sqlite3")
        let service = FileSearchService(
            store: FileSearchIndexStore(databaseURL: databaseURL)
        )
        addTeardownBlock { [service, fixtureDirectory] in
            await service.shutdown()
            try? FileManager.default.removeItem(at: fixtureDirectory)
        }
        return (
            directory,
            databaseURL,
            service
        )
    }

    private func item(
        path: String,
        name: String,
        kind: FileSearchItemKind,
        searchAliases: [String] = []
    ) -> FileSearchItem {
        FileSearchItem(
            url: URL(fileURLWithPath: path, isDirectory: kind != .file),
            displayName: name,
            kind: kind,
            typeDescription: kind.category.rawValue,
            isHidden: name.hasPrefix("."),
            searchAliases: searchAliases
        )
    }

    private func prepared(
        name: String,
        kind: FileSearchItemKind
    ) -> FileSearchPreparedItem {
        let suffix: String
        switch kind {
        case .application: suffix = ".app"
        case .file: suffix = ".txt"
        case .folder: suffix = ""
        }
        return FileSearchPreparedItem(item: item(
            path: "/tmp/\(name)\(suffix)",
            name: name,
            kind: kind
        ))
    }

    private func journalMode(at databaseURL: URL) throws -> String {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READONLY,
            nil
        ) == SQLITE_OK, let database else {
            throw FileSearchIndexStoreError.unavailable("无法读取测试 SQLite")
        }
        defer { sqlite3_close_v2(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA journal_mode", -1, &statement, nil)
                == SQLITE_OK,
              let statement else {
            throw FileSearchIndexStoreError.unavailable("无法读取 journal_mode")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw FileSearchIndexStoreError.unavailable("journal_mode 为空")
        }
        return String(cString: value)
    }

    private func userVersion(at databaseURL: URL) throws -> Int32 {
        try indexScalar("PRAGMA user_version", at: databaseURL)
    }

    private func indexScalar(_ sql: String, at databaseURL: URL) throws -> Int32 {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READONLY,
            nil
        ) == SQLITE_OK, let database else {
            throw FileSearchIndexStoreError.unavailable("无法读取测试 SQLite")
        }
        defer { sqlite3_close_v2(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil)
                == SQLITE_OK,
              let statement else {
            throw FileSearchIndexStoreError.unavailable("无法读取测试结果 \(sql)")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw FileSearchIndexStoreError.unavailable("查询结果为空 \(sql)")
        }
        return sqlite3_column_int(statement, 0)
    }

    private func seedLargeCommittedIndex(
        at databaseURL: URL,
        itemCount: Int
    ) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let database else {
            throw FileSearchIndexStoreError.unavailable("无法打开大索引测试数据库")
        }
        defer { sqlite3_close_v2(database) }
        let boundedCount = max(1, min(itemCount, 200_000))
        let sql = """
        BEGIN IMMEDIATE;
        INSERT OR REPLACE INTO roots(
            root_path, active_generation, staging_generation, last_success,
            indexed_applications, indexed_files, indexed_folders
        ) VALUES('/cancel-root', 1, NULL, 1, 0, \(boundedCount), 0);
        WITH RECURSIVE sequence(value) AS (
            SELECT 1
            UNION ALL
            SELECT value + 1 FROM sequence WHERE value < \(boundedCount)
        )
        INSERT INTO entries(
            root_path, generation, path, display_name, kind,
            type_description, is_hidden, file_size, created_at,
            modified_at, last_opened_at, application_version,
            normalized_name, normalized_path, compact_pinyin,
            pinyin_initials, word_initials, normalized_aliases,
            compact_alias_pinyin, alias_pinyin_initials, alias_word_initials
        )
        SELECT
            '/cancel-root', 1,
            printf('/cancel-root/document-%06d.txt', value),
            printf('document-%06d.txt', value),
            1, 'file', 0, NULL, NULL, NULL, NULL, NULL,
            printf('document-%06d.txt', value),
            printf('/cancel-root/document-%06d.txt', value),
            printf('document%06d', value), 'd', 'd', '', '', '', ''
        FROM sequence;
        COMMIT;
        """
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorMessage)
            throw FileSearchIndexStoreError.sqlite(message: message, code: result)
        }
    }

    private func createLegacyV2Index(at databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            nil
        ) == SQLITE_OK, let database else {
            throw FileSearchIndexStoreError.unavailable("无法创建旧版测试 SQLite")
        }
        defer { sqlite3_close_v2(database) }
        let sql = """
        CREATE TABLE roots(
            root_path TEXT PRIMARY KEY NOT NULL,
            active_generation INTEGER,
            staging_generation INTEGER,
            last_success REAL,
            skipped_generated INTEGER NOT NULL DEFAULT 0,
            inaccessible INTEGER NOT NULL DEFAULT 0,
            reached_limit INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE entries(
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
            PRIMARY KEY(root_path, generation, path)
        ) WITHOUT ROWID;
        CREATE TABLE dirty_paths(
            path TEXT PRIMARY KEY NOT NULL,
            recorded_at REAL NOT NULL
        );
        INSERT INTO roots(root_path, active_generation, last_success)
        VALUES('/legacy-authorized', 1, 1);
        INSERT INTO entries(
            root_path, generation, path, display_name, kind,
            type_description, is_hidden, normalized_name, normalized_path,
            compact_pinyin, pinyin_initials, word_initials
        ) VALUES(
            '/legacy-authorized', 1, '/legacy-authorized/legacy-visible.txt',
            'legacy-visible.txt', 1, 'file', 0, 'legacy-visible.txt',
            '/legacy-authorized/legacy-visible.txt', '', '', 'lv'
        );
        PRAGMA user_version=2;
        """
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? "无法写入旧版测试 SQLite"
            sqlite3_free(errorMessage)
            throw FileSearchIndexStoreError.unavailable(message)
        }
    }

    private func createLegacyV4Index(at databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            nil
        ) == SQLITE_OK, let database else {
            throw FileSearchIndexStoreError.unavailable("无法创建 v4 测试 SQLite")
        }
        defer { sqlite3_close_v2(database) }
        let sql = """
        CREATE TABLE roots(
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
        );
        CREATE TABLE entries(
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
            PRIMARY KEY(root_path, generation, path)
        ) WITHOUT ROWID;
        CREATE TABLE dirty_paths(
            path TEXT PRIMARY KEY NOT NULL,
            revision INTEGER NOT NULL
        );
        CREATE TABLE index_state(
            key TEXT PRIMARY KEY NOT NULL,
            int_value INTEGER NOT NULL
        );
        INSERT INTO index_state(key, int_value) VALUES('dirty_revision', 0);
        INSERT INTO roots(
            root_path, active_generation, last_success,
            indexed_applications, indexed_files
        ) VALUES
            ('/System/Applications', 1, 1, 1, 0),
            ('/authorized', 1, 1, 0, 1);
        INSERT INTO entries(
            root_path, generation, path, display_name, kind,
            type_description, is_hidden, normalized_name, normalized_path,
            compact_pinyin, pinyin_initials, word_initials
        ) VALUES
            ('/System/Applications', 1,
             '/System/Applications/Calculator.app', 'Calculator', 0,
             'application', 0, 'calculator',
             '/system/applications/calculator.app', 'calculator', 'c', 'c'),
            ('/authorized', 1, '/authorized/draft.txt', 'draft.txt', 1,
             'file', 0, 'draft.txt', '/authorized/draft.txt', '', '', 'd');
        PRAGMA user_version=4;
        """
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? "无法写入 v4 测试 SQLite"
            sqlite3_free(errorMessage)
            throw FileSearchIndexStoreError.unavailable(message)
        }
    }
}

@MainActor
final class SearchPanelLayoutTests: XCTestCase {
    func testCollapsedLowerContentIsExcludedFromAccessibilityAndInteraction() {
        let policy = SearchPanelLowerContentPolicy(expanded: false)

        XCTAssertTrue(policy.accessibilityHidden)
        XCTAssertFalse(policy.allowsHitTesting)
        XCTAssertTrue(policy.isDisabled)
    }

    func testExpandedLowerContentRestoresAccessibilityAndInteraction() {
        let policy = SearchPanelLowerContentPolicy(expanded: true)

        XCTAssertFalse(policy.accessibilityHidden)
        XCTAssertTrue(policy.allowsHitTesting)
        XCTAssertFalse(policy.isDisabled)
    }

    func testNativeChromeUsesOneContinuousRoundedClip() {
        let chrome = SearchPanelChromeView(
            frame: CGRect(x: 0, y: 0, width: 920, height: 680)
        )

        XCTAssertEqual(chrome.material, .popover)
        XCTAssertEqual(chrome.blendingMode, .behindWindow)
        XCTAssertEqual(chrome.state, .active)
        XCTAssertTrue(chrome.wantsLayer)
        XCTAssertEqual(
            chrome.layer?.cornerRadius,
            SearchPanelLayout.cornerRadius
        )
        XCTAssertEqual(chrome.layer?.cornerCurve, .continuous)
        XCTAssertEqual(chrome.layer?.masksToBounds, true)
        XCTAssertEqual(chrome.layer?.borderWidth, 1)
    }

    func testExpandedCanvasRemainsTopAnchoredDuringNativeReveal() {
        for visibleHeight in [58, 100, 300, 680] as [CGFloat] {
            let bounds = CGRect(
                x: 0,
                y: 0,
                width: SearchPanelLayout.width,
                height: visibleHeight
            )
            let canvas = SearchPanelLayout.canvasFrame(
                in: bounds,
                expandedHeight: SearchPanelLayout.expandedHeight
            )

            XCTAssertEqual(canvas.height, SearchPanelLayout.expandedHeight)
            XCTAssertEqual(canvas.maxY, bounds.maxY, accuracy: 0.001)
            XCTAssertEqual(canvas.width, bounds.width)
        }
    }

    func testNativeResizeHonorsReduceMotionAndVisibility() {
        XCTAssertTrue(
            SearchPanelLayout.shouldAnimate(
                requested: true,
                panelVisible: true,
                reduceMotion: false
            )
        )
        XCTAssertFalse(
            SearchPanelLayout.shouldAnimate(
                requested: true,
                panelVisible: true,
                reduceMotion: true
            )
        )
        XCTAssertFalse(
            SearchPanelLayout.shouldAnimate(
                requested: true,
                panelVisible: false,
                reduceMotion: false
            )
        )
    }

    func testNativeAnimationUsesSlowerRevealAndFasterDismissal() {
        XCTAssertEqual(
            SearchPanelLayout.animationDuration(expanded: true),
            0.20,
            accuracy: 0.001
        )
        XCTAssertEqual(
            SearchPanelLayout.animationDuration(expanded: false),
            0.16,
            accuracy: 0.001
        )
        XCTAssertGreaterThan(
            SearchPanelLayout.animationDuration(expanded: true),
            SearchPanelLayout.animationDuration(expanded: false)
        )
    }

    func testRapidExpansionTargetsKeepHeaderTopEdgeStable() {
        var frame = CGRect(
            x: 120,
            y: 722,
            width: SearchPanelLayout.width,
            height: SearchPanelLayout.collapsedHeight
        )
        let originalTopEdge = frame.maxY

        for iteration in 0 ..< 20 {
            frame = SearchPanelLayout.frame(
                from: frame,
                expanded: iteration.isMultiple(of: 2),
                visibleFrame: nil
            )
            XCTAssertEqual(frame.maxY, originalTopEdge, accuracy: 0.001)
        }

        XCTAssertEqual(frame.height, SearchPanelLayout.collapsedHeight)
    }

    func testCenteredCompactFrameKeepsLegacyExpandedHeaderPosition() {
        let visibleFrame = CGRect(x: 0, y: 24, width: 2560, height: 1386)

        let expanded = SearchPanelLayout.centeredFrame(
            expanded: true,
            in: visibleFrame
        )
        let compact = SearchPanelLayout.centeredFrame(
            expanded: false,
            in: visibleFrame
        )

        XCTAssertEqual(compact.maxY, expanded.maxY)
        XCTAssertEqual(compact.minX, expanded.minX)
        XCTAssertEqual(compact.width, expanded.width)
        XCTAssertEqual(compact.height, SearchPanelLayout.collapsedHeight)
    }

    func testIndexProgressExpandsCompactPanelBelowSearchField() {
        let visibleFrame = CGRect(x: 0, y: 24, width: 1440, height: 876)
        let standard = SearchPanelLayout.centeredFrame(
            expanded: false,
            showsIndexProgress: false,
            in: visibleFrame
        )
        let indexing = SearchPanelLayout.centeredFrame(
            expanded: false,
            showsIndexProgress: true,
            in: visibleFrame
        )

        XCTAssertEqual(
            indexing.height,
            SearchPanelLayout.collapsedHeight + SearchPanelLayout.indexProgressHeight
        )
        XCTAssertEqual(indexing.maxY, standard.maxY, accuracy: 0.001)
    }

    func testIndexProgressDoesNotChangeExpandedPanelHeight() {
        let original = CGRect(x: 120, y: 722, width: 920, height: 58)

        let expanded = SearchPanelLayout.frame(
            from: original,
            expanded: true,
            showsIndexProgress: true,
            visibleFrame: nil
        )

        XCTAssertEqual(expanded.height, SearchPanelLayout.expandedHeight)
        XCTAssertEqual(expanded.maxY, original.maxY, accuracy: 0.001)
    }

    func testCenteredFramesRecalculateForCurrentDisplay() {
        let laptop = CGRect(x: 0, y: 24, width: 1440, height: 876)
        let external = CGRect(x: 1440, y: -120, width: 2560, height: 1410)

        let laptopFrame = SearchPanelLayout.centeredFrame(
            expanded: true,
            in: laptop
        )
        let externalFrame = SearchPanelLayout.centeredFrame(
            expanded: true,
            in: external
        )

        XCTAssertEqual(laptopFrame.midX, laptop.midX, accuracy: 0.5)
        XCTAssertEqual(laptopFrame.midY, laptop.midY, accuracy: 0.5)
        XCTAssertEqual(externalFrame.midX, external.midX, accuracy: 0.5)
        XCTAssertEqual(externalFrame.midY, external.midY, accuracy: 0.5)
        XCTAssertNotEqual(laptopFrame.origin, externalFrame.origin)
    }

    func testCenteredExpandedFrameFitsSmallVisibleArea() {
        let visibleFrame = CGRect(x: -1024, y: 0, width: 1024, height: 700)

        let expanded = SearchPanelLayout.centeredFrame(
            expanded: true,
            in: visibleFrame
        )
        let compact = SearchPanelLayout.centeredFrame(
            expanded: false,
            in: visibleFrame
        )

        XCTAssertGreaterThanOrEqual(expanded.minX, visibleFrame.minX)
        XCTAssertLessThanOrEqual(expanded.maxX, visibleFrame.maxX)
        XCTAssertGreaterThanOrEqual(expanded.minY, visibleFrame.minY)
        XCTAssertLessThanOrEqual(expanded.maxY, visibleFrame.maxY)
        XCTAssertEqual(compact.maxY, expanded.maxY)
    }

    func testCollapsePreservesTopEdge() {
        let original = CGRect(x: 120, y: 100, width: 920, height: 680)

        let collapsed = SearchPanelLayout.frame(
            from: original,
            expanded: false,
            visibleFrame: nil
        )

        XCTAssertEqual(collapsed.height, SearchPanelLayout.collapsedHeight)
        XCTAssertEqual(collapsed.maxY, original.maxY)
        XCTAssertEqual(collapsed.minX, original.minX)
    }

    func testExpandPreservesCollapsedTopEdge() {
        let collapsed = CGRect(
            x: 120,
            y: 722,
            width: 920,
            height: SearchPanelLayout.collapsedHeight
        )

        let expanded = SearchPanelLayout.frame(
            from: collapsed,
            expanded: true,
            visibleFrame: nil
        )

        XCTAssertEqual(expanded.height, SearchPanelLayout.expandedHeight)
        XCTAssertEqual(expanded.maxY, collapsed.maxY)
    }

    func testExpansionStaysInsideVisibleScreen() {
        let visibleFrame = CGRect(x: 0, y: 24, width: 1440, height: 876)
        let collapsed = CGRect(
            x: 260,
            y: 40,
            width: 920,
            height: SearchPanelLayout.collapsedHeight
        )

        let expanded = SearchPanelLayout.frame(
            from: collapsed,
            expanded: true,
            visibleFrame: visibleFrame
        )

        XCTAssertGreaterThanOrEqual(expanded.minY, visibleFrame.minY)
        XCTAssertLessThanOrEqual(expanded.maxY, visibleFrame.maxY)
    }
}

@MainActor
final class SearchPanelViewModelTests: XCTestCase {
    func testPartialSearchStateIsIndependentOfIndexReadinessAndResetsForNextQuery() async throws {
        let provider = AnySearchPanelProvider { query, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(
                    items: [], statusMessage: "ready", isQueryPartial: query == "partial"
                ))
                continuation.finish()
            }
        }
        let model = SearchPanelViewModel(provider: provider)
        defer { model.shutdown() }
        model.activateForPanel(initialQuery: "partial")
        try await waitUntil { model.isQueryPartial && !model.isSearching }
        XCTAssertEqual(model.indexStatusMessage, "ready")

        model.query = "complete"
        XCTAssertFalse(model.isQueryPartial)
        try await waitUntil { !model.isSearching }
        XCTAssertFalse(model.isQueryPartial)
        XCTAssertEqual(model.indexStatusMessage, "ready")
    }

    func testQuickOpenWaitsForCurrentQueryAndDiscardsSupersededShortcuts() async throws {
        let calculator = panelItem(path: "/Applications/Calculator.app", name: "Calculator", category: .applications)
        let calendar = panelItem(path: "/Applications/Calendar.app", name: "Calendar", category: .applications)
        let provider = AnySearchPanelProvider { query, _, _ in
            AsyncThrowingStream { stream in
                let items = query == "Calendar" ? [calendar, calculator] : [calculator]
                stream.yield(.init(items: items))
                stream.finish()
            }
        }
        let handler = SearchPanelRecordingActionHandler()
        let model = SearchPanelViewModel(provider: provider, actionHandler: handler)
        defer { model.shutdown() }
        model.activateForPanel(initialQuery: "Calculator")
        try await waitUntil { model.selectedItemID == calculator.id }
        model.query = "Calendar"
        model.openSelection()
        XCTAssertNil(model.selectedItem)
        XCTAssertTrue(handler.performedItemIDs.isEmpty)
        try await waitUntil { handler.performedItemIDs == [calendar.id] }

        model.query = "Intermediate"
        model.openSelection()
        model.query = "Calendar"
        try await waitUntil { !model.isSearching }
        XCTAssertEqual(handler.performedItemIDs, [calendar.id])

        model.query = "Calculator"
        model.query = "Calendar"
        model.openResult(at: 1)
        try await waitUntil { handler.performedItemIDs == [calendar.id, calculator.id] }
    }

    func testShowingPreviewLoadsTheCurrentSelectionWithoutReselecting() async throws {
        let key = PEEKPreferenceKey.searchShowsPreview
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let item = panelItem(path: "/Applications/Calendar.app", name: "Calendar", category: .applications)
        let model = SearchPanelViewModel(provider: AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { stream in
                stream.yield(.init(items: [item]))
                stream.finish()
            }
        })
        defer { model.shutdown() }
        model.start()
        try await waitUntil { model.selectedItemID == item.id }
        XCTAssertEqual(model.previewKind, .loading)
        UserDefaults.standard.set(true, forKey: key)
        model.loadPreview()
        try await waitUntil { model.previewKind != .loading }
        XCTAssertEqual(model.selectedItemID, item.id)
    }

    func testInstalledApplicationPrecedesBuiltInToolsAndToolsHideInvalidActions() async throws {
        let application = panelItem(path: "/Applications/PEEK.app", name: "PEEK", category: .applications)
        let tool = try XCTUnwrap(PEEKTranslateSearchRegistration.item(matching: "翻译", category: .all))
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.init(items: [tool, application]))
                continuation.finish()
            }
        }
        let model = SearchPanelViewModel(provider: provider, actionHandler: SearchPanelTestActionHandler())
        defer { model.shutdown() }
        model.start()
        try await waitUntil { !model.isSearching && model.results.count == 2 }
        XCTAssertEqual(model.orderedResults.map(\.id), [application.id, tool.id])
        XCTAssertEqual(model.selectedItemID, application.id)
        model.moveSelection(by: 1)
        XCTAssertEqual(model.visibleActions, [.open])
        XCTAssertNil(model.unavailableActionMessage)

        var recordedUses = 0
        model.onSuccessfulResultAction = { recordedUses += 1 }
        model.openResult(at: 1)
        try await waitUntil { model.feedbackMessage == "ok" }
        XCTAssertEqual(recordedUses, 0, "Opening an internal tool must leave counting to its actual action")
    }

    func testIndexStatusStaysVisibleThroughCountingWaitingAndFailureUntilFinished() async throws {
        let tracker = FileSearchInitialIndexProgressTracker()
        let model = SearchPanelViewModel(
            provider: AnySearchPanelProvider { _, _, _ in
                AsyncThrowingStream { $0.finish() }
            },
            initialIndexProgressProvider: tracker,
            initialIndexProgressPollingIntervalNanoseconds: 10_000_000
        )
        defer { model.shutdown() }

        await tracker.schedule(applicationRootCount: 2, delay: 1)
        model.start()
        try await waitUntil { model.initialIndexProgress?.phase == .scheduled }

        await tracker.beginCounting(rootCount: 2)
        await tracker.recordDiscovered(100)
        try await waitUntil { model.initialIndexProgress?.discoveredItems == 100 }
        XCTAssertEqual(model.initialIndexProgress?.progressBarValue, 0)

        await tracker.waitToRetry()
        try await waitUntil { model.initialIndexProgress?.phase == .waitingToRetry }
        XCTAssertEqual(model.initialIndexProgress?.progressBarValue, 0)

        await tracker.fail("Permission denied")
        try await waitUntil { model.initialIndexProgress?.phase == .failed }
        XCTAssertEqual(model.initialIndexProgress?.localizedStatusMessage, "Permission denied")

        await tracker.beginIndexing(rootCount: 2, totalItemCount: 100, phase: .indexingFiles)
        await tracker.recordEncountered(60)
        await tracker.recordIndexed(60)
        try await waitUntil { model.initialIndexProgress?.progressBarValue == 0.6 }

        await tracker.recordEncountered(20, newlyDiscovered: 20)
        try await waitUntil { model.initialIndexProgress?.progressBarValue == 0.5 }
        XCTAssertEqual(model.initialIndexProgress?.discoveredItems, 120)

        await tracker.finish()
        try await waitUntil { model.initialIndexProgress == nil }
    }

    func testProgressPollingDoesNotRepublishUnchangedPresentation() async throws {
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { $0.finish() }
        }
        let progress = FileSearchInitialIndexProgressSnapshot(
            phase: .indexingFiles, completedRoots: 0, totalRoots: 1,
            indexedApplications: 0, estimatedRemaining: 10,
            discoveredItems: 100, indexedItems: 20
        )
        let progressProvider = SearchPanelInitialIndexProgressStub(progress)
        let model = SearchPanelViewModel(
            provider: provider, initialIndexProgressProvider: progressProvider,
            initialIndexProgressPollingIntervalNanoseconds: 10_000_000
        )
        var publications = 0
        let subscription = model.$initialIndexProgress.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel(); model.shutdown() }
        model.start()
        try await waitUntil { model.initialIndexProgress != nil }
        try await Task<Never, Never>.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(publications, 1)
        await progressProvider.setSnapshot(nil)
        try await waitUntil { model.initialIndexProgress == nil }
        XCTAssertEqual(publications, 2)
    }

    func testInitialIndexProgressAppearsWhileActiveAndHidesAfterCompletion() async throws {
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(items: []))
                continuation.finish()
            }
        }
        let progress = FileSearchInitialIndexProgressSnapshot(
            phase: .indexingApplications,
            completedRoots: 1,
            totalRoots: 4,
            indexedApplications: 12,
            estimatedRemaining: 3,
            discoveredItems: 40,
            indexedItems: 12,
            currentRootName: "Applications"
        )
        let progressProvider = SearchPanelInitialIndexProgressStub(progress)
        let viewModel = SearchPanelViewModel(
            provider: provider,
            initialIndexProgressProvider: progressProvider,
            initialIndexProgressPollingIntervalNanoseconds: 10_000_000
        )
        defer { viewModel.shutdown() }

        viewModel.start()
        try await waitUntil { viewModel.initialIndexProgress == progress }

        await progressProvider.setSnapshot(nil)
        try await waitUntil { viewModel.initialIndexProgress == nil }

        await progressProvider.setSnapshot(progress)
        try await waitUntil { viewModel.initialIndexProgress == progress }
        viewModel.pauseForPanel()
        XCTAssertNil(viewModel.initialIndexProgress)
    }

    func testPausedPanelKeepsCachedResultsAndRefreshesWhenReactivated() async throws {
        var searchCount = 0
        let item = panelItem(
            path: "/Applications/PEEK.app",
            name: "PEEK",
            category: .applications
        )
        let provider = AnySearchPanelProvider { _, _, _ in
            searchCount += 1
            return AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(items: [item]))
                continuation.finish()
            }
        }
        let viewModel = SearchPanelViewModel(provider: provider)
        defer { viewModel.shutdown() }

        viewModel.start()
        try await waitUntil { !viewModel.isSearching && searchCount == 1 }
        viewModel.pauseForPanel()

        XCTAssertFalse(viewModel.isPanelActive)
        XCTAssertEqual(viewModel.results.map(\.id), [item.id])

        viewModel.activateForPanel()
        try await waitUntil { !viewModel.isSearching && searchCount == 2 }
        XCTAssertTrue(viewModel.isPanelActive)
        XCTAssertEqual(viewModel.results.map(\.id), [item.id])
    }

    func testHiddenPanelDefersQueryUntilNextActivation() async throws {
        var searchCount = 0
        let provider = AnySearchPanelProvider { _, _, _ in
            searchCount += 1
            return AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(items: []))
                continuation.finish()
            }
        }
        let viewModel = SearchPanelViewModel(provider: provider)
        defer { viewModel.shutdown() }

        viewModel.start()
        try await waitUntil { !viewModel.isSearching && searchCount == 1 }
        viewModel.pauseForPanel()
        viewModel.query = "hua.conf"
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(searchCount, 1)

        viewModel.activateForPanel()
        try await waitUntil { !viewModel.isSearching && searchCount == 2 }
    }

    func testKeyboardMonitorLifecycleRejectsDeliveriesAfterStopAndReplacement() {
        var lifecycle = SearchPanelKeyboardMonitorLifecycle()
        let firstGeneration = lifecycle.beginMonitoring()

        XCTAssertTrue(lifecycle.acceptsDelivery(for: firstGeneration))

        lifecycle.endMonitoring()
        XCTAssertFalse(lifecycle.acceptsDelivery(for: firstGeneration))

        let secondGeneration = lifecycle.beginMonitoring()
        XCTAssertNotEqual(firstGeneration, secondGeneration)
        XCTAssertFalse(lifecycle.acceptsDelivery(for: firstGeneration))
        XCTAssertTrue(lifecycle.acceptsDelivery(for: secondGeneration))
    }

    func testStoppingKeyboardMonitorDoesNotPublishModifierStateDuringDismantle() async throws {
        var publishedStates: [Bool] = []
        let coordinator = SearchPanelKeyboardBridge.Coordinator(
            moveUp: {},
            moveDown: {},
            activate: {},
            activateResultAtIndex: { _ in },
            optionStateChanged: { publishedStates.append($0) },
            cycleCategory: { _ in },
            dismiss: {},
            isSearchFieldFocused: { true }
        )

        coordinator.startMonitoring()
        coordinator.stopMonitoring()
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(publishedStates.isEmpty)
    }

    func testOptionNumberShortcutMapsOneThroughNineAndZeroToFirstTenResults() {
        let keyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
        XCTAssertEqual(
            keyCodes.compactMap(SearchPanelNumericShortcut.resultIndex),
            Array(0 ... 9)
        )
        XCTAssertNil(SearchPanelNumericShortcut.resultIndex(forKeyCode: 24))
    }

    func testNumberShortcutOpensVisualOrderAcrossApplicationsFilesAndFolders() async throws {
        let application = panelItem(
            path: "/Applications/PEEK.app",
            name: "PEEK",
            category: .applications
        )
        let file = panelItem(
            path: "/tmp/peek-notes.txt",
            name: "peek-notes.txt",
            category: .files
        )
        let folder = panelItem(
            path: "/tmp/peek-folder",
            name: "peek-folder",
            category: .folders
        )
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(items: [file, folder, application]))
                continuation.finish()
            }
        }
        let actionHandler = SearchPanelRecordingActionHandler()
        let viewModel = SearchPanelViewModel(
            provider: provider,
            actionHandler: actionHandler
        )
        defer { viewModel.shutdown() }

        viewModel.start()
        try await waitUntil { !viewModel.isSearching && viewModel.results.count == 3 }
        XCTAssertEqual(viewModel.orderedResults.map(\.id), [application.id, file.id, folder.id])

        for index in 0 ..< 3 {
            viewModel.openResult(at: index)
            try await waitUntil { actionHandler.performedItemIDs.count == index + 1 }
        }

        XCTAssertEqual(actionHandler.performedItemIDs, [application.id, file.id, folder.id])
    }

    func testApplicationUsagePersistsAndRanksEmptyAllResultsAppsBeforeDocuments() throws {
        let suiteName = "PEEK-ApplicationUsage-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var currentDate = Date(timeIntervalSince1970: 100)
        let store = SearchApplicationUsageStore(
            defaults: defaults,
            storageKey: "usage",
            now: { currentDate }
        )
        let notes = fileSearchResult(
            path: "/Applications/Notes.app",
            name: "Notes",
            kind: .application,
            score: 0
        )
        let preview = fileSearchResult(
            path: "/Applications/Preview.app",
            name: "Preview",
            kind: .application,
            score: 0
        )
        let document = fileSearchResult(
            path: "/tmp/notes.txt",
            name: "notes.txt",
            kind: .file,
            score: 0
        )

        store.recordOpen(for: notes.item.url)
        currentDate = Date(timeIntervalSince1970: 200)
        store.recordOpen(for: preview.item.url)
        currentDate = Date(timeIntervalSince1970: 300)
        store.recordOpen(for: preview.item.url)

        XCTAssertEqual(
            store.ranked(
                [document, notes, preview],
                query: "",
                category: .all
            ).map(\.item.displayName),
            ["Preview", "Notes", "notes.txt"]
        )

        let reloaded = SearchApplicationUsageStore(
            defaults: defaults,
            storageKey: "usage"
        )
        XCTAssertEqual(reloaded.usage(for: preview.item.url)?.openCount, 2)
        XCTAssertEqual(reloaded.usage(for: notes.item.url)?.openCount, 1)
    }

    func testApplicationUsageDoesNotOverrideMoreRelevantTextMatch() throws {
        let suiteName = "PEEK-ApplicationUsage-Relevance-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SearchApplicationUsageStore(
            defaults: defaults,
            storageKey: "usage"
        )
        let exact = fileSearchResult(
            path: "/Applications/Calendar.app",
            name: "Calendar",
            kind: .application,
            score: 100
        )
        let frequent = fileSearchResult(
            path: "/Applications/Calculator.app",
            name: "Calculator",
            kind: .application,
            score: 80
        )
        for _ in 0 ..< 20 {
            store.recordOpen(for: frequent.item.url)
        }

        XCTAssertEqual(
            store.ranked(
                [exact, frequent],
                query: "calendar",
                category: .all
            ).first?.item.displayName,
            "Calendar"
        )
    }

    func testApplicationOpenClosesPanelBeforeAsynchronousLaunchCompletes() async throws {
        let suiteName = "PEEK-ApplicationUsage-Open-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SearchApplicationUsageStore(
            defaults: defaults,
            storageKey: "usage"
        )
        let application = panelItem(
            path: "/Applications/PEEK.app",
            name: "PEEK",
            category: .applications
        )
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(items: [application]))
                continuation.finish()
            }
        }
        let launcher = SearchPanelDeferredApplicationLauncher()
        let viewModel = SearchPanelViewModel(
            provider: provider,
            actionHandler: DefaultSearchPanelActionHandler(
                applicationLauncher: launcher
            ),
            applicationUsageTracker: store
        )
        defer { viewModel.shutdown() }
        var closeCount = 0
        var recordedUses = 0
        viewModel.onRequestClose = { closeCount += 1 }
        viewModel.onSuccessfulResultAction = { recordedUses += 1 }

        viewModel.start()
        try await waitUntil {
            !viewModel.isSearching
                && viewModel.capability(for: .open).isEnabled
        }
        viewModel.perform(.open)
        XCTAssertEqual(closeCount, 1)
        XCTAssertNil(store.usage(for: application.url))
        try await waitUntil { launcher.requestedURLs == [application.url] }
        XCTAssertTrue(viewModel.isPerformingAction)
        XCTAssertEqual(recordedUses, 0)

        launcher.finish(with: .failure(SearchPanelActionError.destinationCancelled))
        try await waitUntil { !viewModel.isPerformingAction }
        XCTAssertEqual(recordedUses, 0, "A cancelled action must not count")

        viewModel.perform(.open)
        try await waitUntil { launcher.requestedURLs.count == 2 }
        viewModel.pauseForPanel()
        viewModel.activateForPanel(initialQuery: "Safari")
        launcher.finish(with: .success(()))
        try await waitUntil {
            !viewModel.isPerformingAction
                && store.usage(for: application.url)?.openCount == 1
        }
        XCTAssertEqual(recordedUses, 1)
        XCTAssertEqual(closeCount, 2, "Launch completion must leave the reopened panel visible")
        XCTAssertNil(viewModel.feedbackMessage, "The previous session must not replace the new panel’s feedback")
    }

    func testAllCategoryGroupsApplicationsFirstAndArrowKeysFollowVisibleOrder() async throws {
        let defaults = UserDefaults.standard
        let previousPreviewValue = defaults.object(
            forKey: PEEKPreferenceKey.searchShowsPreview
        )
        defaults.set(false, forKey: PEEKPreferenceKey.searchShowsPreview)
        defer {
            if let previousPreviewValue {
                defaults.set(
                    previousPreviewValue,
                    forKey: PEEKPreferenceKey.searchShowsPreview
                )
            } else {
                defaults.removeObject(forKey: PEEKPreferenceKey.searchShowsPreview)
            }
        }

        let firstApplication = panelItem(
            path: "/Applications/PEEK.app",
            name: "PEEK",
            category: .applications
        )
        let secondApplication = panelItem(
            path: "/Applications/Preview.app",
            name: "Preview",
            category: .applications
        )
        let document = panelItem(
            path: "/tmp/peek-notes.txt",
            name: "peek-notes.txt",
            category: .files
        )
        let provider = AnySearchPanelProvider { query, _, _ in
            AsyncThrowingStream { continuation in
                let items = query == "next"
                    ? [document, secondApplication]
                    : [document, firstApplication]
                continuation.yield(SearchPanelSearchUpdate(items: items))
                continuation.finish()
            }
        }
        let viewModel = SearchPanelViewModel(
            provider: provider,
            actionHandler: SearchPanelTestActionHandler()
        )
        defer { viewModel.shutdown() }

        viewModel.start()
        try await waitUntil { !viewModel.isSearching && viewModel.results.count == 2 }

        XCTAssertEqual(
            viewModel.resultGroups.map(\.kind),
            [.applications, .documents]
        )
        XCTAssertEqual(viewModel.selectedItemID, firstApplication.id)

        viewModel.moveSelection(by: 1)
        XCTAssertEqual(viewModel.selectedItemID, document.id)
        viewModel.moveSelection(by: -1)
        XCTAssertEqual(viewModel.selectedItemID, firstApplication.id)

        // A new query must select its new first visible result even when the
        // previously selected URL is still present in the response.
        viewModel.selectedItemID = document.id
        viewModel.query = "next"
        try await waitUntil {
            !viewModel.isSearching
                && viewModel.selectedItemID == secondApplication.id
        }
        XCTAssertEqual(viewModel.selectedItemID, secondApplication.id)
    }

    func testLargeTextPreviewIsBoundedAndLoadsMoreWithoutReplacingSelection() async throws {
        let defaults = UserDefaults.standard
        let previousPreviewValue = defaults.object(
            forKey: PEEKPreferenceKey.searchShowsPreview
        )
        let previousRetainsQueryValue = defaults.object(
            forKey: PEEKPreferenceKey.searchRetainsLastQuery
        )
        defaults.set(true, forKey: PEEKPreferenceKey.searchShowsPreview)
        defaults.set(false, forKey: PEEKPreferenceKey.searchRetainsLastQuery)
        defer {
            if let previousPreviewValue {
                defaults.set(
                    previousPreviewValue,
                    forKey: PEEKPreferenceKey.searchShowsPreview
                )
            } else {
                defaults.removeObject(forKey: PEEKPreferenceKey.searchShowsPreview)
            }
            if let previousRetainsQueryValue {
                defaults.set(
                    previousRetainsQueryValue,
                    forKey: PEEKPreferenceKey.searchRetainsLastQuery
                )
            } else {
                defaults.removeObject(forKey: PEEKPreferenceKey.searchRetainsLastQuery)
            }
        }

        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-LargePreview-\(UUID().uuidString).config"
        )
        let contents = (0 ..< 5_000)
            .map { "line-\($0)=value-\($0)\n" }
            .joined()
        try Data(contents.utf8).write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let item = SearchPanelItem(
            url: fileURL,
            displayName: "large.config",
            category: .files,
            fileSize: Int64(contents.utf8.count)
        )
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(SearchPanelSearchUpdate(items: [item]))
                continuation.finish()
            }
        }
        let viewModel = SearchPanelViewModel(
            provider: provider,
            actionHandler: SearchPanelTestActionHandler()
        )
        defer { viewModel.shutdown() }

        viewModel.start()
        try await waitUntil {
            if case .text = viewModel.previewKind { return true }
            return false
        }
        guard case .text(let initialPreview) = viewModel.previewKind else {
            return XCTFail("Expected a bounded text preview")
        }
        XCTAssertEqual(viewModel.selectedItemID, item.id)
        XCTAssertLessThanOrEqual(
            initialPreview.loadedByteCount,
            SearchPanelTextPreviewLoader.initialByteLimit
        )
        XCTAssertLessThanOrEqual(
            initialPreview.text.filter(\.isNewline).count,
            SearchPanelTextPreviewLoader.initialLineLimit
        )
        XCTAssertTrue(initialPreview.isTruncated)
        XCTAssertTrue(initialPreview.canLoadMore)

        viewModel.loadMoreTextPreview()
        try await waitUntil {
            guard !viewModel.isLoadingMoreTextPreview,
                  case .text(let preview) = viewModel.previewKind else {
                return false
            }
            return preview.loadedByteCount > initialPreview.loadedByteCount
        }
        guard case .text(let expandedPreview) = viewModel.previewKind else {
            return XCTFail("Expected an expanded text preview")
        }
        XCTAssertEqual(viewModel.selectedItemID, item.id)
        XCTAssertGreaterThan(
            expandedPreview.loadedByteCount,
            initialPreview.loadedByteCount
        )
        XCTAssertLessThanOrEqual(
            expandedPreview.loadedByteCount,
            SearchPanelTextPreviewLoader.initialByteLimit
                + SearchPanelTextPreviewLoader.byteIncrement
        )
    }

    func testBoundedTextPreviewKeepsValidUTF8WhenChunkEndsInsideScalar() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PEEK-UnicodePreview-\(UUID().uuidString).conf"
        )
        let contents = String(repeating: "中", count: 40_000)
        try Data(contents.utf8).write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let preview = try XCTUnwrap(
            SearchPanelTextPreviewLoader.load(at: fileURL)
        )

        XCTAssertFalse(preview.text.isEmpty)
        XCTAssertTrue(preview.text.allSatisfy { $0 == "中" })
        XCTAssertLessThanOrEqual(
            preview.loadedByteCount,
            SearchPanelTextPreviewLoader.initialByteLimit
        )
        XCTAssertTrue(preview.isTruncated)
    }

    private func panelItem(
        path: String,
        name: String,
        category: SearchPanelCategory
    ) -> SearchPanelItem {
        SearchPanelItem(
            url: URL(fileURLWithPath: path),
            displayName: name,
            category: category,
            isDirectory: category == .applications || category == .folders
        )
    }

    private func fileSearchResult(
        path: String,
        name: String,
        kind: FileSearchItemKind,
        score: Double
    ) -> FileSearchResult {
        FileSearchResult(
            item: FileSearchItem(
                url: URL(fileURLWithPath: path),
                displayName: name,
                kind: kind,
                typeDescription: kind == .application ? "application" : "file",
                isHidden: false
            ),
            score: score
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !condition() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                XCTFail("Timed out waiting for search state")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

@MainActor
private final class SearchPanelTestActionHandler: SearchPanelActionHandling {
    func capability(
        for action: SearchPanelFileAction,
        item: SearchPanelItem
    ) -> SearchPanelActionCapability {
        .enabled
    }

    func perform(
        _ action: SearchPanelFileAction,
        item: SearchPanelItem
    ) async throws -> SearchPanelActionFeedback {
        SearchPanelActionFeedback("ok")
    }
}

private actor SearchPanelInitialIndexProgressStub: SearchPanelInitialIndexProgressProviding {
    private var currentSnapshot: FileSearchInitialIndexProgressSnapshot?

    init(_ snapshot: FileSearchInitialIndexProgressSnapshot?) {
        currentSnapshot = snapshot
    }

    func snapshot() -> FileSearchInitialIndexProgressSnapshot? {
        currentSnapshot
    }

    func setSnapshot(_ snapshot: FileSearchInitialIndexProgressSnapshot?) {
        currentSnapshot = snapshot
    }
}

@MainActor
private final class SearchPanelDeferredApplicationLauncher: SearchPanelApplicationLaunching {
    private(set) var requestedURLs: [URL] = []
    private var continuation: CheckedContinuation<Void, Error>?

    func openApplication(at url: URL) async throws {
        requestedURLs.append(url)
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func finish(with result: Result<Void, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

@MainActor
private final class SearchPanelRecordingActionHandler: SearchPanelActionHandling {
    private(set) var performedItemIDs: [SearchPanelItem.ID] = []

    func capability(
        for action: SearchPanelFileAction,
        item: SearchPanelItem
    ) -> SearchPanelActionCapability {
        .enabled
    }

    func perform(
        _ action: SearchPanelFileAction,
        item: SearchPanelItem
    ) async throws -> SearchPanelActionFeedback {
        performedItemIDs.append(item.id)
        return SearchPanelActionFeedback("ok")
    }
}

private actor FileSearchLeaseReleaseRecorder {
    private var count = 0

    func recordRelease() { count += 1 }
    func releaseCount() -> Int { count }
}

private actor FileSearchIndexModeRecorder {
    private var modes: [FileSearchBackgroundIndexMode] = []

    func record(_ mode: FileSearchBackgroundIndexMode) {
        modes.append(mode)
    }

    func recordedModes() -> [FileSearchBackgroundIndexMode] {
        modes
    }
}

/// Deterministic filesystem changes/failures during single-pass staging and commit.
/// Production SQLite remains the sink so tests verify generation visibility.
private actor ObservingBackgroundIndexSink: FileSearchBackgroundIndexSink {
    let store: FileSearchIndexStore
    let beforeBegin: @Sendable (URL) async throws -> Void
    let afterUpsert: @Sendable (FileSearchRootGeneration) async throws -> Void
    private var batchSizes: [Int] = []

    init(
        store: FileSearchIndexStore,
        beforeBegin: @escaping @Sendable (URL) async throws -> Void = { _ in },
        afterUpsert: @escaping @Sendable (FileSearchRootGeneration) async throws -> Void = { _ in }
    ) {
        self.store = store
        self.beforeBegin = beforeBegin
        self.afterUpsert = afterUpsert
    }

    func lastSuccessfulIndexDate() async throws -> Date? {
        try await store.lastSuccessfulIndexDate()
    }
    func hasUnindexedRoots(_ urls: [URL]) async throws -> Bool {
        try await store.hasUnindexedRoots(urls)
    }
    func committedItemCount(excludingRootPath: String?) async throws -> Int {
        try await store.committedItemCount(excludingRootPath: excludingRootPath)
    }
    func committedItemCount(under path: String, rootPath: String) async throws -> Int {
        try await store.committedItemCount(under: path, rootPath: rootPath)
    }
    func reclaimFileEntries(excludingRootPath: String, limit: Int) async throws -> Int {
        try await store.reclaimFileEntries(excludingRootPath: excludingRootPath, limit: limit)
    }
    func hasReachedLimit() async throws -> Bool { try await store.hasReachedLimit() }
    func commitSubtreeGeneration(_ token: FileSearchRootGeneration, path: String) async throws {
        try await store.commitSubtreeGeneration(token, path: path)
    }
    func beginRootGeneration(rootURL: URL) async throws -> FileSearchRootGeneration {
        try await beforeBegin(rootURL)
        return try await store.beginRootGeneration(rootURL: rootURL)
    }
    func beginComparison(rootURL: URL) async throws -> FileSearchRootGeneration {
        try await beforeBegin(rootURL)
        return try await store.beginComparison(rootURL: rootURL)
    }
    func readyDirtyPaths(limit: Int) async throws -> [URL] { try await store.readyDirtyPaths(limit: limit) }
    func postponeRetry(_ url: URL) async throws { try await store.postponeRetry(url) }
    func isRetryDelayed(_ url: URL) async throws -> Bool { try await store.isRetryDelayed(url) }
    func upsert(_ items: [FileSearchItem], in token: FileSearchRootGeneration) async throws {
        try await upsert(items, in: token, checkpoint: nil)
    }
    func leafSnapshot(_ paths: [String], under root: String) async throws -> FileSearchLeafSnapshot? {
        try await store.leafSnapshot(paths, under: root)
    }
    func applyLeafBatch(_ changes: [FileSearchLeafChange], under root: String,
                        generation: Int64, maximumIndexedItems: Int) async throws -> IndexSet {
        try await store.applyLeafBatch(changes, under: root, generation: generation,
                                       maximumIndexedItems: maximumIndexedItems)
    }
    func cachedLabels(for paths: [String], root: String) async throws -> [FileSearchCachedLabels?] {
        try await store.cachedLabels(for: paths, root: root)
    }
    func checkpoint(forRoot path: String) async throws -> FileSearchScanCheckpoint? {
        try await store.checkpoint(forRoot: path)
    }
    func upsert(_ items: [FileSearchItem], in token: FileSearchRootGeneration,
                checkpoint: FileSearchScanCheckpoint?) async throws {
        batchSizes.append(items.count)
        try await store.upsert(items, in: token, checkpoint: checkpoint)
        try await afterUpsert(token)
    }
    func upsertBatchSizes() -> [Int] { batchSizes }
    func preserveCommittedEntries(
        under path: String, excluding excludedPaths: [String], excludeDevelopmentCaches: Bool,
        in token: FileSearchRootGeneration, afterPath: String?, limit: Int
    ) async throws -> FileSearchPreservedEntryBatch {
        try await store.preserveCommittedEntries(
            under: path, excluding: excludedPaths, excludeDevelopmentCaches: excludeDevelopmentCaches,
            in: token, afterPath: afterPath, limit: limit
        )
    }
    func commitRootGeneration(
        _ token: FileSearchRootGeneration,
        statistics: FileSearchRootCommitStatistics,
        reachedLimit: Bool
    ) async throws {
        try await store.commitRootGeneration(token, statistics: statistics, reachedLimit: reachedLimit)
    }
    func abortRootGeneration(_ token: FileSearchRootGeneration) async throws {
        try await store.abortRootGeneration(token)
    }
    func dirtyPaths(limit: Int) async throws -> [URL] { try await store.dirtyPaths(limit: limit) }
    func markDirty(_ url: URL) async throws { try await store.markDirty(url) }
    func clearDirtyPaths(_ urls: [URL]) async throws { try await store.clearDirtyPaths(urls) }
    func setGlobalLimitReached(_ reached: Bool) async throws { try await store.setGlobalLimitReached(reached) }
    func purgeObsoleteEntries(for token: FileSearchRootGeneration, limit: Int) async throws -> Int {
        try await store.purgeObsoleteEntries(for: token, limit: limit)
    }
    func purgeOrphanedEntries(limit: Int) async throws -> Int {
        try await store.purgeOrphanedEntries(limit: limit)
    }
}

private protocol NonPersistentTestSink: FileSearchBackgroundIndexSink {}

private extension NonPersistentTestSink {
    func beginComparison(rootURL: URL) async throws -> FileSearchRootGeneration {
        try await beginRootGeneration(rootURL: rootURL)
    }
    func readyDirtyPaths(limit: Int) async throws -> [URL] { try await dirtyPaths(limit: limit) }
    func postponeRetry(_ url: URL) async throws { try await markDirty(url) }
    func isRetryDelayed(_ url: URL) async throws -> Bool { false }
    func leafSnapshot(_ paths: [String], under root: String) async throws -> FileSearchLeafSnapshot? { nil }
    func applyLeafBatch(_ changes: [FileSearchLeafChange], under root: String,
                        generation: Int64, maximumIndexedItems: Int) async throws -> IndexSet { [] }
    func cachedLabels(for paths: [String], root: String) async throws -> [FileSearchCachedLabels?] { Array(repeating: nil, count: paths.count) }
    func checkpoint(forRoot path: String) async throws -> FileSearchScanCheckpoint? { nil }
    func upsert(_ items: [FileSearchItem], in token: FileSearchRootGeneration,
                checkpoint: FileSearchScanCheckpoint?) async throws {
        try await upsert(items, in: token)
    }
}

private actor CancellingBackgroundIndexSink: NonPersistentTestSink {
    func committedItemCount(under path: String, rootPath: String) throws -> Int { 0 }
    func reclaimFileEntries(excludingRootPath: String, limit: Int) throws -> Int { 0 }
    func hasReachedLimit() throws -> Bool { false }
    func commitSubtreeGeneration(_ token: FileSearchRootGeneration, path: String) throws { throw CancellationError() }
    private var beginCount = 0
    private var abortCount = 0
    private var commitCount = 0

    func lastSuccessfulIndexDate() throws -> Date? { nil }
    func hasUnindexedRoots(_ urls: [URL]) throws -> Bool { !urls.isEmpty }
    func committedItemCount(excludingRootPath: String?) throws -> Int { 0 }
    func preserveCommittedEntries(
        under path: String, excluding excludedPaths: [String], excludeDevelopmentCaches: Bool,
        in token: FileSearchRootGeneration, afterPath: String?, limit: Int
    ) throws -> FileSearchPreservedEntryBatch { .init() }

    func beginRootGeneration(rootURL: URL) throws -> FileSearchRootGeneration {
        beginCount += 1
        return FileSearchRootGeneration(
            rootPath: rootURL.standardizedFileURL.path,
            generation: Int64(beginCount),
            dirtyCutoff: Date().timeIntervalSince1970
        )
    }

    func upsert(
        _ items: [FileSearchItem],
        in token: FileSearchRootGeneration
    ) throws {
        throw CancellationError()
    }

    func commitRootGeneration(
        _ token: FileSearchRootGeneration,
        statistics: FileSearchRootCommitStatistics,
        reachedLimit: Bool
    ) throws {
        commitCount += 1
    }

    func abortRootGeneration(_ token: FileSearchRootGeneration) throws {
        abortCount += 1
    }

    func dirtyPaths(limit: Int) throws -> [URL] { [] }
    func markDirty(_ url: URL) throws {}
    func clearDirtyPaths(_ urls: [URL]) throws {}
    func setGlobalLimitReached(_ reached: Bool) throws {}
    func purgeObsoleteEntries(
        for token: FileSearchRootGeneration,
        limit: Int
    ) throws -> Int { 0 }
    func purgeOrphanedEntries(limit: Int) throws -> Int { 0 }

    func counts() -> (begin: Int, abort: Int, commit: Int) {
        (beginCount, abortCount, commitCount)
    }
}

private actor MultiBatchCleanupSink: NonPersistentTestSink {
    func committedItemCount(under path: String, rootPath: String) throws -> Int { 0 }
    func reclaimFileEntries(excludingRootPath: String, limit: Int) throws -> Int { 0 }
    func hasReachedLimit() throws -> Bool { false }
    func commitSubtreeGeneration(_ token: FileSearchRootGeneration, path: String) throws { throw FileSearchIndexStoreError.staleGeneration }
    private var remainingBatches: Int
    private var cleanupCalls = 0
    private var requestedCleanupLimits: [Int] = []

    init(remainingBatches: Int) {
        self.remainingBatches = remainingBatches
    }

    func lastSuccessfulIndexDate() throws -> Date? { nil }
    func hasUnindexedRoots(_ urls: [URL]) throws -> Bool { !urls.isEmpty }
    func committedItemCount(excludingRootPath: String?) throws -> Int { 0 }
    func preserveCommittedEntries(
        under path: String, excluding excludedPaths: [String], excludeDevelopmentCaches: Bool,
        in token: FileSearchRootGeneration, afterPath: String?, limit: Int
    ) throws -> FileSearchPreservedEntryBatch { .init() }
    func beginRootGeneration(rootURL: URL) throws -> FileSearchRootGeneration {
        XCTFail("cleanup-only run must not begin a generation")
        return FileSearchRootGeneration(
            rootPath: rootURL.path,
            generation: 1,
            dirtyCutoff: Int64(0)
        )
    }
    func upsert(
        _ items: [FileSearchItem],
        in token: FileSearchRootGeneration
    ) throws {}
    func commitRootGeneration(
        _ token: FileSearchRootGeneration,
        statistics: FileSearchRootCommitStatistics,
        reachedLimit: Bool
    ) throws {}
    func abortRootGeneration(_ token: FileSearchRootGeneration) throws {}
    func dirtyPaths(limit: Int) throws -> [URL] { [] }
    func markDirty(_ url: URL) throws {}
    func clearDirtyPaths(_ urls: [URL]) throws {}
    func setGlobalLimitReached(_ reached: Bool) throws {}
    func purgeObsoleteEntries(
        for token: FileSearchRootGeneration,
        limit: Int
    ) throws -> Int { 0 }
    func purgeOrphanedEntries(limit: Int) throws -> Int {
        cleanupCalls += 1
        requestedCleanupLimits.append(limit)
        guard remainingBatches > 0 else { return 0 }
        remainingBatches -= 1
        return limit
    }
    func orphanCleanupCallCount() -> Int { cleanupCalls }
    func maximumRequestedCleanupLimit() -> Int { requestedCleanupLimits.max() ?? 0 }
}

final class PEEKLocalizationTests: XCTestCase {
    func testAppLanguagePersistsAppleLanguagesAndCanReturnToSystem() throws {
        let suiteName = "PEEKLocalizationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PEEKAppLanguage.english.apply(defaults: defaults)
        XCTAssertEqual(PEEKAppLanguage.current(defaults: defaults), .english)
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), ["en"])

        PEEKAppLanguage.simplifiedChinese.apply(defaults: defaults)
        XCTAssertEqual(
            defaults.stringArray(forKey: "AppleLanguages"),
            ["zh-Hans"]
        )

        PEEKAppLanguage.system.apply(defaults: defaults)
        XCTAssertEqual(PEEKAppLanguage.current(defaults: defaults), .system)
        XCTAssertNil(
            defaults.persistentDomain(forName: suiteName)?["AppleLanguages"]
        )
    }

    func testLocalizableCatalogHasCompleteEnglishCoverageAndSafeFormats() throws {
        let catalog = try loadCatalog(named: "Localizable")
        XCTAssertEqual(catalog["sourceLanguage"] as? String, "zh-Hans")
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        XCTAssertGreaterThan(strings.count, 600)

        for (key, rawEntry) in strings {
            let entry = try XCTUnwrap(rawEntry as? [String: Any], key)
            let localizations = try XCTUnwrap(
                entry["localizations"] as? [String: Any],
                key
            )
            let english = try XCTUnwrap(
                localizations["en"] as? [String: Any],
                key
            )
            let stringUnit = try XCTUnwrap(
                english["stringUnit"] as? [String: Any],
                key
            )
            let value = try XCTUnwrap(stringUnit["value"] as? String, key)
            XCTAssertFalse(value.isEmpty, key)
            XCTAssertEqual(formatSpecifiers(in: key), formatSpecifiers(in: value), key)
        }

        XCTAssertEqual(englishValue(for: "通用", in: strings), "General")
        XCTAssertEqual(englishValue(for: "搜索", in: strings), "Search")
        XCTAssertEqual(englishValue(for: "截图", in: strings), "Capture")
        XCTAssertEqual(
            englishValue(for: "识别二维码", in: strings),
            "Recognize QR Code"
        )
    }

    func testInfoPlistCatalogContainsBothSupportedLanguages() throws {
        let catalog = try loadCatalog(named: "InfoPlist")
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let usage = try XCTUnwrap(
            strings["NSScreenCaptureUsageDescription"] as? [String: Any]
        )
        let localizations = try XCTUnwrap(
            usage["localizations"] as? [String: Any]
        )
        XCTAssertNotNil(localizations["en"])
        XCTAssertNotNil(localizations["zh-Hans"])
    }

    private func loadCatalog(named name: String) throws -> [String: Any] {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repositoryRoot
            .appendingPathComponent("PEEK/Resources")
            .appendingPathComponent("\(name).xcstrings")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }

    private func englishValue(
        for key: String,
        in strings: [String: Any]
    ) -> String? {
        let entry = strings[key] as? [String: Any]
        let localizations = entry?["localizations"] as? [String: Any]
        let english = localizations?["en"] as? [String: Any]
        let unit = english?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    private func formatSpecifiers(in value: String) -> [String] {
        let pattern = #"%(?:lld|@|d|u)"#
        let expression = try? NSRegularExpression(pattern: pattern)
        let range = NSRange(value.startIndex..., in: value)
        return (expression?.matches(in: value, range: range) ?? []).compactMap {
            Range($0.range, in: value).map { String(value[$0]) }
        }.sorted()
    }
}

extension FileSearchTests {
    func testRepeatedFileNotificationsDoNotResolveRootsForEmptyOrDelayedQueues() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "PEEK-Coalesced-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let initial = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(initial)
        let missing = root.appendingPathComponent("vanished")
        let delayed = root.appendingPathComponent("delayed")
        try await store.deferRetry(delayed)
        try await store.markDirty(missing)
        let modes = FileSearchIndexModeRecorder()
        var config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        config.fileEventDelay = .milliseconds(30)
        config.sustainedEventDelay = .milliseconds(80)
        let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { mode in
            await modes.record(mode)
            return .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), indexerConfiguration: indexingTestConfiguration,
           coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await coordinator.start()
        for _ in 0..<16 { await coordinator.fileEventsDidArrive() }
        let deadline = Date(timeIntervalSinceNow: 5)
        while try await store.dirtyRevision(for: missing.path) != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // A later delivery may already have been consumed by the preceding scan.
        for _ in 0..<10 {
            await coordinator.fileEventsDidArrive()
            try await Task.sleep(for: .milliseconds(40))
        }
        try await Task.sleep(for: .milliseconds(150))
        await coordinator.stop()
        let recorded = await modes.recordedModes()
        XCTAssertEqual(recorded, [.incremental])
        let remaining = try await store.dirtyPaths()
        XCTAssertEqual(remaining.map(\.path), [delayed.path])
        await store.close()
    }

    func testApplicationChangeInterruptsExtraBatchWaitWithoutConsumingOrdinaryEvent() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "PEEK-UrgentBatch-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let initial = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(initial)
        var config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        config.fileEventDelay = .milliseconds(30)
        config.sustainedEventDelay = .seconds(30)
        let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), indexerConfiguration: indexingTestConfiguration,
           coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await coordinator.start()
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let app = root.appendingPathComponent("Removed.app")
        try await store.markDirty(first)
        await coordinator.fileEventsDidArrive()
        let deadline = Date(timeIntervalSinceNow: 5)
        while try await store.dirtyRevision(for: first.path) != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await store.markDirty(second)
        await coordinator.fileEventsDidArrive()
        try await Task.sleep(for: .milliseconds(100))
        try await store.markDirty(app)
        await coordinator.fileEventsDidArrive(applicationPaths: [app.path])
        let urgentDeadline = Date(timeIntervalSinceNow: 5)
        while try await store.dirtyRevision(for: app.path) != nil, Date() < urgentDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await coordinator.stop()
        let remaining = try await store.dirtyPaths()
        XCTAssertEqual(remaining.map(\.path), [second.path])
        await store.close()
    }

    func testUnmonitoredStartupUsesBoundedFullFallbackUntilMonitoringRecovers() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "PEEK-Unmonitored-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let initial = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(initial)
        let modes = FileSearchIndexModeRecorder()
        for (monitoring, hours) in [(false, 1), (false, 7), (true, 7)] {
            let config = FileSearchIndexCoordinatorConfiguration(
                schedulerIdentifier: "\(suite)-\(monitoring)-\(hours)", firstRunDelay: 1)
            UserDefaults(suiteName: suite)?.set(Date().timeIntervalSince1970 - Double(hours * 3600),
                                                forKey: config.lastFullIndexDefaultsKey)
            let acquired = expectation(description: "Startup acquired roots")
            let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { mode in
                await modes.record(mode)
                acquired.fulfill()
                // Observe the selected mode without changing the saved timestamp.
                throw CancellationError()
            }, activityGate: .init(), indexerConfiguration: indexingTestConfiguration,
               coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            await coordinator.setEventMonitoringAvailable(monitoring)
            await coordinator.start()
            await fulfillment(of: [acquired], timeout: 5)
            await coordinator.stop()
        }
        let recorded = await modes.recordedModes()
        XCTAssertEqual(recorded, [.incremental, .full, .incremental])
        await store.close()
    }
}

extension FileSearchTests {
    func testFileMonitorUsesBoundedExponentialRecovery() {
        let delays = (0...8).map { FileSearchIndexRuntime.monitorRetryDelay(afterFailures: $0) }
        XCTAssertEqual(delays, [0, 5, 10, 20, 40, 80, 160, 300, 300])
        XCTAssertEqual(FileSearchIndexRuntime.monitorRetryDelay(afterFailures: .max), 300)
    }

    func testRootChangeOnlyRefreshesNewAndOverlappingGrants() {
        let home = FileSearchBackgroundRoot(url: URL(fileURLWithPath: "/Fixture/Home"), scope: .files)
        let child = FileSearchBackgroundRoot(url: home.url.appendingPathComponent("Work"), scope: .files)
        let added = FileSearchBackgroundRoot(url: URL(fileURLWithPath: "/Fixture/Another"), scope: .files)
        let apps = FileSearchBackgroundRoot(url: URL(fileURLWithPath: "/FakeApps"), scope: .applications)
        let base = FileSearchWatchConfiguration(roots: [apps, home], policy: .init(paths: []))
        let new = FileSearchWatchConfiguration(roots: [added, apps, .init(url: home.url, scope: .files, priority: 1)],
                                                policy: base.policy)
        XCTAssertEqual(new.refreshURLs(after: base).map(\.path), [added.url.path])
        XCTAssertTrue(base.refreshURLs(after: new).isEmpty)
        let nested = FileSearchWatchConfiguration(roots: [apps, home, child], policy: base.policy)
        XCTAssertEqual(Set(nested.refreshURLs(after: base).map(\.path)), [home.url.path, child.url.path])
        XCTAssertEqual(base.refreshURLs(after: nested).map(\.path), [home.url.path])
        XCTAssertEqual(base.refreshURLs(after: base), base.urls)
        XCTAssertEqual(base.refreshURLs(after: nil), base.urls)
    }

    func testFilterChangeTargetsSubtreesAndKeepsNestedGrantsIndependent() {
        let roots: [FileSearchBackgroundRoot] = [
            .init(url: URL(fileURLWithPath: "/Fixture/Home"), scope: .files),
            .init(url: URL(fileURLWithPath: "/Fixture/Home/Work/Nested"), scope: .files),
            .init(url: URL(fileURLWithPath: "/Fixture/Home/Work2"), scope: .files),
            .init(url: URL(fileURLWithPath: "/FakeApps"), scope: .applications)
        ]
        let base = FileSearchWatchConfiguration(roots: roots, policy: .init(paths: []))
        let exclusion = "/Fixture/Home/Work"
        let filtered = FileSearchWatchConfiguration(roots: roots, policy: .init(paths: [exclusion, "/Outside"]))
        let expected = [exclusion, roots[1].url.path]
        XCTAssertEqual(filtered.refreshURLs(after: base).map(\.path), expected)
        XCTAssertEqual(base.refreshURLs(after: filtered).map(\.path), expected)
        let cache = FileSearchWatchConfiguration(roots: roots, policy: .init(paths: [], excludeDevelopmentCaches: true))
        XCTAssertEqual(Set(cache.refreshURLs(after: base).map(\.path)), Set(roots.prefix(3).map(\.url.path)))
        let redundant = FileSearchWatchConfiguration(roots: roots, policy: .init(paths: [exclusion, exclusion + "/tmp"]))
        XCTAssertTrue(redundant.refreshURLs(after: filtered).isEmpty)
    }

    func testFileEventPersistenceFailureRetainsCursorForReplay() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let first = context.directory.appendingPathComponent("seen")
        let next = context.directory.appendingPathComponent("replay")
        try await store.recordFileEvents([first], cursor: 41)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let fail = """
            CREATE TRIGGER fail_event_cursor BEFORE UPDATE ON index_state
            WHEN NEW.key = 'event_cursor' BEGIN SELECT RAISE(ABORT, 'cursor failure'); END;
            """
        XCTAssertEqual(sqlite3_exec(db, fail, nil, nil, nil), SQLITE_OK)
        do {
            try await store.recordFileEvents([next], cursor: 42)
            XCTFail("Failed persistence must not advance the stream cursor")
        } catch FileSearchIndexStoreError.sqlite(let message, _) {
            XCTAssertTrue(message.contains("cursor failure"))
        }
        let cursor = try await store.fileEventCursor()
        let dirty = try await store.dirtyPaths()
        XCTAssertEqual(cursor, 41)
        XCTAssertEqual(dirty.map(\.path), [first.path])
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_event_cursor", nil, nil, nil), SQLITE_OK)
        await store.close()
        let replay = FileSearchIndexStore(databaseURL: context.databaseURL)
        let recovered = try await replay.fileEventCursor()
        XCTAssertEqual(recovered, 41)
        try await replay.recordFileEvents([next], cursor: 42)
        let paths = try await replay.dirtyPaths()
        XCTAssertEqual(Set(paths.map(\.path)), [first.path, next.path])
        await replay.close()
    }
}


extension FileSearchTests {
    func testRecoveryLabelsIncludeHiddenDirectoriesAndSkipAliasAndApplicationMetadata() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        func entry(_ name: String, _ kind: FileSearchItemKind, aliases: [String] = [],
                   version: String? = nil) -> FileSearchItem {
            FileSearchItem(url: root.appendingPathComponent(name), displayName: name, kind: kind,
                           typeDescription: "Local label", isHidden: kind == .folder,
                           fileSize: kind == .folder ? nil : 42, createdAt: stamp, modifiedAt: stamp,
                           applicationVersion: version, searchAliases: aliases)
        }
        let folder = entry(".hidden", .folder)
        let file = entry("document", .file)
        let entries = [folder, file, entry("bundle.app", .application),
                       entry("renamed", .file, aliases: ["other"]),
                       entry("versioned", .file, version: "2")]
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(entries, in: token)
        try await store.commitRootGeneration(token)
        let labels = try await store.cachedLabels(for: entries.map(\.id), root: root.path)
        XCTAssertEqual(labels.count, entries.count)
        XCTAssertTrue(labels.dropFirst(2).allSatisfy { $0 == nil })
        XCTAssertEqual(labels[0]?.kind, .folder)
        XCTAssertEqual(labels[0]?.isHidden, true)
        XCTAssertNil(labels[0]?.size)
        XCTAssertEqual(labels[1]?.kind, .file)
        XCTAssertEqual(labels[1]?.isHidden, false)
        XCTAssertEqual(labels[1]?.size, 42)
        await store.close()
    }

    func testFullPublicationSkipsRetainedRangesButPrunesEveryGapAndReplacesEndpoints() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let files = (100..<200).map {
            item(path: root.path + "/entry-\($0)", name: "entry-\($0)", kind: .file)
        }
        let old = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(files, in: old)
        try await store.commitRootGeneration(old)
        let token = try await store.beginComparison(rootURL: root)
        // Publish ranges out of order with retained single keys before,
        // between, and beyond them. All other old keys have disappeared.
        var indexed = 0
        for range in [50...79, 10...29] {
            indexed += range.count
            let saved = FileSearchScanCheckpoint(
                token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
                excludedSubtrees: [], exclusions: .init(paths: []), lastPath: files[range.upperBound].id,
                descend: false, indexed: indexed, statistics: .init(indexedFiles: indexed)
            )
            try await store.upsert(Array(files[range]), in: token, checkpoint: saved)
        }
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_ranges", at: context.databaseURL), 2)
        try await store.upsert([files[1], files[40], files[90]], in: token)
        let changed = [10, 40, 79].map {
            item(path: files[$0].id, name: "replacement-\($0)", kind: .folder)
        }
        try await store.upsert(changed, in: token)
        try await store.commitRootGeneration(token)
        let metadata = try await store.metadata()
        XCTAssertEqual(metadata.statistics.indexedFiles, 50)
        XCTAssertEqual(metadata.statistics.indexedFolders, 3)
        let outside = """
            SELECT count(*) FROM entries
            WHERE substr(path, -3) NOT BETWEEN '110' AND '129'
              AND substr(path, -3) NOT BETWEEN '150' AND '179'
              AND substr(path, -3) NOT IN ('101', '140', '190')
            """
        XCTAssertEqual(try indexScalar(outside, at: context.databaseURL), 0)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE display_name LIKE 'replacement-%'",
                                       at: context.databaseURL), 3)
        await store.close()
    }
}

extension FileSearchTests {
    func testWarmWalkPreservesNamesDatesHiddenPathsAndPackageBoundaries() async throws {
        let context = makeContext()
        let root = context.directory
        let folder = root.appendingPathComponent(".hidden", isDirectory: true)
        let package = root.appendingPathComponent("Wrapper.app", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appendingPathComponent("not-searchable.txt"))
        let link = root.appendingPathComponent("backlink")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let names = ["校验 版本 %23.txt", "Mixed-#?-Case.md", "👩‍💻.swift", "resumé.txt"]
        let urls = names.map { folder.appendingPathComponent($0) }
        for file in urls { try Data("before".utf8).write(to: file) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0), configuration: indexingTestConfiguration)
        let first = await indexer.run(mode: .full)
        guard case .completed = first else { return XCTFail("Expected first full pass") }
        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &reader), SQLITE_OK)
        defer { sqlite3_close(reader) }
        // Reading the fixture can itself change atime, without changing
        // its contents. Compare stable fields exactly and independently
        // bracket atime by fresh filesystem readings around the warm pass.
        let fields = "path, display_name, type_description, is_hidden, file_size, created_at, modified_at"
        func accessTime(_ path: String) throws -> Double {
            let fresh = URL(fileURLWithPath: path, isDirectory: false)
            let values = try fresh.resourceValues(forKeys: [.contentAccessDateKey])
            return try XCTUnwrap(values.contentAccessDate).timeIntervalSince1970
        }
        let before = try Dictionary(uniqueKeysWithValues: urls.map { url in
            (url.standardizedFileURL.path, try accessTime(url.path))
        })
        let copy = "CREATE TEMP TABLE baseline AS SELECT \(fields) FROM entries WHERE kind=1"
        XCTAssertEqual(sqlite3_exec(reader, copy, nil, nil, nil), SQLITE_OK)
        let next = await indexer.run(mode: .full)
        XCTAssertEqual(first, next)
        var statement: OpaquePointer?
        let differences = "SELECT * FROM baseline EXCEPT SELECT \(fields) FROM entries WHERE kind=1"
        XCTAssertEqual(sqlite3_prepare_v2(reader, differences, -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        sqlite3_finalize(statement)
        var times: OpaquePointer?
        let select = "SELECT path, last_opened_at FROM entries WHERE kind=1 AND is_hidden=1"
        XCTAssertEqual(sqlite3_prepare_v2(reader, select, -1, &times, nil), SQLITE_OK)
        defer { sqlite3_finalize(times) }
        var counted = 0
        while sqlite3_step(times) == SQLITE_ROW {
            let path = String(cString: try XCTUnwrap(sqlite3_column_text(times, 0)))
            let indexed = sqlite3_column_double(times, 1)
            let lower = try XCTUnwrap(before[path])
            let upper = try accessTime(path)
            XCTAssertGreaterThanOrEqual(indexed, lower)
            XCTAssertLessThanOrEqual(indexed, upper)
            counted += 1
        }
        XCTAssertEqual(counted, names.count)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE kind=1 AND is_hidden=1",
                                        at: context.databaseURL), Int32(names.count))
        let contents = try await store.query(.init(query: "not-searchable", includeHidden: true))
        XCTAssertTrue(contents.results.isEmpty)
        try fm.removeItem(at: urls[0])
        try Data("new-longer".utf8).write(to: urls[1])
        let changed = await indexer.run(mode: .full)
        guard case .completed = changed else { return XCTFail("Expected comparison pass") }
        let removed = try await store.query(.init(query: "校验", includeHidden: true))
        let modified = try await store.query(.init(query: "Mixed", includeHidden: true))
        XCTAssertTrue(removed.results.isEmpty)
        XCTAssertEqual(modified.results.first?.item.fileSize, 10)
        await store.close()
    }

    @MainActor
    func testMonitoredAccessRetiresAfterLastBorrowAndCannotBeReopened() async throws {
        let releases = FileSearchLeaseReleaseRecorder()
        let monitor = FileSearchMonitoredAccess(.init(roots: [], release: { await releases.recordRelease() }))
        let first = try XCTUnwrap(monitor.borrow())
        let second = try XCTUnwrap(monitor.borrow())
        await monitor.retire()
        XCTAssertNil(monitor.borrow())
        await second.release()
        let pending = await releases.releaseCount()
        XCTAssertEqual(pending, 0)
        await first.release()
        await monitor.retire()
        let completed = await releases.releaseCount()
        XCTAssertEqual(completed, 1)
    }

    func testFileEventCanBorrowWatcherButScheduledAndFullScansResolveNewGrants() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let initial = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(initial)
        let roots = [FileSearchBackgroundRoot(url: root, scope: .files)]
        let resolved = FileSearchIndexModeRecorder()
        let releases = FileSearchLeaseReleaseRecorder()
        let monitor = await FileSearchMonitoredAccess(.init(roots: roots, release: { await releases.recordRelease() }))
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { mode in
            await resolved.record(mode)
            return .init(roots: roots)
        }, monitoredAccess: { await monitor.borrow() }, activityGate: .init(requiredIdleDuration: 0),
           configuration: indexingTestConfiguration)
        let file = root.appendingPathComponent("watch.txt")
        try Data("value".utf8).write(to: file)
        try await store.recordFileEvents([file], cursor: 91)
        let event = await indexer.run(mode: .incremental, trigger: .fileEvents)
        XCTAssertEqual(event, .completed(mode: .incremental, roots: 1, items: 1))
        _ = await indexer.run(mode: .incremental, trigger: .scheduled)
        _ = await indexer.run(mode: .full, trigger: .fileEvents)
        await monitor.retire()
        _ = await indexer.run(mode: .incremental, trigger: .fileEvents)
        let modes = await resolved.recordedModes()
        XCTAssertEqual(modes, [.incremental, .full, .incremental])
        let closed = await releases.releaseCount()
        XCTAssertEqual(closed, 1)
        await store.close()
    }

    func testOrderedLabelLookupPreservesDuplicateAndByteDistinctPathSlots() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        let composed = root.path + "/caf\u{e9}"
        let decomposed = root.path + "/cafe\u{301}"
        XCTAssertGreaterThan(FileSearchPathOrder.compare(composed, decomposed), 0)
        XCTAssertLessThan(FileSearchPathOrder.compare("a", "aa"), 0)
        XCTAssertEqual(FileSearchPathOrder.compare("a", "a"), 0)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let files = [composed, decomposed].enumerated().map { n, path in
            FileSearchItem(url: URL(fileURLWithPath: path), displayName: "key-\(n)", kind: .file,
                           typeDescription: "test", isHidden: false, fileSize: Int64(n + 1),
                           createdAt: stamp, modifiedAt: stamp, indexedPath: path)
        }
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(files, in: token)
        try await store.commitRootGeneration(token)
        let slots = try await store.cachedLabels(
            for: [decomposed, root.path + "/absent", composed, decomposed], root: root.path
        )
        XCTAssertEqual(slots.map { $0?.size }, [2, nil, 1, 2])
        await store.close()
    }

    func testWrappedEventIDResetsCursorWithRootInvalidationAndKeepsLaterCursor() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        try await store.recordFileEvents([], cursor: 170)
        try await store.recordFileEvents([root], cursor: 3, wrapped: true)
        let next = try await store.fileEventCursor()
        XCTAssertEqual(next, 3)
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(pending.map(\.path), [root.path])
        try await store.recordFileEvents([root], cursor: 2)
        let after = try await store.fileEventCursor()
        XCTAssertEqual(after, 3)
        await store.close()
    }
}

extension FileSearchTests {
    func testLeafBatchUpdatesTheRootCountOnceForAnEntireDelivery() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(token)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let audit = """
            CREATE TABLE count_changes(total INTEGER);
            CREATE TRIGGER count_rollup AFTER UPDATE OF indexed_files ON roots
            BEGIN INSERT INTO count_changes VALUES(NEW.indexed_files); END;
            """
        XCTAssertEqual(sqlite3_exec(db, audit, nil, nil, nil), SQLITE_OK)
        let urls = (0..<12).map { root.appendingPathComponent("batch-\($0).txt") }
        for file in urls { try Data().write(to: file) }
        try await store.recordFileEvents(urls, cursor: 1)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), configuration: indexingTestConfiguration)
        let outcome = await indexer.run(mode: .incremental, trigger: .fileEvents)
        XCTAssertEqual(outcome, .completed(mode: .incremental, roots: 12, items: 12))
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM count_changes", at: context.databaseURL), 1)
        XCTAssertEqual(try indexScalar("SELECT total FROM count_changes", at: context.databaseURL), 12)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM dirty_paths", at: context.databaseURL), 0)
        await store.close()
    }

    func testLeafBatchIsAtomicAndRetriesWithoutPartialAcknowledgements() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(token)
        let files = ["first", "second", "third"].map { item(path: root.path + "/" + $0, name: $0, kind: .file) }
        try await store.recordFileEvents(files.map(\.url), cursor: 1)
        let read = try await store.leafSnapshot(files.map(\.id), under: root.path)
        let snapshot = try XCTUnwrap(read)
        let changes = try files.enumerated().map { pos, file in
            FileSearchLeafChange(path: file.id, revision: try XCTUnwrap(snapshot.revisions[pos]), item: file)
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let fail = """
            CREATE TRIGGER fail_second BEFORE INSERT ON entries WHEN NEW.display_name = 'second'
            BEGIN SELECT RAISE(ABORT, 'simulated failure'); END;
            """
        XCTAssertEqual(sqlite3_exec(db, fail, nil, nil, nil), SQLITE_OK)
        do {
            _ = try await store.applyLeafBatch(changes, under: root.path, generation: snapshot.generation,
                                                maximumIndexedItems: 3)
            XCTFail("The failed second insert must roll back the whole batch")
        } catch is FileSearchIndexStoreError {}
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries", at: context.databaseURL), 0)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM dirty_paths", at: context.databaseURL), 3)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_second", nil, nil, nil), SQLITE_OK)
        try await store.markDirty(files[2].url)
        let handled = try await store.applyLeafBatch(changes, under: root.path, generation: snapshot.generation,
                                                      maximumIndexedItems: 3)
        XCTAssertEqual(handled, IndexSet(0..<3))
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 2, "A superseded observation must not be published")
        let remaining = try await store.dirtyPaths()
        XCTAssertEqual(remaining.map(\.path), [files[2].id])
        await store.close()
    }

    func testLeafBatchHonorsCapacityReplaysAndSupersedingGeneration() async throws {
        let context = makeContext()
        let root = context.directory
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let token = try await store.beginRootGeneration(rootURL: root)
        let files = ["added", "replay", "removed", "overflow"].map {
            item(path: root.path + "/" + $0, name: $0, kind: .file)
        }
        try await store.upsert([files[1], files[2]], in: token)
        try await store.commitRootGeneration(token)
        try await store.recordFileEvents(files.map(\.url), cursor: 1)
        let read = try await store.leafSnapshot(files.map(\.id), under: root.path)
        let snapshot = try XCTUnwrap(read)
        let changes = try files.enumerated().map { pos, file in
            FileSearchLeafChange(path: file.id, revision: try XCTUnwrap(snapshot.revisions[pos]),
                                 item: pos == 2 ? nil : file)
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let forbid = """
            CREATE TRIGGER forbid_replay BEFORE UPDATE ON entries
            BEGIN SELECT RAISE(ABORT, 'unchanged row'); END;
            """
        XCTAssertEqual(sqlite3_exec(db, forbid, nil, nil, nil), SQLITE_OK)
        let handled = try await store.applyLeafBatch(changes, under: root.path, generation: snapshot.generation,
                                                      maximumIndexedItems: 2)
        XCTAssertEqual(handled, IndexSet(0..<3))
        let remaining = try await store.dirtyPaths()
        XCTAssertEqual(remaining.map(\.path), [files[3].id])
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE display_name IN ('added','replay')",
                                       at: context.databaseURL), 2)
        let other = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(other)
        try await store.markDirty(files[0].url)
        do {
            _ = try await store.applyLeafBatch(changes, under: root.path, generation: snapshot.generation,
                                                maximumIndexedItems: 3)
            XCTFail("Stale observations must not enter a replacement generation")
        } catch FileSearchIndexStoreError.staleGeneration {}
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(pending.map(\.path), [files[0].id])
        await store.close()
    }

    func testSubtreeCommitKeepsNestedOwnerAndLaterEvents() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let root = context.directory
        let folder = root.appendingPathComponent("folder")
        let nested = folder.appendingPathComponent("other-owner")
        for url in [root, nested] {
            let token = try await store.beginRootGeneration(rootURL: url)
            try await store.commitRootGeneration(token)
        }
        let nestedLeaf = nested.appendingPathComponent("new.txt")
        let latest = folder.appendingPathComponent("later.txt")
        try await store.recordFileEvents([folder, nestedLeaf], cursor: 65)
        let token = try await store.beginComparison(rootURL: root)
        try await store.recordFileEvents([latest], cursor: 66)
        try await store.commitSubtreeGeneration(token, path: folder.path)
        let pending = try await store.dirtyPaths()
        XCTAssertEqual(Set(pending.map(\.path)), [latest.path, nestedLeaf.path])
        await store.close()
    }
}

extension FileSearchTests {
    func testBulkDirectoryMatchesLstatAndNeverFollowsLinks() throws {
        let root = makeContext().directory
        let folder = root.appendingPathComponent("子目录", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let filenames = ["ASCII.txt", ".隐藏.txt", "📂 e\u{301} #?.md", "résumé %.txt"]
        for name in filenames { try Data("Fixture".utf8).write(to: root.appendingPathComponent(name)) }
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let expected = try fm.contentsOfDirectory(atPath: root.path)
        var bulk = FileSearchBulkDirectory()
        var names: [String] = []
        var records: [String: FileSearchFileSnapshot] = [:]
        XCTAssertTrue(try bulk.read(root) { name, metadata in
            names.append(name)
            records[name] = metadata
        })
        XCTAssertEqual(names.count, expected.count)
        XCTAssertEqual(Set(names.map { Data($0.utf8) }), Set(expected.map { Data($0.utf8) }))
        XCTAssertNil(records["alias"])
        for name in filenames + [folder.lastPathComponent] {
            let row = try XCTUnwrap(records[name])
            let direct = try XCTUnwrap(FileSearchFileSnapshot(url: root.appendingPathComponent(name)))
            XCTAssertEqual(row.kind, direct.kind)
            XCTAssertEqual(row.size, direct.size)
            XCTAssertEqual(row.hiddenFlag, direct.hiddenFlag)
            XCTAssertEqual(row.created, direct.created)
            XCTAssertEqual(row.modified, direct.modified)
            XCTAssertEqual(row.changed, direct.changed)
            XCTAssertLessThanOrEqual(row.accessed, direct.accessed)
        }
        XCTAssertThrowsError(try bulk.read(link) { _, _ in XCTFail("Must not follow the link") }) { error in
            let code = (error as? POSIXError)?.code
            XCTAssertTrue(code == .ELOOP || code == .ENOTDIR)
        }
        try Data().write(to: root.appendingPathComponent("._sidecar"))
        XCTAssertFalse(try bulk.read(root) { _, _ in }, "Defer AppleDouble visibility to Foundation")
    }

    func testBulkDirectoryReadsMultipleBuffersAndRejectsIncompleteRecords() throws {
        let root = makeContext().directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefix = String(repeating: "a", count: 110)
        // More than one native buffer, even if the filesystem returns only
        // a short fixed header. No file contents need to be read.
        let names = (0..<600).map { "\(prefix)-\($0).txt" }
        for name in names { try Data().write(to: root.appendingPathComponent(name)) }
        var bulk = FileSearchBulkDirectory()
        var listed: [String] = []
        XCTAssertTrue(try bulk.read(root) { name, metadata in
            XCTAssertEqual(metadata?.size, 0)
            listed.append(name)
        })
        XCTAssertEqual(listed.sorted(), names.sorted())
        let truncated = [UInt8](repeating: 0, count: 12)
        truncated.withUnsafeBytes { XCTAssertNil(FileSearchBulkDirectory.decode($0)) }
    }
}

extension FileSearchTests {
    func testEventBatchPersistsOneRevisionAcrossCallbacksAndKeepsNestedOwners() async throws {
        let context = makeContext()
        let root = context.directory
        let parent = root.appendingPathComponent("Projects", isDirectory: true)
        let nested = parent.appendingPathComponent("Private", isDirectory: true)
        let roots = [root, nested].map { FileSearchBackgroundRoot(url: $0, scope: .files) }
        let policy = FileSearchExclusionPolicy(paths: [])
        var batch = FileSearchEventBatch(roots: roots, policy: policy)
        for id in 1...100 {
            XCTAssertFalse(batch.append([.init(path: parent.path + "/save.txt", flags: 0, id: UInt64(id))]))
        }
        var later = FileSearchEventBatch(roots: roots, policy: policy)
        later.append([.init(path: parent.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), id: 101),
                      .init(path: nested.path + "/keep.txt", flags: 0, id: 102)])
        batch.merge(later)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let pending = try XCTUnwrap(batch.drain())
        XCTAssertNil(batch.drain())
        XCTAssertFalse(pending.wrapped)
        XCTAssertEqual(pending.cursor, 102)
        XCTAssertEqual(Set(pending.paths.map(\.path)), [parent.path, nested.path + "/keep.txt"])
        try await store.recordFileEvents(pending.paths, cursor: pending.cursor, wrapped: pending.wrapped)
        XCTAssertEqual(try indexScalar("SELECT int_value FROM index_state WHERE key = 'dirty_revision'",
                                       at: context.databaseURL), 1)
        let cursor = try await store.fileEventCursor()
        XCTAssertEqual(cursor, 102)
        await store.close()
    }

    func testEventBatchRespectsWrapUrgentBundleAndStreamBoundaries() throws {
        let root = URL(fileURLWithPath: "/Fixture/Documents", isDirectory: true)
        let second = URL(fileURLWithPath: "/Fixture/Other", isDirectory: true)
        let roots = [root, second].map { FileSearchBackgroundRoot(url: $0, scope: .files) }
        var batch = FileSearchEventBatch(roots: roots, policy: .init(paths: []))
        XCTAssertFalse(batch.append([.init(path: root.path + "/.build/skip", flags: 0, id: 91)]))
        XCTAssertNil(batch.drain())
        XCTAssertFalse(batch.append([.init(path: root.path + "/sub", flags: 0, id: 92)]))
        XCTAssertTrue(batch.append([.init(path: root.path + "/sub/Unit.app/Contents/Info.plist",
                                          flags: 0, id: 93)]))
        let urgent = try XCTUnwrap(batch.drain())
        XCTAssertEqual(urgent.applicationPaths, [root.path + "/sub/Unit.app"])
        XCTAssertEqual(Set(urgent.paths.map(\.path)), [root.path + "/sub", root.path + "/sub/Unit.app"])
        XCTAssertFalse(batch.append([.init(path: root.path + "/pending", flags: 0, id: 94)]))
        var later = FileSearchEventBatch(roots: roots, policy: .init(paths: []))
        XCTAssertTrue(later.append([
            .init(path: root.path, flags: UInt32(kFSEventStreamEventFlagEventIdsWrapped), id: 1),
            .init(path: root.path + "/new", flags: 0, id: 2)
        ]))
        batch.merge(later)
        let wrapped = try XCTUnwrap(batch.drain())
        XCTAssertTrue(wrapped.wrapped)
        XCTAssertEqual(wrapped.cursor, 2)
        XCTAssertEqual(Set(wrapped.paths.map(\.path)), [root.path, second.path])
        XCTAssertTrue(batch.append([.init(path: root.path, flags: UInt32(kFSEventStreamEventFlagRootChanged), id: 3)]))
        let moved = try XCTUnwrap(batch.drain())
        XCTAssertEqual(moved.paths.map(\.path), [root.path])
        XCTAssertFalse(moved.wrapped)
        XCTAssertTrue(batch.append([.init(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped), id: 4)]))
        XCTAssertEqual(Set(try XCTUnwrap(batch.drain()).paths.map(\.path)), [root.path, second.path])
    }

    func testEventBatchCapacityFlushesAllPathsWithoutBroadeningTheScan() throws {
        let root = URL(fileURLWithPath: "/Fixture/Documents", isDirectory: true)
        var batch = FileSearchEventBatch(roots: [.init(url: root, scope: .files)], policy: .init(paths: []))
        let count = FileSearchBackgroundIndexerConfiguration.standard.dirtyPathLimit
        let events: [FileSearchFileEvent] = (0...count).map {
            .init(path: root.path + "/file\($0)", flags: 0, id: UInt64($0))
        }
        XCTAssertTrue(batch.append(events))
        let delivery = try XCTUnwrap(batch.drain())
        XCTAssertEqual(Set(delivery.paths.map(\.path)), Set(events.map(\.path)))
        XCTAssertEqual(delivery.cursor, UInt64(count))
    }

    func testMonitoredAuditRotatesOneStaleRootAcrossRestartsWithoutAdvancingGlobalFullDate() async throws {
        let context = makeContext()
        let roots = ["A", "B"].map {
            FileSearchBackgroundRoot(url: context.directory.appendingPathComponent($0, isDirectory: true), scope: .files)
        }
        let suite = "PEEK-Rotation-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        let old = Date().timeIntervalSince1970 - config.fullIndexInterval - 1000
        UserDefaults(suiteName: suite)?.set(old, forKey: config.lastFullIndexDefaultsKey)
        let initial = FileSearchIndexStore(databaseURL: context.databaseURL)
        for root in roots {
            try FileManager.default.createDirectory(at: root.url, withIntermediateDirectories: true)
            let token = try await initial.beginRootGeneration(rootURL: root.url)
            try await initial.commitRootGeneration(token)
            try Data([1]).write(to: root.url.appendingPathComponent("unseen.txt"))
        }
        await initial.close()
        var sql: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &sql), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sql, "UPDATE roots SET last_success=\(old)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(sql)
        for i in 1...3 {
            let store = FileSearchIndexStore(databaseURL: context.databaseURL)
            let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { _ in
                .init(roots: roots)
            }, auditRoots: { try await store.rootStatuses() },
               activityGate: .init(), indexerConfiguration: indexingTestConfiguration,
               coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            await coordinator.setEventMonitoringAvailable(true)
            let result = await coordinator.runNow()
            if i <= roots.count {
                XCTAssertEqual(result, .completed(mode: .full, roots: 1, items: 2))
            } else {
                XCTAssertEqual(result, .noChanges)
            }
            let statuses = try await store.rootStatuses()
            XCTAssertEqual(statuses.filter { ($0.lastSuccessfulIndexAt?.timeIntervalSince1970 ?? 0) > old + 1 }.count,
                           min(i, roots.count))
            XCTAssertEqual(UserDefaults(suiteName: suite)?.double(forKey: config.lastFullIndexDefaultsKey), old)
            await store.close()
        }
    }
}

extension FileSearchTests {
    func testPrebatchedEventStartsWithoutPayingTheCoalescingDelayTwice() async throws {
        let context = makeContext()
        let root = context.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let initial = try await store.beginRootGeneration(rootURL: root)
        try await store.commitRootGeneration(initial)
        let suite = "PEEK-Prebatched-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        var config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        config.fileEventDelay = .seconds(30)
        let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(), indexerConfiguration: indexingTestConfiguration,
           coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let firstDelay = await coordinator.eventIngestDelay()
        XCTAssertEqual(firstDelay, .seconds(30))
        let file = root.appendingPathComponent("gone.txt")
        try await store.recordFileEvents([file], cursor: 10)
        await coordinator.start()
        await coordinator.fileEventsDidArrive(prebatched: true)
        let deadline = Date(timeIntervalSinceNow: 5)
        while try await store.dirtyRevision(for: file.path) != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await coordinator.stop()
        let remaining = try await store.dirtyPaths()
        XCTAssertTrue(remaining.isEmpty)
        await store.close()
    }

    func testStartupPrioritizesReplayWhenPeriodicAuditIsDueAndStreamIsOpening() async throws {
        let context = makeContext()
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let initial = try await store.beginRootGeneration(rootURL: context.directory)
        try await store.commitRootGeneration(initial)
        let suite = "PEEK-WatchOpening-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 1)
        UserDefaults(suiteName: suite)?.set(Date().timeIntervalSince1970 - config.fullIndexInterval - 10,
                                            forKey: config.lastFullIndexDefaultsKey)
        let modes = FileSearchIndexModeRecorder()
        let acquired = expectation(description: "Startup reconciles roots")
        let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { mode in
            await modes.record(mode)
            acquired.fulfill()
            throw CancellationError()
        }, auditRoots: { try await store.rootStatuses() }, activityGate: .init(),
           indexerConfiguration: indexingTestConfiguration, coordinatorConfiguration: config,
           userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await coordinator.start()
        await fulfillment(of: [acquired], timeout: 5)
        await coordinator.stop()
        let recorded = await modes.recordedModes()
        XCTAssertEqual(recorded, [.incremental])
        await store.close()
    }
}

extension FileSearchTests {
    func testRootAuditsRotatePastBusyAndDelayedRootsAndYieldToNewRootRecovery() async throws {
        let context = makeContext()
        let roots = ["Owner", "Owner/Busy", "Healthy", "Delayed", "New"].map {
            FileSearchBackgroundRoot(url: context.directory.appendingPathComponent($0, isDirectory: true), scope: .files)
        }
        let suite = "PEEK-AuditFairness-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        let old = Date().timeIntervalSince1970 - config.fullIndexInterval - 1000
        UserDefaults(suiteName: suite)?.set(old, forKey: config.lastFullIndexDefaultsKey)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        for (i, root) in roots.enumerated() {
            try FileManager.default.createDirectory(at: root.url, withIntermediateDirectories: true)
            let token = try await store.beginRootGeneration(rootURL: root.url)
            if i < 3 { try await store.commitRootGeneration(token) }
            else { try await store.abortRootGeneration(token) }
        }
        var sql: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &sql), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sql, "UPDATE roots SET last_success=\(old) WHERE active_generation IS NOT NULL",
                                    nil, nil, nil), SQLITE_OK)
        sqlite3_close(sql)
        // Simulate interruption between BEGIN and the first durable checkpoint.
        _ = try await store.beginComparison(rootURL: roots[2].url)
        try await store.deferRetry(roots[3].url)
        let busy = roots[1].url.appendingPathComponent("changed.txt")
        try Data([1]).write(to: busy)
        try await store.markDirty(busy)
        let coordinator = FileSearchIndexCoordinator(sink: store, rootProvider: { _ in
            .init(roots: roots)
        }, auditRoots: { try await store.rootStatuses() },
           activityGate: .init(), indexerConfiguration: indexingTestConfiguration,
           coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await coordinator.setEventMonitoringAvailable(true)
        let first = await coordinator.runNow()
        guard case .completed(.full, 1, _) = first else { return XCTFail("Clean audit blocked: \(first)") }
        let second = await coordinator.runNow()
        guard case .completed(.incremental, _, _) = second else { return XCTFail("New root starved: \(second)") }
        let added = try await store.hasUnindexedRoots([roots[4].url])
        XCTAssertFalse(added)
        try await store.markDirty(busy)
        let third = await coordinator.runNow()
        guard case .completed(.full, 1, _) = third else { return XCTFail("Second audit blocked: \(third)") }
        let statuses = try await store.rootStatuses()
        let audited = Set(statuses.filter { ($0.lastSuccessfulIndexAt?.timeIntervalSince1970 ?? 0) > old + 1 }
            .map(\.rootPath))
        XCTAssertEqual(audited, [roots[0].url.path, roots[2].url.path, roots[4].url.path])
        let dirty = try await store.dirtyPaths()
        XCTAssertEqual(Set(dirty.map(\.path)), [busy.path, roots[3].url.path])
        await store.close()
    }

    func testApplicationInterruptingOneAuditResumesOnlyItsCheckpoint() async throws {
        let context = makeContext()
        let suite = "PEEK-AuditPreemption-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let first = context.directory.appendingPathComponent("Audit", isDirectory: true)
        let second = context.directory.appendingPathComponent("Other", isDirectory: true)
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        for root in [first, second] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let token = try await store.beginRootGeneration(rootURL: root)
            try await store.commitRootGeneration(token)
        }
        for i in 0..<40 { try Data().write(to: first.appendingPathComponent("sample-\(i)")) }
        var config = FileSearchIndexCoordinatorConfiguration(schedulerIdentifier: suite, firstRunDelay: 120)
        config.fileEventDelay = .milliseconds(30)
        let old = Date().timeIntervalSince1970 - config.fullIndexInterval - 1000
        UserDefaults(suiteName: suite)?.set(old, forKey: config.lastFullIndexDefaultsKey)
        var sql: OpaquePointer?
        XCTAssertEqual(sqlite3_open(context.databaseURL.path, &sql), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sql, "UPDATE roots SET last_success=\(old) WHERE root_path LIKE '%/Audit'",
                                    nil, nil, nil), SQLITE_OK)
        sqlite3_close(sql)
        let modes = FileSearchIndexModeRecorder()
        let checkpoint = expectation(description: "Audit has a durable cursor")
        let sink = ObservingBackgroundIndexSink(store: store, afterUpsert: { token in
            if token.rootPath == first.path, await modes.recordedModes() == [.full] {
                checkpoint.fulfill()
                try await Task.sleep(for: .seconds(15))
            }
        })
        var indexing = indexingTestConfiguration
        indexing.initialMicroBatchSize = 32
        let coordinator = FileSearchIndexCoordinator(sink: sink, rootProvider: { mode in
            await modes.record(mode)
            return .init(roots: [.init(url: first, scope: .files), .init(url: second, scope: .files)])
        }, auditRoots: { try await store.rootStatuses() },
           activityGate: .init(requiredIdleDuration: 0), indexerConfiguration: indexing,
           coordinatorConfiguration: config, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await coordinator.setEventMonitoringAvailable(true)
        await coordinator.start()
        let running = Task { await coordinator.runNow() }
        await fulfillment(of: [checkpoint], timeout: 5)
        let app = second.appendingPathComponent("Gone.app")
        try await store.markDirty(app)
        await coordinator.fileEventsDidArrive(applicationPaths: [app.path])
        let interrupted = await running.value
        XCTAssertEqual(interrupted, .deferred)
        let deadline = Date(timeIntervalSinceNow: 5)
        while try await !store.dirtyPaths().isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await coordinator.stop()
        let recorded = await modes.recordedModes()
        XCTAssertEqual(recorded, [.full, .incremental, .incremental])
        let remaining = try await store.dirtyPaths()
        XCTAssertTrue(remaining.isEmpty)
        let count = try await store.committedItemCount()
        XCTAssertEqual(count, 41)
        XCTAssertEqual(UserDefaults(suiteName: suite)?.double(forKey: config.lastFullIndexDefaultsKey), old)
        await store.close()
    }
}

extension FileSearchTests {
    func testOrderedScanSealsOnlyVerifiedSpansAcrossReopenAndByteOrderGaps() async throws {
        let ctx = makeContext()
        let root = ctx.directory
        let store = FileSearchIndexStore(databaseURL: ctx.databaseURL)
        let rows = ["a", "a-b", "a/x", "a/y", "b", "c", "d", "end"].map {
            item(path: root.path + "/" + $0, name: $0, kind: .file)
        }
        let seed = try await store.beginRootGeneration(rootURL: root)
        try await store.upsert(rows, in: seed)
        try await store.commitRootGeneration(seed)
        let token = try await store.beginComparison(rootURL: root)
        // a-b sorts before a/x in SQLite. Omitting a-b must split the proof.
        var window = try await store.scanWindow([rows[0].id, rows[2].id], token: token)
        XCTAssertEqual(window.spans.count, 2)
        let checkpoint = FileSearchScanCheckpoint(
            token: token, target: root.path, scope: FileSearchBackgroundRootScope.files.rawValue,
            excludedSubtrees: [], exclusions: .init(paths: []), lastPath: rows[2].id,
            descend: false, indexed: 2, statistics: .init(indexedFiles: 2),
            coverage: window.spans.popLast(), hasChangesTable: true)
        try await store.stageChanges([], window: window, checkpoint: checkpoint)
        await store.close()
        let resumed = FileSearchIndexStore(databaseURL: ctx.databaseURL)
        let saved = try await resumed.checkpoint(forRoot: root.path)
        XCTAssertEqual(saved?.coverage?.first, rows[2].id)
        let tail = try await resumed.scanWindow([rows[6].id, rows[3].id, rows[4].id],
                                               token: token, continuing: saved?.coverage)
        XCTAssertEqual(tail.spans.count, 2)
        XCTAssertEqual(tail.spans.first?.last, rows[4].id)
        try await resumed.stageChanges([], window: tail, checkpoint: nil)
        try await resumed.commitRootGeneration(token)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries", at: ctx.databaseURL), 5)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE display_name IN ('a-b','c','end')",
                                       at: ctx.databaseURL), 0)
        await resumed.close()
    }

    func testDiffPublishesMetadataWithoutReindexAndRollsBackEveryTable() async throws {
        let ctx = makeContext()
        let root = ctx.directory
        let store = FileSearchIndexStore(databaseURL: ctx.databaseURL)
        let seed = try await store.beginRootGeneration(rootURL: root)
        let file = item(path: root.path + "/one", name: "one", kind: .file)
        let second = item(path: root.path + "/two", name: "two", kind: .file)
        try await store.upsert([file], in: seed)
        try await store.commitRootGeneration(seed)
        let token = try await store.beginComparison(rootURL: root)
        let window = try await store.scanWindow([file.id, second.id], token: token)
        let patch = FileSearchMetadataChange(path: file.id, type: "text", hidden: false, size: 42,
                                              created: nil, modified: nil, opened: Date(timeIntervalSince1970: 33))
        try await store.stageChanges([.metadata(patch),.replace(second)], window: window, checkpoint: nil)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries", at: ctx.databaseURL), 1)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(ctx.databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TRIGGER no_reinsert BEFORE INSERT ON entries WHEN NEW.display_name='one'
            BEGIN SELECT RAISE(ABORT,'unchanged search keys'); END;
            CREATE TRIGGER no_move BEFORE UPDATE OF generation,normalized_name ON entries WHEN OLD.display_name='one'
            BEGIN SELECT RAISE(ABORT,'metadata moved'); END;
            CREATE TRIGGER fail_publish BEFORE DELETE ON scan_changes
            BEGIN SELECT RAISE(ABORT,'forced rollback'); END;
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        do { try await store.commitRootGeneration(token); XCTFail("failed publication committed") }
        catch is FileSearchIndexStoreError {}
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE file_size=42 OR display_name='two'",
                                       at: ctx.databaseURL), 0)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_changes", at: ctx.databaseURL), 2)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_publish", nil, nil, nil), SQLITE_OK)
        try await store.commitRootGeneration(token)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE (file_size=42 AND last_opened_at=33) OR display_name='two'",
                                       at: ctx.databaseURL), 2)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_changes", at: ctx.databaseURL), 0)
        await store.close()
    }

    func testForegroundDeleteWinsAgainstPrefetchedBatchAndReconcilesRootCounts() async throws {
        let ctx = makeContext()
        let root = ctx.directory
        let writer = FileSearchIndexStore(databaseURL: ctx.databaseURL)
        let ui = FileSearchIndexStore(databaseURL: ctx.databaseURL)
        let seed = try await writer.beginRootGeneration(rootURL: root)
        let file = item(path: root.path + "/outdated", name: "outdated", kind: .file)
        try await writer.upsert([file], in: seed)
        try await writer.commitRootGeneration(seed)
        let token = try await writer.beginComparison(rootURL: root)
        let window = try await writer.scanWindow([file.id], token: token)
        try await ui.removePath(file.url)
        try await writer.stageChanges([.replace(file)], window: window, checkpoint: nil)
        try await writer.commitRootGeneration(token, statistics: .init(indexedFiles: 1))
        let n = try await writer.committedItemCount()
        let pending = try await writer.dirtyRevision(for: file.id)
        XCTAssertEqual(n, 0)
        XCTAssertNotNil(pending)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries", at: ctx.databaseURL), 0)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM scan_overrides", at: ctx.databaseURL), 0)
        await writer.close()
        await ui.close()
    }
}

extension FileSearchTests {
    func testDirectoryDeltaUpdatesCountsAndSearchAcrossDeletionRenameAndKindChange() async throws {
        let context = makeContext()
        let fm = FileManager.default
        let root = context.directory
        let subdir = root.appendingPathComponent("module", isDirectory: true)
        let a = subdir.appendingPathComponent("a", isDirectory: true)
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        let old = a.appendingPathComponent("old.txt")
        let gap = subdir.appendingPathComponent("a-b")
        let gone = subdir.appendingPathComponent("a.c")
        let kept = subdir.appendingPathComponent("a+keep")
        let new = subdir.appendingPathComponent("新名称.txt")
        for file in [old, gap, gone, kept] { try Data("abc".utf8).write(to: file) }
        let store = FileSearchIndexStore(databaseURL: context.databaseURL)
        let indexer = FileSearchBackgroundIndexer(sink: store, rootProvider: { _ in
            .init(roots: [.init(url: root, scope: .files)])
        }, activityGate: .init(requiredIdleDuration: 0), configuration: indexingTestConfiguration,
           initialIndexProgress: .init())
        let full = await indexer.run(mode: .full)
        guard case .completed = full else { return XCTFail("initial: \(full)") }
        try fm.moveItem(at: old, to: new)
        try fm.removeItem(at: gone)
        try fm.removeItem(at: gap)
        try fm.createDirectory(at: gap, withIntermediateDirectories: false)
        try Data("more contents".utf8).write(to: kept)
        try await store.recordFileEvents([subdir], cursor: 7)
        let changed = await indexer.run(mode: .incremental, trigger: .fileEvents)
        guard case .completed = changed else { return XCTFail("delta: \(changed)") }
        let state = try await store.metadata()
        XCTAssertEqual(state.statistics.indexedFiles, 2)
        XCTAssertEqual(state.statistics.indexedFolders, 4)
        let found = try await store.query(.init(query: "新名称", includeHidden: true))
        XCTAssertTrue(found.results.contains { $0.item.id == new.standardizedFileURL.path })
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE display_name IN ('old.txt','a.c')",
                                       at: context.databaseURL), 0)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM entries WHERE file_size=13 AND display_name='a+keep'",
                                       at: context.databaseURL), 1)
        XCTAssertEqual(try indexScalar("SELECT count(*) FROM dirty_paths", at: context.databaseURL), 0)
        await store.close()
    }
}

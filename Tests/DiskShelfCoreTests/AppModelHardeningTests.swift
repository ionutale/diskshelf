import XCTest
import DiskShelfCore
@testable import DiskShelf

/// Thread-safe SMB mounter that can block the next availability mount so tests can
/// observe AppModel's in-flight guards while execution is suspended off the main actor.
private final class BlockingSMBMounter: SMBMounting, @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var _availabilityMounts = 0
    private var _mounts = 0
    private var _unmounts = 0
    private var _didEnterBlockedMount = false
    private var _blockNextAvailabilityMount = false
    private var _blockNextMount = false
    private let release = DispatchSemaphore(value: 0)

    init(root: URL) {
        self.root = root
    }

    var availabilityMounts: Int {
        lock.lock(); defer { lock.unlock() }; return _availabilityMounts
    }
    var mounts: Int {
        lock.lock(); defer { lock.unlock() }; return _mounts
    }
    var unmounts: Int {
        lock.lock(); defer { lock.unlock() }; return _unmounts
    }
    var didEnterBlockedMount: Bool {
        lock.lock(); defer { lock.unlock() }; return _didEnterBlockedMount
    }

    func blockNextAvailabilityMount() {
        lock.lock()
        _blockNextAvailabilityMount = true
        lock.unlock()
    }

    func blockNextRegularMount() {
        lock.lock()
        _blockNextMount = true
        lock.unlock()
    }

    func releaseBlockedMount() {
        release.signal()
    }

    func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        lock.lock()
        _mounts += 1
        let shouldBlock = _blockNextMount
        if shouldBlock {
            _blockNextMount = false
            _didEnterBlockedMount = true
        }
        lock.unlock()
        if shouldBlock {
            release.wait()
        }
        return root
    }

    func mountForAvailability(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        lock.lock()
        _availabilityMounts += 1
        let shouldBlock = _blockNextAvailabilityMount
        if shouldBlock {
            _blockNextAvailabilityMount = false
            _didEnterBlockedMount = true
        }
        lock.unlock()
        if shouldBlock {
            release.wait()
        }
        return root
    }

    @discardableResult
    func unmount(_ mountPoint: URL) -> Bool {
        lock.lock()
        _unmounts += 1
        lock.unlock()
        return true
    }
}

@MainActor
final class AppModelHardeningTests: IsolatedTestCase {
    private func makeTempDir(prefix: String = "DiskShelfAppModel") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func insertSMBVolume(store: LibraryStore) async throws -> Volume {
        try await store.insertVolume(Volume(
            kind: .smb,
            name: "NAS",
            identityKey: VolumeIdentity.smbIdentity(host: "nas.local", share: "Media"),
            endpoint: VolumeIdentity.smbEndpoint(host: "nas.local", share: "Media"),
            username: nil
        ))
    }

    private func insertDeleteAction(store: LibraryStore, volume: Volume, root: URL, relativePath: String) async throws -> ScheduledAction {
        let scan = try LocalScanner.scan(rootURL: root)
        let entry = try XCTUnwrap(scan.entries.first { $0.relativePath == relativePath })
        return try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: entry.relativePath,
            fingerprint: ActionFingerprint(entry: entry)
        ))
    }

    private func waitForBlockedMount(_ mounter: BlockingSMBMounter) async -> Bool {
        for _ in 0..<1000 {
            if mounter.didEnterBlockedMount { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    func testTableSortOrderSortsVisibleEntriesBySelectedColumn() throws {
        let dir = try makeTempDir(prefix: "DiskShelfSort")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let model = AppModel(store: store, credentialStore: InMemoryCredentialStore(), mounter: BlockingSMBMounter(root: dir))
        model.entries = [
            Entry(relativePath: "small.txt", parentPath: "", name: "small.txt", depth: 1, entryType: .file, kind: "File", logicalSize: 10, modifiedAt: Date(timeIntervalSince1970: 300)),
            Entry(relativePath: "large.txt", parentPath: "", name: "large.txt", depth: 1, entryType: .file, kind: "File", logicalSize: 300, modifiedAt: Date(timeIntervalSince1970: 100)),
            Entry(relativePath: "medium.txt", parentPath: "", name: "medium.txt", depth: 1, entryType: .file, kind: "File", logicalSize: 100, modifiedAt: Date(timeIntervalSince1970: 200))
        ]

        model.sortOrder = [KeyPathComparator(\.logicalSize, order: .forward)]
        XCTAssertEqual(model.sortedEntries.map(\.name), ["small.txt", "medium.txt", "large.txt"])
        model.sortOrder = [KeyPathComparator(\.logicalSize, order: .reverse)]
        XCTAssertEqual(model.sortedEntries.map(\.name), ["large.txt", "medium.txt", "small.txt"])

        model.sortOrder = [KeyPathComparator(\.modifiedSortValue, order: .forward)]
        XCTAssertEqual(model.sortedEntries.map(\.name), ["large.txt", "medium.txt", "small.txt"])
        model.sortOrder = [KeyPathComparator(\.name, order: .reverse)]
        XCTAssertEqual(model.sortedEntries.map(\.name), ["small.txt", "medium.txt", "large.txt"])
    }

    func testSelectingVolumeChoosesLatestSnapshotAndPreservesCurrentSnapshotOnReclick() async throws {
        let dir = try makeTempDir(prefix: "DiskShelfSidebar")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "Disk", identityKey: "local:sidebar", endpoint: dir.path))
        _ = try await store.createSnapshot(volumeID: volume.id, entries: [], scannedAt: Date(timeIntervalSince1970: 1000))
        let latest = try await store.createSnapshot(volumeID: volume.id, entries: [], scannedAt: Date(timeIntervalSince1970: 2000))
        let snapshots = try await store.snapshots(volumeID: volume.id)
        XCTAssertEqual(snapshots.map(\.id).first, latest.id)

        let model = AppModel(store: store, credentialStore: InMemoryCredentialStore(), mounter: BlockingSMBMounter(root: dir))
        model.volumes = [volume]
        model.snapshotsByVolume = [volume.id: snapshots]

        await model.selectVolume(volume)
        XCTAssertEqual(model.selectedVolumeID, volume.id)
        XCTAssertEqual(model.selectedSnapshotID, latest.id)

        let older = try XCTUnwrap(snapshots.last)
        await model.selectSnapshot(older)
        XCTAssertEqual(model.selectedSnapshotID, older.id)
        // Clicking the already-selected disk keeps the older Snapshot the user chose.
        await model.selectVolume(volume)
        XCTAssertEqual(model.selectedSnapshotID, older.id)
    }

    func testConcurrentSingleApprovalsExecuteOnlyOnceAndExcludeInFlightAction() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir(prefix: "DiskShelfAppModelDB")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("delete me".utf8).write(to: root.appendingPathComponent("old.txt"))
        let store = try LibraryStore(path: dbDir.appendingPathComponent("library.sqlite").path)
        let volume = try await insertSMBVolume(store: store)
        let action = try await insertDeleteAction(store: store, volume: volume, root: root, relativePath: "old.txt")

        let mounter = BlockingSMBMounter(root: root)
        mounter.blockNextAvailabilityMount()
        let model = AppModel(store: store, credentialStore: InMemoryCredentialStore(), mounter: mounter)
        model.volumes = [volume]
        model.scheduledActions = [action]
        model.volumeAvailability[volume.id] = .online
        XCTAssertEqual(model.readyPendingScheduledActions.map(\.id), [action.id])

        let first = Task { await model.approveScheduledAction(action) }
        let entered = await waitForBlockedMount(mounter)
        XCTAssertTrue(entered, "First approval should reach the availability mount")
        XCTAssertTrue(model.isScheduledActionInFlight(action))
        XCTAssertTrue(model.isApprovingScheduledAction)
        XCTAssertTrue(model.readyPendingScheduledActions.isEmpty)
        XCTAssertFalse(model.canApproveScheduledAction(action))

        // A second approval while the first is still in flight must no-op before touching the backend.
        await model.approveScheduledAction(action)
        XCTAssertEqual(mounter.availabilityMounts, 1)

        // Prevent a post-action rescan from outliving the test's temporary directory.
        model.volumeAvailability[volume.id] = .offline(reason: "test cleanup")
        mounter.releaseBlockedMount()
        await first.value

        XCTAssertFalse(model.isScheduledActionInFlight(action))
        XCTAssertFalse(model.isApprovingScheduledAction)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("old.txt").path))
        XCTAssertEqual(mounter.availabilityMounts, 1)
        XCTAssertEqual(mounter.mounts, 1)
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(model.scheduledActions.first?.status, .completed)
    }

    func testApproveAllSetsBatchFlagBeforeAwaitAndBlocksConcurrentSingleApproval() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir(prefix: "DiskShelfAppModelDB")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("one".utf8).write(to: root.appendingPathComponent("one.txt"))
        try Data("two".utf8).write(to: root.appendingPathComponent("two.txt"))
        let store = try LibraryStore(path: dbDir.appendingPathComponent("library.sqlite").path)
        let volume = try await insertSMBVolume(store: store)
        let firstAction = try await insertDeleteAction(store: store, volume: volume, root: root, relativePath: "one.txt")
        let secondAction = try await insertDeleteAction(store: store, volume: volume, root: root, relativePath: "two.txt")

        let mounter = BlockingSMBMounter(root: root)
        mounter.blockNextAvailabilityMount()
        let model = AppModel(store: store, credentialStore: InMemoryCredentialStore(), mounter: mounter)
        model.volumes = [volume]
        model.scheduledActions = [firstAction, secondAction]
        model.volumeAvailability[volume.id] = .online
        XCTAssertEqual(model.readyPendingScheduledActions.map(\.id), [firstAction.id, secondAction.id])

        let batch = Task { await model.approveAllReadyScheduledActions() }
        let entered = await waitForBlockedMount(mounter)
        XCTAssertTrue(entered)
        XCTAssertTrue(model.isRunningScheduledActionBatch)
        XCTAssertTrue(model.isApprovingScheduledAction)
        XCTAssertTrue(model.readyPendingScheduledActions.isEmpty)

        // A single approval cannot interleave with the running batch.
        await model.approveScheduledAction(secondAction)
        XCTAssertEqual(mounter.availabilityMounts, 1)

        // Cancelling a still-pending later action must work during a batch (it then gets skipped).
        await model.cancelScheduledAction(secondAction)
        // Prevent a post-action rescan from outliving the test's temporary directory.
        model.volumeAvailability[volume.id] = .offline(reason: "test cleanup")
        mounter.releaseBlockedMount()
        await batch.value

        XCTAssertFalse(model.isRunningScheduledActionBatch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("one.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("two.txt").path))
        let storedFirstRaw = try await store.scheduledAction(id: firstAction.id)
        let storedSecondRaw = try await store.scheduledAction(id: secondAction.id)
        let storedFirst = try XCTUnwrap(storedFirstRaw)
        let storedSecond = try XCTUnwrap(storedSecondRaw)
        XCTAssertEqual(storedFirst.status, .completed)
        XCTAssertEqual(storedSecond.status, .cancelled)
        XCTAssertEqual(mounter.availabilityMounts, 1)
    }

    func testInFlightRefreshCanBeInvalidatedAndCannotApplyStaleOutcome() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir(prefix: "DiskShelfAppModelDB")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("live".utf8).write(to: root.appendingPathComponent("live.txt"))
        let store = try LibraryStore(path: dbDir.appendingPathComponent("library.sqlite").path)
        let volume = try await insertSMBVolume(store: store)
        let action = try await insertDeleteAction(store: store, volume: volume, root: root, relativePath: "live.txt")

        let mounter = BlockingSMBMounter(root: root)
        mounter.blockNextRegularMount()
        let model = AppModel(store: store, credentialStore: InMemoryCredentialStore(), mounter: mounter)
        model.volumes = [volume]
        model.scheduledActions = [action]
        model.volumeAvailability[volume.id] = .online

        let refresh = Task { await model.refreshScheduledActionChecks() }
        let entered = await waitForBlockedMount(mounter)
        XCTAssertTrue(entered)
        XCTAssertTrue(model.isCheckingScheduledActionSources)
        XCTAssertFalse(model.canApproveScheduledAction(action))

        // Cancelling invalidates the in-flight refresh and starts a fresh one for the cancelled state.
        await model.cancelScheduledAction(action)
        model.missingScheduledActionIDs = [12_345]
        mounter.releaseBlockedMount()
        await refresh.value

        XCTAssertFalse(model.isCheckingScheduledActionSources)
        XCTAssertEqual(model.missingScheduledActionIDs, [12_345], "Stale refresh results must not be applied")
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .cancelled)
        XCTAssertEqual(model.scheduledActions.first?.status, .cancelled)
    }

    func testRescanEnqueueSkipsOfflineAndDeduplicatesAndPostBatchRescanRunsOnce() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir(prefix: "DiskShelfAppModelDB")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("first".utf8).write(to: root.appendingPathComponent("one.txt"))
        try Data("second".utf8).write(to: root.appendingPathComponent("two.txt"))
        let store = try LibraryStore(path: dbDir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Local",
            identityKey: "local:rescan",
            endpoint: root.path
        ))
        let scan = try LocalScanner.scan(rootURL: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scan.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        func action(path: String) throws -> ScheduledAction {
            let entry = entries.first { $0.relativePath == path }!
            return ScheduledAction(
                kind: .delete,
                sourceVolumeID: volume.id,
                sourceRelativePath: entry.relativePath,
                sourceSnapshotID: snapshot.id,
                fingerprint: ActionFingerprint(entry: entry)
            )
        }
        let firstAction = try await store.insertScheduledAction(try action(path: "one.txt"))
        let secondAction = try await store.insertScheduledAction(try action(path: "two.txt"))

        let model = AppModel(store: store, credentialStore: InMemoryCredentialStore(), mounter: BlockingSMBMounter(root: root))
        model.volumes = [volume]
        model.snapshotsByVolume = [volume.id: [snapshot]]
        model.scheduledActions = [firstAction, secondAction]
        model.volumeAvailability[volume.id] = .offline(reason: "test offline")

        await model.enqueueRescans(for: [volume.id, volume.id])
        try await Task.sleep(nanoseconds: 100_000_000)
        let snapshotsAfterOffline = try await store.snapshots(volumeID: volume.id)
        XCTAssertEqual(snapshotsAfterOffline.count, 1)
        XCTAssertNil(model.scanStatus)

        // Multiple enqueue requests for the same online Volume coalesce to one Scan.
        model.volumeAvailability[volume.id] = .online
        await model.enqueueRescans(for: [volume.id, volume.id])
        await model.enqueueRescans(for: [volume.id])
        var reachedSecondSnapshot = false
        for _ in 0..<300 {
            let snapshots = try await store.snapshots(volumeID: volume.id)
            if snapshots.count >= 2 {
                reachedSecondSnapshot = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(reachedSecondSnapshot)
        try await Task.sleep(nanoseconds: 150_000_000)
        let afterManualRescan = try await store.snapshots(volumeID: volume.id)
        XCTAssertEqual(afterManualRescan.count, 2)

        // Approve All Ready on two actions for the same Volume rescans it exactly once afterward.
        model.snapshotsByVolume = [volume.id: afterManualRescan]
        model.scheduledActions = try await store.scheduledActions()
        model.volumeAvailability[volume.id] = .online
        await model.approveAllReadyScheduledActions()
        var reachedThirdSnapshot = false
        for _ in 0..<300 {
            let snapshots = try await store.snapshots(volumeID: volume.id)
            if snapshots.count >= 3 {
                reachedThirdSnapshot = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(reachedThirdSnapshot)
        try await Task.sleep(nanoseconds: 250_000_000)
        let finalSnapshots = try await store.snapshots(volumeID: volume.id)
        XCTAssertEqual(finalSnapshots.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("one.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("two.txt").path))
    }
}

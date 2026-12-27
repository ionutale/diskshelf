import XCTest
@testable import DiskShelfCore

final class ScheduledActionExecutorTests: IsolatedTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfActions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func scan(root: URL) throws -> ScanResult {
        try LocalScanner.scan(rootURL: root)
    }

    private func insertVolume(store: LibraryStore, root: URL, kind: VolumeKind = .folder, name: String = "Test Volume") async throws -> Volume {
        try await store.insertVolume(Volume(kind: kind, name: name, identityKey: "local:\(UUID().uuidString)", endpoint: root.path))
    }

    private func schedule(
        store: LibraryStore,
        kind: ScheduledActionKind = .delete,
        entry: Entry,
        snapshot: Snapshot,
        volume: Volume,
        notBefore: Date? = nil
    ) async throws -> ScheduledAction {
        let action = ScheduledAction(
            kind: kind,
            sourceVolumeID: volume.id,
            sourceRelativePath: entry.relativePath,
            sourceSnapshotID: snapshot.id,
            sourceSnapshotScannedAt: snapshot.scannedAt,
            fingerprint: ActionFingerprint(entry: entry),
            notBefore: notBefore
        )
        return try await store.insertScheduledAction(action)
    }

    private func localFactory() -> ScheduledActionExecutor.BackendFactory {
        { volume in
            MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
        }
    }

    // MARK: - Approve / execute / rescan

    func testMatchingFileDeleteCompletesAndRecordsHistory() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let target = root.appendingPathComponent("Hello.txt")
        try Data("hello".utf8).write(to: target)

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let result = try scan(root: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: result.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Hello.txt" })

        let action = try await schedule(store: store, entry: entry, snapshot: snapshot, volume: volume)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertNotNil(execution.action.approvedAt)
        XCTAssertNotNil(execution.action.startedAt)
        XCTAssertNotNil(execution.action.completedAt)
        XCTAssertNil(execution.action.errorMessage)
        XCTAssertEqual(execution.action.resultMessage, "Permanently deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        let stored = try await store.scheduledAction(id: action.id)
        XCTAssertEqual(stored?.status, .completed)
        let storedCompleted = try XCTUnwrap(stored?.completedAt)
        let executedCompleted = try XCTUnwrap(execution.action.completedAt)
        XCTAssertEqual(storedCompleted.timeIntervalSince(executedCompleted), 0, accuracy: 0.001)
        let pending = try await store.pendingScheduledActions()
        XCTAssertTrue(pending.isEmpty)

        // A completed action cannot be approved again.
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                backendFactory: localFactory()
            )
            XCTFail("Expected completed action to be rejected")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Only pending or conflict"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testRecursiveFolderDeleteRemovesTreeWithoutFollowingSymlinkAndRescanAddsTombstones() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let keep = root.appendingPathComponent("keep.txt")
        try Data("keep me".utf8).write(to: keep)
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        let nested = folder.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("child".utf8).write(to: folder.appendingPathComponent("child.txt"))
        try Data("deep".utf8).write(to: nested.appendingPathComponent("deep.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link-to-keep").path, withDestinationPath: "../keep.txt")

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let firstScan = try scan(root: root)
        let firstSnapshot = try await store.createSnapshot(volumeID: volume.id, entries: firstScan.entries)
        let firstEntries = try await store.entries(snapshotID: firstSnapshot.id, includeTombstones: false)
        let folderEntry = try XCTUnwrap(firstEntries.first { $0.relativePath == "Folder" })
        XCTAssertEqual(folderEntry.entryType, .folder)
        XCTAssertGreaterThan(folderEntry.logicalSize, 0)

        let action = try await schedule(store: store, entry: folderEntry, snapshot: firstSnapshot, volume: volume)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        // The symlink inside the deleted folder was removed as a link; its target remains intact.
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        XCTAssertEqual(try Data(contentsOf: keep), Data("keep me".utf8))

        // Simulate the automatic post-execution rescan.
        let secondScan = try scan(root: root)
        let secondSnapshot = try await store.createSnapshot(volumeID: volume.id, entries: secondScan.entries)
        let secondEntries = try await store.entries(snapshotID: secondSnapshot.id, includeTombstones: true)
        let byPath = Dictionary(uniqueKeysWithValues: secondEntries.map { ($0.relativePath, $0) })

        XCTAssertEqual(byPath["Folder"]?.isTombstone, true)
        XCTAssertEqual(byPath["Folder/child.txt"]?.isTombstone, true)
        XCTAssertEqual(byPath["Folder/nested"]?.isTombstone, true)
        XCTAssertEqual(byPath["Folder/nested/deep.txt"]?.isTombstone, true)
        XCTAssertEqual(byPath["Folder/link-to-keep"]?.isTombstone, true)
        XCTAssertEqual(byPath["keep.txt"]?.isTombstone, false)
        XCTAssertFalse(secondEntries.contains { $0.relativePath == "Folder" && !$0.isTombstone })
    }

    func testDeleteDanglingSymlinkRemovesLinkOnly() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let link = root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "does-not-exist")

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let scanResult = try scan(root: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scanResult.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "dangling" })
        XCTAssertEqual(entry.entryType, .symlink)
        XCTAssertEqual(entry.symlinkTarget, "does-not-exist")

        let action = try await schedule(store: store, entry: entry, snapshot: snapshot, volume: volume)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(execution.action.status, .completed)
        var st = stat()
        XCTAssertNotEqual(lstat(link.path, &st), 0)
        XCTAssertEqual(errno, ENOENT)
    }

    // MARK: - Conflicts

    func testChangedFileBecomesConflictAndRunAnywayDeletesIt() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let target = root.appendingPathComponent("notes.txt")
        try Data("one".utf8).write(to: target)

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let scanResult = try scan(root: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scanResult.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "notes.txt" })
        let action = try await schedule(store: store, entry: entry, snapshot: snapshot, volume: volume)

        try Data("two-longer".utf8).write(to: target)

        let conflict = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(conflict.action.status, .conflict)
        XCTAssertEqual(conflict.affectedVolumeIDs, [])
        XCTAssertTrue(conflict.action.errorMessage?.contains("Size changed") == true)
        XCTAssertNil(conflict.action.completedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))

        let storedConflict = try await store.scheduledAction(id: action.id)
        XCTAssertEqual(storedConflict?.status, .conflict)

        // Conflict rows remain pending/actionable for Run Anyway or Cancel.
        let pendingOrConflict = try await store.pendingScheduledActions()
        XCTAssertEqual(pendingOrConflict.map(\.id), [action.id])

        let override = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(override.action.status, .completed)
        XCTAssertEqual(override.affectedVolumeIDs, [volume.id])
        XCTAssertNil(override.action.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let completedStatus = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(completedStatus, .completed)
    }

    func testMissingSourceBecomesConflictAndRunAnywayCannotBypass() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let target = root.appendingPathComponent("gone.txt")
        try Data("bye".utf8).write(to: target)

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let scanResult = try scan(root: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scanResult.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "gone.txt" })
        let action = try await schedule(store: store, entry: entry, snapshot: snapshot, volume: volume)

        try FileManager.default.removeItem(at: target)

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(result.action.status, .conflict)
        XCTAssertEqual(result.action.errorMessage, ScheduledActionRules.missingSourceMessage)
        XCTAssertEqual(result.affectedVolumeIDs, [])
        XCTAssertNil(result.action.completedAt)
        XCTAssertNil(result.action.startedAt)
        let conflictStatus = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(conflictStatus, .conflict)
    }

    func testChangedFolderModifiedTimeBecomesConflict() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let scanResult = try scan(root: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scanResult.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Projects" })
        let action = try await schedule(store: store, entry: entry, snapshot: snapshot, volume: volume)

        // Add a child so the folder's mtime changes; aggregate size is ignored but mtime is compared.
        try Data("b".utf8).write(to: folder.appendingPathComponent("b.txt"))
        let future = Date().addingTimeInterval(120)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: folder.path)

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(result.action.status, .conflict)
        XCTAssertTrue(result.action.errorMessage?.contains("Modified time changed") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))

        let override = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(override.action.status, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // MARK: - Failure and gating

    func testDeleteErrorMarksActionFailedAndKeepsDetails() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let target = root.appendingPathComponent("locked.txt")
        try Data("123".utf8).write(to: target)

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let fingerprint = ActionFingerprint(
            entryType: .file,
            logicalSize: 3,
            modifiedAt: nil,
            fileID: nil,
            symlinkTarget: nil,
            name: "locked.txt"
        )
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "locked.txt",
            fingerprint: fingerprint
        ))

        let factory: ScheduledActionExecutor.BackendFactory = { _ in
            FailingDeleteBackend(metadata: BackendMetadata(
                entryType: .file,
                logicalSize: 3,
                modifiedAt: nil,
                fileID: nil,
                symlinkTarget: nil,
                name: "locked.txt"
            ), deleteError: DiskShelfError.fileOperation("simulated delete failure"))
        }

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(result.action.status, .failed)
        XCTAssertEqual(result.action.errorMessage, "simulated delete failure")
        XCTAssertEqual(result.affectedVolumeIDs, [volume.id])
        XCTAssertNotNil(result.action.startedAt)
        XCTAssertNotNil(result.action.completedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))

        let stored = try await store.scheduledAction(id: action.id)
        XCTAssertEqual(stored?.status, .failed)
        XCTAssertEqual(stored?.errorMessage, "simulated delete failure")
    }

    func testBackendCreationErrorMarksFailedWithoutAffectedVolumes() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "x.txt",
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 1)
        ))

        let factory: ScheduledActionExecutor.BackendFactory = { _ in
            throw DiskShelfError.unsupported("Volume offline")
        }
        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(result.action.status, .failed)
        XCTAssertEqual(result.action.errorMessage, "Unsupported: Volume offline")
        XCTAssertEqual(result.affectedVolumeIDs, [])
    }

    func testNotBeforePreventsEarlyExecutionAndDoesNotChangeAction() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let target = root.appendingPathComponent("later.txt")
        try Data("later".utf8).write(to: target)

        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root)
        let scanResult = try scan(root: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scanResult.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "later.txt" })
        let due = Date(timeIntervalSince1970: 1_000_000)
        let action = try await schedule(store: store, entry: entry, snapshot: snapshot, volume: volume, notBefore: due)

        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                at: due.addingTimeInterval(-1),
                store: store,
                backendFactory: localFactory()
            )
            XCTFail("Expected early approval to be rejected")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("not due until"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        let stillPending = try await store.scheduledAction(id: action.id)
        XCTAssertEqual(stillPending?.status, .pending)
        XCTAssertNil(stillPending?.startedAt)

        let executed = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            at: due,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(executed.action.status, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testMissingActionThrowsNotFound() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let store = try makeStore(in: dbDir)
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: 404,
                store: store,
                backendFactory: localFactory()
            )
            XCTFail("Expected not found")
        } catch let error as DiskShelfError {
            guard case .notFound(let detail) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(detail.contains("404"), detail)
        }
    }

    func testOfflineSourceBlocksExecutionAndLeavesActionPending() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let missingEndpoint = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskShelfOffline-\(UUID().uuidString)")
            .path
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: .removable,
            name: "Offline USB",
            identityKey: "local:00000000-0000-0000-0000-000000000000:",
            endpoint: missingEndpoint
        ))
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "file.txt",
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 10, name: "file.txt")
        ))

        let offlineChecker = VolumeAvailabilityChecker(mountedVolumes: { [] })
        let factory: ScheduledActionExecutor.BackendFactory = { _ in
            throw DiskShelfError.fileOperation("Backend must not be opened while offline")
        }
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                availabilityChecker: offlineChecker,
                backendFactory: factory
            )
            XCTFail("Expected offline rejection")
        } catch let error as DiskShelfError {
            guard case .unavailable(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("offline"), message)
            XCTAssertTrue(message.contains("Offline USB"), message)
        }

        let stored = try await store.scheduledAction(id: action.id)
        XCTAssertEqual(stored?.status, .pending)
        XCTAssertNil(stored?.startedAt)
        XCTAssertNil(stored?.approvedAt)
        XCTAssertNil(stored?.completedAt)
        XCTAssertNil(stored?.errorMessage)
    }
}

private final class FailingDeleteBackend: FileOperationBackend, @unchecked Sendable {
    let metadata: BackendMetadata
    let deleteError: Error

    init(metadata: BackendMetadata, deleteError: Error) {
        self.metadata = metadata
        self.deleteError = deleteError
    }

    func metadata(at relativePath: String) throws -> BackendMetadata? { metadata }
    func children(at relativePath: String) throws -> [String] { [] }
    func rename(from: String, to: String) throws {}
    func delete(at relativePath: String) throws { throw deleteError }
    func createDirectory(at relativePath: String) throws {}
    func createSymbolicLink(at relativePath: String, target: String) throws {}
    func exportFile(at relativePath: String, to localURL: URL) throws {}
    func importFile(from localURL: URL, to relativePath: String) throws {}
    func hashFile(at relativePath: String) throws -> String { "" }
    func close() {}
}

final class ActionFingerprintVerifierTests: IsolatedTestCase {
    private let modified = Date(timeIntervalSince1970: 10_000)

    private func recorded(
        type: EntryType = .file,
        size: Int64 = 100,
        modifiedAt: Date? = nil,
        fileID: UInt64? = 42,
        symlinkTarget: String? = nil,
        name: String = "item.txt"
    ) -> ActionFingerprint {
        ActionFingerprint(
            entryType: type,
            logicalSize: size,
            physicalSize: 4096,
            modifiedAt: modifiedAt ?? modified,
            fileID: fileID,
            symlinkTarget: symlinkTarget,
            name: name
        )
    }

    private func live(
        type: EntryType = .file,
        size: Int64 = 100,
        modifiedAt: Date? = nil,
        fileID: UInt64? = 42,
        symlinkTarget: String? = nil,
        name: String = "item.txt"
    ) -> BackendMetadata {
        BackendMetadata(
            entryType: type,
            logicalSize: size,
            physicalSize: 8192,
            modifiedAt: modifiedAt ?? modified,
            fileID: fileID,
            symlinkTarget: symlinkTarget,
            name: name
        )
    }

    func testMatchingFilePassesAndIgnoresPhysicalSize() {
        let result = ActionFingerprintVerifier.verify(
            recorded: recorded(),
            live: live(),
            volumeKind: .folder
        )
        XCTAssertTrue(result.isMatch)
        XCTAssertFalse(result.isMissing)
        XCTAssertTrue(result.reasons.isEmpty)
    }

    func testMissingLiveEntryIsMissing() {
        let result = ActionFingerprintVerifier.verify(recorded: recorded(), live: nil, volumeKind: .folder)
        XCTAssertFalse(result.isMatch)
        XCTAssertTrue(result.isMissing)
        XCTAssertEqual(result.reasons, [ScheduledActionRules.missingSourceMessage])
    }

    func testFileTypeAndSizeMismatches() {
        let typeMismatch = ActionFingerprintVerifier.verify(
            recorded: recorded(),
            live: live(type: .folder, size: 0),
            volumeKind: .folder
        )
        XCTAssertFalse(typeMismatch.isMatch)
        XCTAssertTrue(typeMismatch.reasons.contains { $0.contains("Entry type changed") })

        let sizeMismatch = ActionFingerprintVerifier.verify(
            recorded: recorded(),
            live: live(size: 101),
            volumeKind: .folder
        )
        XCTAssertFalse(sizeMismatch.isMatch)
        XCTAssertTrue(sizeMismatch.reasons.contains { $0.contains("Size changed") })
    }

    func testFolderAggregateSizeIsIgnored() {
        let recordedFolder = recorded(type: .folder, size: 5000, name: "Folder")
        let liveFolder = live(type: .folder, size: 0, name: "Folder")
        let result = ActionFingerprintVerifier.verify(recorded: recordedFolder, live: liveFolder, volumeKind: .folder)
        XCTAssertTrue(result.isMatch)
        XCTAssertTrue(result.reasons.isEmpty)
    }

    func testModifiedTimeToleranceByVolumeKind() {
        // Local and SMB: ±2 seconds.
        for kind in [VolumeKind.folder, .removable, .smb] {
            let inside = ActionFingerprintVerifier.verify(
                recorded: recorded(),
                live: live(modifiedAt: modified.addingTimeInterval(1.9)),
                volumeKind: kind
            )
            XCTAssertTrue(inside.isMatch, "\(kind) should allow 1.9s drift")

            let outside = ActionFingerprintVerifier.verify(
                recorded: recorded(),
                live: live(modifiedAt: modified.addingTimeInterval(2.5)),
                volumeKind: kind
            )
            XCTAssertFalse(outside.isMatch, "\(kind) should reject 2.5s drift")
            XCTAssertTrue(outside.reasons.contains { $0.contains("Modified time changed") })
        }

        // FTP/FTPS: ±60 seconds.
        for kind in [VolumeKind.ftp, .ftps] {
            let inside = ActionFingerprintVerifier.verify(
                recorded: recorded(),
                live: live(modifiedAt: modified.addingTimeInterval(59)),
                volumeKind: kind
            )
            XCTAssertTrue(inside.isMatch, "\(kind) should allow 59s drift")

            let outside = ActionFingerprintVerifier.verify(
                recorded: recorded(),
                live: live(modifiedAt: modified.addingTimeInterval(61)),
                volumeKind: kind
            )
            XCTAssertFalse(outside.isMatch, "\(kind) should reject 61s drift")
        }
    }

    func testModifiedTimeSkippedWhenEitherSideMissing() {
        let noRecorded = ActionFingerprint(entryType: .file, logicalSize: 100, modifiedAt: nil, fileID: 42, name: "item.txt")
        XCTAssertTrue(ActionFingerprintVerifier.verify(recorded: noRecorded, live: live(), volumeKind: .folder).isMatch)
        let liveNoTime = live(modifiedAt: nil)
        XCTAssertTrue(ActionFingerprintVerifier.verify(recorded: recorded(), live: liveNoTime, volumeKind: .folder).isMatch)
    }

    func testFileIDComparedOnlyForLocalAndRemovable() {
        let localMismatch = ActionFingerprintVerifier.verify(
            recorded: recorded(fileID: 42),
            live: live(fileID: 99),
            volumeKind: .folder
        )
        XCTAssertFalse(localMismatch.isMatch)
        XCTAssertTrue(localMismatch.reasons.contains { $0.contains("File ID changed") })

        let removableMismatch = ActionFingerprintVerifier.verify(
            recorded: recorded(fileID: 42),
            live: live(fileID: 99),
            volumeKind: .removable
        )
        XCTAssertFalse(removableMismatch.isMatch)

        for kind in [VolumeKind.smb, .ftp, .ftps] {
            let ignored = ActionFingerprintVerifier.verify(
                recorded: recorded(fileID: 42),
                live: live(fileID: 99),
                volumeKind: kind
            )
            XCTAssertTrue(ignored.isMatch, "\(kind) should ignore file ID")
        }

        let localRecordedMissing = ActionFingerprintVerifier.verify(
            recorded: recorded(fileID: nil),
            live: live(fileID: 99),
            volumeKind: .folder
        )
        XCTAssertTrue(localRecordedMissing.isMatch)
    }

    func testSymlinkTargetComparedWhenRecorded() {
        let linkRecorded = recorded(type: .symlink, size: 8, fileID: 5, symlinkTarget: "../a.txt", name: "link")
        let match = ActionFingerprintVerifier.verify(
            recorded: linkRecorded,
            live: live(type: .symlink, size: 8, fileID: 5, symlinkTarget: "../a.txt", name: "link"),
            volumeKind: .folder
        )
        XCTAssertTrue(match.isMatch)

        let mismatch = ActionFingerprintVerifier.verify(
            recorded: linkRecorded,
            live: live(type: .symlink, size: 8, fileID: 5, symlinkTarget: "../b.txt", name: "link"),
            volumeKind: .folder
        )
        XCTAssertFalse(mismatch.isMatch)
        XCTAssertTrue(mismatch.reasons.contains("Symlink target changed"))
    }
}

final class ScheduledActionRulesTests: IsolatedTestCase {
    func testValidateRelativePath() throws {
        XCTAssertEqual(try ScheduledActionRules.validateRelativePath("folder/file.txt"), "folder/file.txt")
        XCTAssertEqual(try ScheduledActionRules.validateRelativePath("", allowRoot: true), "")

        for invalid in ["", "/absolute/path", "~/tilde", "a/../b", "./a", "a/./b", "a//b", "a/"] {
            XCTAssertThrowsError(try ScheduledActionRules.validateRelativePath(invalid), "Should reject '\(invalid)'")
        }
        XCTAssertThrowsError(try ScheduledActionRules.validateRelativePath(".."))
    }

    func testEndpointContainment() {
        XCTAssertTrue(ScheduledActionRules.endpointPathIsInside("/Volumes/Disk/Folder", of: "/Volumes/Disk"))
        XCTAssertTrue(ScheduledActionRules.endpointPathIsInside("/Volumes/Disk/Folder", of: "/Volumes/Disk/"))
        XCTAssertTrue(ScheduledActionRules.endpointPathIsInside("/Volumes/Disk", of: "/Volumes/Disk"))
        XCTAssertTrue(ScheduledActionRules.endpointPathIsInside("/Volumes/Disk/A/../B", of: "/Volumes/Disk"))
        XCTAssertFalse(ScheduledActionRules.endpointPathIsInside("/Volumes/Disk2", of: "/Volumes/Disk"))
        XCTAssertFalse(ScheduledActionRules.endpointPathIsInside("/Volumes/Other", of: "/Volumes/Disk"))
    }
}

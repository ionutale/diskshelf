import XCTest
@testable import DiskShelfCore

final class ScheduledActionBatchTests: IsolatedTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 2_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfBatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func scanAndSnapshot(root: URL, store: LibraryStore, volume: Volume) async throws -> (Snapshot, [String: Entry]) {
        let scan = try LocalScanner.scan(rootURL: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scan.entries)
        var byPath: [String: Entry] = [:]
        for entry in scan.entries {
            byPath[entry.relativePath] = entry
        }
        return (snapshot, byPath)
    }

    private func insertDeleteAction(
        store: LibraryStore,
        volume: Volume,
        entry: Entry? = nil,
        path: String,
        createdAt: Date,
        notBefore: Date? = nil,
        status: ScheduledActionStatus = .pending
    ) async throws -> ScheduledAction {
        let fingerprint: ActionFingerprint
        if let entry {
            fingerprint = ActionFingerprint(entry: entry)
        } else {
            fingerprint = ActionFingerprint(entryType: .file, logicalSize: 1, modifiedAt: nil, fileID: nil, name: path)
        }
        return try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: path,
            fingerprint: fingerprint,
            createdAt: createdAt,
            notBefore: notBefore,
            status: status
        ))
    }

    private func localChecker() -> VolumeAvailabilityChecker {
        VolumeAvailabilityChecker(mountedVolumes: { [] })
    }

    private func localFactory() -> ScheduledActionExecutor.BackendFactory {
        { volume in
            MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
        }
    }

    func testBatchRunsEligiblePendingActionsInCreationOrderAndSkipsConflictRows() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        for name in ["a.txt", "b.txt", "c.txt"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Batch",
            identityKey: "local:batch:",
            endpoint: root.path
        ))
        let (_, entries) = try await scanAndSnapshot(root: root, store: store, volume: volume)

        // Insert out of order to prove creation-order execution.
        let actionC = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["c.txt"],
            path: "c.txt",
            createdAt: Date(timeIntervalSince1970: 3000)
        )
        let actionA = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["a.txt"],
            path: "a.txt",
            createdAt: Date(timeIntervalSince1970: 1000)
        )
        let actionConflict = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["b.txt"],
            path: "b.txt",
            createdAt: Date(timeIntervalSince1970: 2000),
            status: .conflict
        )

        let batch = await ScheduledActionBatchExecutor.executeReady(
            store: store,
            at: fixedDate,
            availabilityChecker: localChecker(),
            backendFactory: localFactory()
        )

        XCTAssertEqual(batch.results.map(\.action.id), [actionA.id, actionC.id])
        XCTAssertEqual(batch.results.map(\.action.status), [.completed, .completed])
        XCTAssertEqual(batch.skippedActionIDs, [actionConflict.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("b.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("c.txt").path))

        let conflictAfter = try await store.scheduledAction(id: actionConflict.id)
        XCTAssertEqual(conflictAfter?.status, .conflict)
    }

    func testBatchReVerifiesEachTurnAndOverlappingSecondActionBecomesConflictWithoutStopping() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("shared".utf8).write(to: root.appendingPathComponent("shared.txt"))
        try Data("after".utf8).write(to: root.appendingPathComponent("after.txt"))
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Batch",
            identityKey: "local:batch:",
            endpoint: root.path
        ))
        let (_, entries) = try await scanAndSnapshot(root: root, store: store, volume: volume)

        let first = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["shared.txt"],
            path: "shared.txt",
            createdAt: Date(timeIntervalSince1970: 1000)
        )
        let secondOverlapping = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["shared.txt"],
            path: "shared.txt",
            createdAt: Date(timeIntervalSince1970: 2000)
        )
        let third = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["after.txt"],
            path: "after.txt",
            createdAt: Date(timeIntervalSince1970: 3000)
        )

        let batch = await ScheduledActionBatchExecutor.executeReady(
            store: store,
            at: fixedDate,
            availabilityChecker: localChecker(),
            backendFactory: localFactory()
        )

        XCTAssertEqual(batch.results.map(\.action.id), [first.id, secondOverlapping.id, third.id])
        XCTAssertEqual(batch.results.map(\.action.status), [.completed, .conflict, .completed])
        XCTAssertTrue(batch.results[1].action.errorMessage?.contains(ScheduledActionRules.missingSourceMessage) == true)
        XCTAssertEqual(batch.results[1].affectedVolumeIDs, [])
        XCTAssertTrue(batch.skippedActionIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("shared.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("after.txt").path))
        let secondStored = try await store.scheduledAction(id: secondOverlapping.id)
        XCTAssertEqual(secondStored?.status, .conflict)
        let thirdStored = try await store.scheduledAction(id: third.id)
        XCTAssertEqual(thirdStored?.status, .completed)
    }

    func testBatchContinuesAfterAnActionFails() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("fail".utf8).write(to: root.appendingPathComponent("fail.txt"))
        try Data("ok".utf8).write(to: root.appendingPathComponent("ok.txt"))
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Batch",
            identityKey: "local:batch:",
            endpoint: root.path
        ))
        let (_, entries) = try await scanAndSnapshot(root: root, store: store, volume: volume)
        let failAction = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["fail.txt"],
            path: "fail.txt",
            createdAt: Date(timeIntervalSince1970: 1000)
        )
        let okAction = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["ok.txt"],
            path: "ok.txt",
            createdAt: Date(timeIntervalSince1970: 2000)
        )

        let factory: ScheduledActionExecutor.BackendFactory = { volume in
            PathFailingDeleteBackend(
                inner: MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint)),
                failingPath: "fail.txt"
            )
        }
        let batch = await ScheduledActionBatchExecutor.executeReady(
            store: store,
            at: fixedDate,
            availabilityChecker: localChecker(),
            backendFactory: factory
        )

        XCTAssertEqual(batch.results.map(\.action.id), [failAction.id, okAction.id])
        XCTAssertEqual(batch.results.map(\.action.status), [.failed, .completed])
        XCTAssertTrue(batch.results[0].action.errorMessage?.contains("simulated batch failure") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("fail.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ok.txt").path))
    }

    func testBatchSkipsNotDueOfflineAndConflictedActionsAndLeavesThemUntouched() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("due".utf8).write(to: root.appendingPathComponent("due.txt"))
        try Data("later".utf8).write(to: root.appendingPathComponent("later.txt"))
        let store = try makeStore(in: dbDir)
        let onlineVolume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Online",
            identityKey: "local:online:",
            endpoint: root.path
        ))
        let missingEndpoint = root.appendingPathComponent("Missing-\(UUID().uuidString)").path
        let offlineVolume = try await store.insertVolume(Volume(
            kind: .removable,
            name: "Offline USB",
            identityKey: "local:00000000-0000-0000-0000-000000000000:",
            endpoint: missingEndpoint
        ))
        let (_, entries) = try await scanAndSnapshot(root: root, store: store, volume: onlineVolume)

        let dueAction = try await insertDeleteAction(
            store: store,
            volume: onlineVolume,
            entry: entries["due.txt"],
            path: "due.txt",
            createdAt: Date(timeIntervalSince1970: 1000)
        )
        let notDueAction = try await insertDeleteAction(
            store: store,
            volume: onlineVolume,
            entry: entries["later.txt"],
            path: "later.txt",
            createdAt: Date(timeIntervalSince1970: 2000),
            notBefore: fixedDate.addingTimeInterval(3600)
        )
        let offlineAction = try await insertDeleteAction(
            store: store,
            volume: offlineVolume,
            path: "offline.txt",
            createdAt: Date(timeIntervalSince1970: 3000)
        )
        let conflictAction = try await insertDeleteAction(
            store: store,
            volume: onlineVolume,
            entry: entries["due.txt"],
            path: "due.txt",
            createdAt: Date(timeIntervalSince1970: 4000),
            status: .conflict
        )

        let batch = await ScheduledActionBatchExecutor.executeReady(
            store: store,
            at: fixedDate,
            availabilityChecker: localChecker(),
            backendFactory: localFactory()
        )

        XCTAssertEqual(batch.results.map(\.action.id), [dueAction.id])
        XCTAssertEqual(batch.results.map(\.action.status), [.completed])
        XCTAssertEqual(batch.skippedActionIDs, [notDueAction.id, offlineAction.id, conflictAction.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("due.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("later.txt").path))

        let notDueStored = try await store.scheduledAction(id: notDueAction.id)
        XCTAssertEqual(notDueStored?.status, .pending)
        XCTAssertNil(notDueStored?.startedAt)
        let offlineStored = try await store.scheduledAction(id: offlineAction.id)
        XCTAssertEqual(offlineStored?.status, .pending)
        XCTAssertNil(offlineStored?.startedAt)
        XCTAssertNil(offlineStored?.errorMessage)
        let conflictStored = try await store.scheduledAction(id: conflictAction.id)
        XCTAssertEqual(conflictStored?.status, .conflict)
    }

    func testBatchDoesNotExecutePreviouslyCancelledActions() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("a".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: root.appendingPathComponent("b.txt"))
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Batch",
            identityKey: "local:batch:",
            endpoint: root.path
        ))
        let (_, entries) = try await scanAndSnapshot(root: root, store: store, volume: volume)
        let first = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["a.txt"],
            path: "a.txt",
            createdAt: Date(timeIntervalSince1970: 1000)
        )
        let second = try await insertDeleteAction(
            store: store,
            volume: volume,
            entry: entries["b.txt"],
            path: "b.txt",
            createdAt: Date(timeIntervalSince1970: 2000)
        )
        _ = try await store.cancelScheduledAction(id: second.id, at: fixedDate)

        let batch = await ScheduledActionBatchExecutor.executeReady(
            store: store,
            at: fixedDate,
            availabilityChecker: localChecker(),
            backendFactory: localFactory()
        )

        XCTAssertEqual(batch.results.map(\.action.id), [first.id])
        XCTAssertEqual(batch.results.map(\.action.status), [.completed])
        XCTAssertTrue(batch.skippedActionIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("b.txt").path))
        let secondStored = try await store.scheduledAction(id: second.id)
        XCTAssertEqual(secondStored?.status, .cancelled)
    }
}

private final class PathFailingDeleteBackend: FileOperationBackend, @unchecked Sendable {
    let inner: MountedFileBackend
    let failingPath: String

    init(inner: MountedFileBackend, failingPath: String) {
        self.inner = inner
        self.failingPath = failingPath
    }

    func metadata(at relativePath: String) throws -> BackendMetadata? {
        try inner.metadata(at: relativePath)
    }
    func children(at relativePath: String) throws -> [String] {
        try inner.children(at: relativePath)
    }
    func rename(from: String, to: String) throws {
        try inner.rename(from: from, to: to)
    }
    func delete(at relativePath: String) throws {
        if relativePath == failingPath {
            throw DiskShelfError.fileOperation("simulated batch failure")
        }
        try inner.delete(at: relativePath)
    }
    func createDirectory(at relativePath: String) throws {
        try inner.createDirectory(at: relativePath)
    }
    func createSymbolicLink(at relativePath: String, target: String) throws {
        try inner.createSymbolicLink(at: relativePath, target: target)
    }
    func exportFile(at relativePath: String, to localURL: URL) throws {
        try inner.exportFile(at: relativePath, to: localURL)
    }
    func importFile(from localURL: URL, to relativePath: String) throws {
        try inner.importFile(from: localURL, to: relativePath)
    }
    func hashFile(at relativePath: String) throws -> String {
        try inner.hashFile(at: relativePath)
    }
    func close() {
        inner.close()
    }
}

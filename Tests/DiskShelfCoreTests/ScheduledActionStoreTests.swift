import XCTest
@testable import DiskShelfCore

final class ScheduledActionStoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfActionStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sampleAction(
        kind: ScheduledActionKind = .delete,
        sourceVolumeID: Int64,
        destinationVolumeID: Int64? = nil,
        path: String = "folder/file.txt",
        createdAt: Date = Date(timeIntervalSince1970: 1000),
        notBefore: Date? = nil,
        status: ScheduledActionStatus = .pending
    ) -> ScheduledAction {
        ScheduledAction(
            kind: kind,
            sourceVolumeID: sourceVolumeID,
            sourceRelativePath: path,
            destinationVolumeID: destinationVolumeID,
            destinationRelativePath: kind == .move ? "Archive/file.txt" : nil,
            sourceSnapshotID: 42,
            sourceSnapshotScannedAt: Date(timeIntervalSince1970: 900),
            fingerprint: ActionFingerprint(
                entryType: .file,
                logicalSize: 123,
                physicalSize: 4096,
                modifiedAt: Date(timeIntervalSince1970: 888),
                fileID: 987654,
                symlinkTarget: nil,
                name: "file.txt"
            ),
            createdAt: createdAt,
            notBefore: notBefore,
            status: status
        )
    }

    func testMigrationFromV1PreservesVolumesAndCreatesScheduledActions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("library.sqlite").path

        // Build a v1 Library directly.
        do {
            let db = try SQLiteDatabase(path: path)
            try db.execute(Schema.createTablesSQL)
            try db.setUserVersion(1)
            try db.execute("""
            INSERT INTO volumes (uuid, kind, name, identity_key, endpoint, created_at, updated_at)
            VALUES ('v1-uuid', 'folder', 'Legacy Folder', 'local:v1:', '/tmp/legacy', 100, 100);
            """)
        }

        let store = try LibraryStore(path: path)
        let volumes = try await store.volumes()
        XCTAssertEqual(volumes.map(\.name), ["Legacy Folder"])

        // The v2 table must be usable immediately.
        let inserted = try await store.insertScheduledAction(sampleAction(sourceVolumeID: volumes[0].id))
        let fetched = try await store.scheduledAction(id: inserted.id)
        XCTAssertEqual(fetched?.kind, .delete)
        XCTAssertEqual(fetched?.status, .pending)

        let db = try SQLiteDatabase(path: path)
        let version = try db.userVersion()
        XCTAssertEqual(version, 2)
    }

    func testInsertRoundtripOrderingAndUpdate() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "Source", identityKey: "local:s", endpoint: "/tmp/s"))
        let destination = try await store.insertVolume(Volume(kind: .folder, name: "Dest", identityKey: "local:d", endpoint: "/tmp/d"))

        let notBefore = Date(timeIntervalSince1970: 5000)
        let first = try await store.insertScheduledAction(sampleAction(
            kind: .move,
            sourceVolumeID: volume.id,
            destinationVolumeID: destination.id,
            path: "Reports/annual.pdf",
            createdAt: Date(timeIntervalSince1970: 2000),
            notBefore: notBefore
        ))
        let second = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            path: "Temp/old.log",
            createdAt: Date(timeIntervalSince1970: 1000)
        ))
        let third = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            path: "Temp/older.log",
            createdAt: Date(timeIntervalSince1970: 1000)
        ))

        // Ordered by created_at then id (creation order for equal timestamps).
        let all = try await store.scheduledActions()
        XCTAssertEqual(all.map(\.id), [second.id, third.id, first.id])

        let loadedRaw = try await store.scheduledAction(id: first.id)
        let loaded = try XCTUnwrap(loadedRaw)
        XCTAssertEqual(loaded.kind, .move)
        XCTAssertEqual(loaded.sourceVolumeID, volume.id)
        XCTAssertEqual(loaded.sourceRelativePath, "Reports/annual.pdf")
        XCTAssertEqual(loaded.destinationVolumeID, destination.id)
        XCTAssertEqual(loaded.destinationRelativePath, "Archive/file.txt")
        XCTAssertEqual(loaded.sourceSnapshotID, 42)
        XCTAssertEqual(loaded.sourceSnapshotScannedAt, Date(timeIntervalSince1970: 900))
        XCTAssertEqual(loaded.fingerprint.entryType, .file)
        XCTAssertEqual(loaded.fingerprint.logicalSize, 123)
        XCTAssertEqual(loaded.fingerprint.physicalSize, 4096)
        XCTAssertEqual(loaded.fingerprint.modifiedAt, Date(timeIntervalSince1970: 888))
        XCTAssertEqual(loaded.fingerprint.fileID, 987654)
        XCTAssertEqual(loaded.fingerprint.name, "file.txt")
        XCTAssertEqual(loaded.notBefore, notBefore)
        XCTAssertEqual(loaded.status, .pending)
        XCTAssertNil(loaded.errorMessage)

        let pending = try await store.pendingScheduledActions()
        XCTAssertEqual(pending.map(\.id), [second.id, third.id, first.id])

        var updated = loaded
        updated.status = .conflict
        updated.errorMessage = "size changed"
        try await store.updateScheduledAction(updated)
        let reloadedRaw = try await store.scheduledAction(id: first.id)
        let reloaded = try XCTUnwrap(reloadedRaw)
        XCTAssertEqual(reloaded.status, .conflict)
        XCTAssertEqual(reloaded.errorMessage, "size changed")
        let pendingAfterUpdate = try await store.pendingScheduledActions()
        XCTAssertEqual(pendingAfterUpdate.map(\.id), [second.id, third.id, first.id])
    }

    func testCancelOnlyPendingOrConflictAndKeepsHistoryRow() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "V", identityKey: "local:v", endpoint: "/tmp/v"))

        let pending = try await store.insertScheduledAction(sampleAction(sourceVolumeID: volume.id, path: "a"))
        let conflict = try await store.insertScheduledAction(sampleAction(sourceVolumeID: volume.id, path: "b", status: .conflict))
        let running = try await store.insertScheduledAction(sampleAction(sourceVolumeID: volume.id, path: "c", status: .running))
        let completed = try await store.insertScheduledAction(sampleAction(sourceVolumeID: volume.id, path: "d", status: .completed))
        let cancelled = try await store.insertScheduledAction(sampleAction(sourceVolumeID: volume.id, path: "e", status: .cancelled))

        let cancelAt = Date(timeIntervalSince1970: 9000)
        let cancelledPendingRaw = try await store.cancelScheduledAction(id: pending.id, at: cancelAt)
        let cancelledPending = try XCTUnwrap(cancelledPendingRaw)
        XCTAssertEqual(cancelledPending.status, .cancelled)
        XCTAssertEqual(cancelledPending.completedAt, cancelAt)
        let cancelledConflictRaw = try await store.cancelScheduledAction(id: conflict.id, at: cancelAt)
        let cancelledConflict = try XCTUnwrap(cancelledConflictRaw)
        XCTAssertEqual(cancelledConflict.status, .cancelled)
        XCTAssertEqual(cancelledConflict.completedAt, cancelAt)

        let pendingAfter = try await store.pendingScheduledActions()
        XCTAssertTrue(pendingAfter.isEmpty)
        // Cancelled rows remain stored for later history.
        let pendingAfterCancel = try await store.scheduledAction(id: pending.id)
        let conflictAfterCancel = try await store.scheduledAction(id: conflict.id)
        XCTAssertEqual(pendingAfterCancel?.status, .cancelled)
        XCTAssertEqual(conflictAfterCancel?.status, .cancelled)

        for id in [running.id, completed.id, cancelled.id] {
            do {
                _ = try await store.cancelScheduledAction(id: id, at: cancelAt)
                XCTFail("Should not cancel final/running action")
            } catch {
                // expected
            }
        }
        let missing = try await store.cancelScheduledAction(id: 999999)
        XCTAssertNil(missing)
    }

    func testVolumeCascadeDeletesScheduledActions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let source = try await store.insertVolume(Volume(kind: .folder, name: "Source", identityKey: "local:src", endpoint: "/tmp/src"))
        let destination = try await store.insertVolume(Volume(kind: .folder, name: "Dest", identityKey: "local:dst", endpoint: "/tmp/dst"))

        _ = try await store.insertScheduledAction(sampleAction(kind: .move, sourceVolumeID: source.id, destinationVolumeID: destination.id, path: "one"))
        _ = try await store.insertScheduledAction(sampleAction(kind: .move, sourceVolumeID: source.id, destinationVolumeID: destination.id, path: "two"))

        try await store.deleteVolume(id: source.id)
        let remaining = try await store.scheduledActions()
        XCTAssertTrue(remaining.isEmpty)
    }
}

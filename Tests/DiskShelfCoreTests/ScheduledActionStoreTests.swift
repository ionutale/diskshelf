import XCTest
@testable import DiskShelfCore

final class ScheduledActionStoreTests: IsolatedTestCase {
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

    private static let frozenV1SchemaSQL = """
    CREATE TABLE volumes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        uuid TEXT NOT NULL UNIQUE,
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        identity_key TEXT NOT NULL,
        endpoint TEXT NOT NULL,
        username TEXT,
        filesystem TEXT,
        capacity_bytes INTEGER,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        last_scanned_at REAL,
        exclusions TEXT NOT NULL DEFAULT ''
    );
    CREATE TABLE snapshots (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        volume_id INTEGER NOT NULL REFERENCES volumes(id) ON DELETE CASCADE,
        scanned_at REAL NOT NULL,
        status TEXT NOT NULL,
        entry_count INTEGER NOT NULL DEFAULT 0,
        file_count INTEGER NOT NULL DEFAULT 0,
        folder_count INTEGER NOT NULL DEFAULT 0,
        total_logical_bytes INTEGER NOT NULL DEFAULT 0,
        total_physical_bytes INTEGER NOT NULL DEFAULT 0,
        error_count INTEGER NOT NULL DEFAULT 0,
        duration_seconds REAL NOT NULL DEFAULT 0,
        volume_label TEXT,
        filesystem TEXT,
        capacity_bytes INTEGER,
        free_bytes INTEGER
    );
    CREATE TABLE entries (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        snapshot_id INTEGER NOT NULL REFERENCES snapshots(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL,
        parent_path TEXT,
        name TEXT NOT NULL,
        depth INTEGER NOT NULL DEFAULT 0,
        entry_type TEXT NOT NULL,
        extension TEXT,
        kind TEXT NOT NULL,
        uti TEXT,
        mime_type TEXT,
        logical_size INTEGER NOT NULL DEFAULT 0,
        physical_size INTEGER NOT NULL DEFAULT 0,
        created_at REAL,
        modified_at REAL,
        accessed_at REAL,
        deleted_at REAL,
        permissions INTEGER,
        uid INTEGER,
        gid INTEGER,
        owner TEXT,
        group_name TEXT,
        flags INTEGER NOT NULL DEFAULT 0,
        symlink_target TEXT,
        file_id INTEGER,
        is_tombstone INTEGER NOT NULL DEFAULT 0,
        UNIQUE(snapshot_id, relative_path)
    );
    CREATE TABLE tags (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        volume_id INTEGER NOT NULL REFERENCES volumes(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL,
        name TEXT NOT NULL,
        color TEXT,
        created_at REAL NOT NULL,
        UNIQUE(volume_id, relative_path, name)
    );
    CREATE TABLE notes (
        volume_id INTEGER NOT NULL REFERENCES volumes(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL,
        body TEXT NOT NULL,
        updated_at REAL NOT NULL,
        PRIMARY KEY(volume_id, relative_path)
    );
    CREATE TABLE entry_hashes (
        entry_id INTEGER PRIMARY KEY REFERENCES entries(id) ON DELETE CASCADE,
        algorithm TEXT NOT NULL,
        digest TEXT NOT NULL,
        computed_at REAL NOT NULL
    );
    """

    private static let frozenV2ScheduledActionsSQL = """
    CREATE TABLE scheduled_actions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        source_volume_id INTEGER NOT NULL REFERENCES volumes(id) ON DELETE CASCADE,
        source_relative_path TEXT NOT NULL,
        destination_volume_id INTEGER REFERENCES volumes(id) ON DELETE CASCADE,
        destination_relative_path TEXT,
        source_snapshot_id INTEGER,
        source_snapshot_scanned_at REAL,
        fingerprint_type TEXT NOT NULL,
        fingerprint_logical_size INTEGER NOT NULL DEFAULT 0,
        fingerprint_physical_size INTEGER NOT NULL DEFAULT 0,
        fingerprint_modified_at REAL,
        fingerprint_file_id INTEGER,
        fingerprint_symlink_target TEXT,
        fingerprint_name TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL,
        not_before REAL,
        status TEXT NOT NULL DEFAULT 'pending',
        approved_at REAL,
        started_at REAL,
        completed_at REAL,
        resolved_destination_path TEXT,
        working_temp_path TEXT,
        error_message TEXT,
        result_message TEXT
    );
    """

    func testMigrationFromV1PreservesVolumesAndCreatesScheduledActions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("library.sqlite").path

        // Build a frozen v1 Library directly from a literal v1 schema snapshot.
        do {
            let db = try SQLiteDatabase(path: path)
            try db.execute(Self.frozenV1SchemaSQL)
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
        XCTAssertEqual(version, 3)
    }

    func testMigrationFromV2AddsOverrideConflictDefaultingToFalse() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("library.sqlite").path
        do {
            let db = try SQLiteDatabase(path: path)
            try db.execute(Self.frozenV1SchemaSQL)
            try db.execute(Self.frozenV2ScheduledActionsSQL)
            try db.execute("""
            INSERT INTO volumes (id, uuid, kind, name, identity_key, endpoint, created_at, updated_at)
            VALUES (1, 'v2-uuid', 'folder', 'Legacy Folder', 'local:v2:', '/tmp/legacy', 100, 100);
            INSERT INTO scheduled_actions (kind, source_volume_id, source_relative_path, fingerprint_type, created_at, status, not_before)
            VALUES ('delete', 1, 'old.txt', 'file', 100, 'pending', 200);
            """)
            try db.setUserVersion(2)
        }

        let store = try LibraryStore(path: path)
        let actions = try await store.scheduledActions()
        let migrated = try XCTUnwrap(actions.first)
        XCTAssertEqual(migrated.sourceRelativePath, "old.txt")
        XCTAssertEqual(migrated.notBefore, Date(timeIntervalSince1970: 200))
        XCTAssertFalse(migrated.didOverrideConflict)
        XCTAssertEqual(try SQLiteDatabase(path: path).userVersion(), 3)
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
            } catch let error as DiskShelfError {
                guard case .invalidInput(let message) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertTrue(message.contains("Only pending or conflict"), message)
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

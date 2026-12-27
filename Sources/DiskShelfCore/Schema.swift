import Foundation

public enum Schema {
    public static let currentVersion: Int32 = 1

    public static let createTablesSQL = """
    CREATE TABLE IF NOT EXISTS volumes (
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

    CREATE TABLE IF NOT EXISTS snapshots (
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

    CREATE TABLE IF NOT EXISTS entries (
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

    CREATE TABLE IF NOT EXISTS tags (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        volume_id INTEGER NOT NULL REFERENCES volumes(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL,
        name TEXT NOT NULL,
        color TEXT,
        created_at REAL NOT NULL,
        UNIQUE(volume_id, relative_path, name)
    );

    CREATE TABLE IF NOT EXISTS notes (
        volume_id INTEGER NOT NULL REFERENCES volumes(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL,
        body TEXT NOT NULL,
        updated_at REAL NOT NULL,
        PRIMARY KEY(volume_id, relative_path)
    );

    CREATE TABLE IF NOT EXISTS entry_hashes (
        entry_id INTEGER PRIMARY KEY REFERENCES entries(id) ON DELETE CASCADE,
        algorithm TEXT NOT NULL,
        digest TEXT NOT NULL,
        computed_at REAL NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_snapshots_volume_scanned ON snapshots(volume_id, scanned_at DESC);
    CREATE INDEX IF NOT EXISTS idx_entries_snapshot_parent ON entries(snapshot_id, parent_path, name);
    CREATE INDEX IF NOT EXISTS idx_entries_snapshot_path ON entries(snapshot_id, relative_path);
    CREATE INDEX IF NOT EXISTS idx_entries_snapshot_size ON entries(snapshot_id, logical_size);
    CREATE INDEX IF NOT EXISTS idx_entries_snapshot_type ON entries(snapshot_id, entry_type);
    CREATE INDEX IF NOT EXISTS idx_tags_volume_path ON tags(volume_id, relative_path);
    """

    public static func migrate(_ db: SQLiteDatabase) throws {
        let version = try db.userVersion()
        if version < 1 {
            try db.transaction {
                try db.execute(createTablesSQL)
                try db.setUserVersion(1)
            }
        }
        if version > currentVersion {
            throw SQLiteError(code: 0, message: "Library schema version \(version) is newer than supported version \(currentVersion)")
        }
    }
}

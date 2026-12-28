# DiskShelf — Design Specification

- **Date:** 2026-12-27
- **Status:** approved
- **Product:** DiskShelf (`https://github.com/ionutale/diskshelf`)
- **License:** MIT

## Intent

DiskShelf is an offline-first macOS disk catalog inspired by Advanced Disk
Catalog (ADC). A user scans removable disks, local folders, SMB shares, and
FTP/FTPS servers once. DiskShelf records the metadata into a single SQLite
Library, so the contents can be browsed, searched, compared, tagged, and
exported later without the original storage connected.

The product prioritizes performance, a small footprint, system technologies,
and a modern native macOS interface.

## Goals

- Catalog local/removable volumes, local folders, SMB shares, and FTP/FTPS
  roots.
- Store all core filesystem metadata in SQLite.
- Support immutable multi-Snapshot history with Tombstones for deleted entries.
- Provide fast offline substring search with structured filters.
- Compare Snapshots: Added / Removed / Changed / Moved.
- Duplicate Finder with on-demand SHA-256 hashing.
- Free-form tags with optional color and plain-text notes, shared across
  Snapshots by Volume + relative path.
- Export a whole Snapshot or selected folder subtree to CSV (flat) or JSON
  (nested tree), always including Tombstones.
- Treemap visualization with a user-facing Physical/Logical size toggle.
- Modern native three-pane macOS SwiftUI interface.

## Non-goals (v1)

- Persistent live syncing or watching of sources.
- File deletion/editing/management from inside DiskShelf.
- Scheduled/automatic background Scans.
- Archive/ZIP content indexing, thumbnails, OCR, Spotlight import, or xattrs.
- Multiple Libraries or document-based library files.
- Additional localizations beyond English (strings remain localization-ready).
- Mac App Store sandboxed distribution.

## Platform & dependencies

- macOS 14.0+
- Swift 6 / SwiftUI
- System SQLite (`libsqlite3`) through a small Swift wrapper
- System libraries only: `NetFS` / `mount_smbfs` for SMB mounting, system
  `libcurl` for FTP/FTPS, CryptoKit for SHA-256, Security framework for Keychain
- No third-party runtime dependencies
- Direct distribution: Hardened Runtime app, ad-hoc signed in CI by default;
  optional Developer ID signing/notarization via repository secrets; DMG + ZIP
  artifacts.

## Domain model

See `GLOSSARY.md` for canonical vocabulary.

### Library

One automatic SQLite database at
`~/Library/Application Support/DiskShelf/library.sqlite`. Contains Volumes,
Snapshots, Entries, Tags, Notes, and cached hashes.

### Volume

A catalogable storage root.

- Kinds: local folder/volume, removable/local volume, SMB share, FTP/FTPS root.
- Local identity: filesystem volume UUID/serial + canonical path relative to
  the volume root; fallback canonical path. SMB identity: host + share. FTP/FTPS
  identity: scheme + host + port + root path.
- When identity is ambiguous or changed, the app asks whether to reuse an
  existing Volume or create a new one.
- Connection configuration lives in the Library; passwords live only in macOS
  Keychain under the Volume UUID. Anonymous FTP is supported.
- SMB shares are mounted by DiskShelf via macOS NetFS/mount_smbfs and unmounted
  after the Scan. FTP/FTPS is accessed directly.

### Scan

A Scan traverses the Volume root and records metadata.

- Started manually; DiskShelf detects mounted local/removable volumes and
  stores configured SMB/FTP connections. No automatic network connections.
- One Scan runs at a time; additional requests queue. UI stays usable.
- Progress reports phase, current path, files/folders/bytes scanned, elapsed
  time; cancellable.
- Includes hidden files and descends into packages (.app/.bundle/etc.).
- Records symlinks as symlink Entries with their target; does not follow them.
- Records unreadable paths as scan errors and continues.
- Supports per-Volume exclusion glob patterns.

### Snapshot

A complete, immutable record of a Volume produced by one Scan.

- Each Scan creates a new Snapshot containing all currently present Entries.
- Tombstones from the previous Snapshot are carried forward with their original
  deletion timestamp unless the path exists again.
- Entries present in the previous Snapshot but missing from the new Scan become
  new Tombstones with `deleted_at` = time of the Scan that observed absence.
- All Snapshots are kept until the user deletes them.
- Deleting a Snapshot removes only that Snapshot's Entries; tags/notes and the
  Volume remain. Deleting a Volume removes all its Snapshots, tags, and notes
  after confirmation.

### Entry

A file, folder, symlink, or package recorded in a Snapshot.

Stored fields:

- `relative_path` (POSIX `/` separated; root is `""`), `parent_path`, `name`,
  `depth`
- `entry_type`: file / folder / symlink
- `extension`
- `kind` (display label, e.g. "JPEG image", "Folder", "Symlink")
- `uti`, `mime_type`
- `logical_size`, `physical_size` (bytes)
- `created_at`, `modified_at`, `accessed_at`, `deleted_at`
- `permissions` (POSIX mode), `uid`, `gid`, `owner`, `group_name`
- flags: hidden, package, symlink, alias, hardlink duplicate
- `symlink_target`, `file_id` (inode/device-specific identifier)
- `is_tombstone`

### Content Hash

SHA-256 computed on demand, never during ordinary Scans, and cached per Entry.
Used by Duplicate Finder and as an optional content-change signal in Diff.

### Tags & Notes

- Tags: free-form label + optional color, keyed by `(volume_id, relative_path)`.
- Notes: plain text keyed by `(volume_id, relative_path)`.
- Shared across all Snapshots of the Volume and preserved when the path becomes
  a Tombstone.

### Snapshot Diff

Compares two Snapshots of the same Volume:

- Added: path in B not A.
- Removed: path in A not B (or tombstoned in B).
- Changed: same path but kind, size, timestamps, permissions, or cached content
  hash differ.
- Moved/Renamed: different path, matched by stable `file_id` (or cached content
  hash + size when available).
- Result is filterable with counts.

### Duplicate Finder

- Runs on selected Snapshot(s) (default: current Snapshot).
- Groups live file Entries by `logical_size`, then hashes candidates with
  SHA-256 on demand (showing progress, cancellable).
- Groups only files with identical hash and size; same path across Snapshots of
  one Volume is not treated as duplicate noise.
- Shows reclaimable space; supports copy paths, export report, Reveal/Open when
  source connected. No deletion.

### Export

- Scope: entire Snapshot or selected folder subtree.
- Always includes Tombstones (with `deleted_at` and tombstone flag).
- CSV: flat table, one row per Entry, stable column header.
- JSON: nested folder tree with children arrays.
- Streaming writer to disk; ISO-8601 UTC timestamps; integer byte sizes; UTF-8.
- Default filename e.g. `VolumeName-SnapshotDate.csv/json`.

### Search

- Case-insensitive substring matching on name, relative path, extension, kind,
  tags, notes.
- Structured filters: extension/kind, min/max logical size, modified/created/
  deleted date range, Volume, Snapshot scope (current / latest per Volume / all),
  tombstone visibility (exclude by default).
- Sortable results with pagination/limit.

### Treemap

- Shows current folder subtree of selected Snapshot.
- Area by physical size by default; user-facing toggle to logical size.
- Colors by file kind from stable palette.
- Click selects Entry (updating inspector); double-click folder opens/zooms;
  breadcrumb/back navigation.
- Excludes Tombstones; aggregates tiny items into a non-selectable
  "N smaller items" block.

## UI

- Native SwiftUI three-pane window:
  - Sidebar: Library header + clickable Volumes only (no nested Snapshot rows);
    add source menu (Scan Folder, Scan Mounted Volume, Add SMB Share, Add
    FTP/FTPS Server); volume context menu (Rescan, Edit, Delete Volume).
  - Main: toolbar with breadcrumb and Snapshot picker menu (select Snapshot,
    Compare Snapshots, Delete Snapshot), List/Treemap mode picker, search field
    and filters, Scan, Export, Duplicate Finder. List view is a sortable table
    of current folder children with columns Name, Kind, Size, Modified, Tags;
    double-click enters folders; breadcrumb navigates up.
  - Inspector: selected Entry metadata plus tag editor (color) and notes
    editor; works for Tombstones.
- Scan progress sheet/status bar with cancel; queued scan indication.
- Sheets for Add SMB, Add FTP/FTPS, Duplicate Finder, Snapshot Diff.
- Add SMB uses a Finder-like single server-address field with optional mounted-share
  prefill from Finder (host/share/username); Share and Display Name live under
  collapsed Advanced Options. Add FTP/FTPS keeps Server, Username, Password primary
  with protocol, port, root path, and display name under Advanced Options.
- Native macOS materials, SF Symbols, semantic colors, dark mode, keyboard
  shortcuts (Search, Scan, Export, Back).
- No shadows on text.

## Persistence schema (SQLite)

Tables: `schema_version`, `volumes`, `snapshots`, `entries`, `tags`, `notes`,
`entry_hashes`.

Key columns:

- `volumes(id, uuid UNIQUE, kind, name, identity_key, endpoint, username,
  filesystem, capacity_bytes, created_at, updated_at, last_scanned_at)`
- `snapshots(id, volume_id FK cascade, scanned_at, status, entry_count,
  file_count, folder_count, total_logical_bytes, total_physical_bytes,
  error_count, duration_seconds, volume_label, filesystem, capacity_bytes,
  free_bytes)`
- `entries(id, snapshot_id FK cascade, relative_path, parent_path, name, depth,
  entry_type, extension, kind, uti, mime_type, logical_size, physical_size,
  created_at, modified_at, accessed_at, deleted_at, permissions, uid, gid,
  owner, group_name, flags, symlink_target, file_id, is_tombstone,
  UNIQUE(snapshot_id, relative_path))`
- `tags(id, volume_id FK cascade, relative_path, name, color, created_at,
  UNIQUE(volume_id, relative_path, name))`
- `notes(volume_id FK cascade, relative_path, body, updated_at,
  PRIMARY KEY(volume_id, relative_path))`
- `entry_hashes(entry_id PK FK cascade, algorithm, digest, computed_at)`

Indexes: `(snapshot_id, parent_path, name)`, `(snapshot_id, relative_path)`,
`(snapshot_id, logical_size)`, `(snapshot_id, entry_type)`,
`tags(volume_id, relative_path)`.

## Architecture

- `DiskShelfCore` (Swift library): models, SQLite wrapper + migrations,
  `LibraryStore` (actor/serialized), local scanner, FTP client, SMB mounter,
  Keychain abstraction, identity resolver, snapshot/diff/duplicates/search/
  export/treemap services.
- `DiskShelf` (SwiftUI executable target): app entry, `AppModel`, views,
  sheets, panels, UI helpers.
- `DiskShelfCoreTests`: XCTest coverage of core behavior on temp directories
  and temp SQLite databases plus parsers with fixtures.

## Testing & acceptance

- Local scan metadata parity for files/folders/symlinks/packages/hidden/
  unicode names; physical/logical sizes; dates; permissions.
- Scans produce immutable snapshots; rescan creates tombstones with correct
  deletion timestamps; reappearing files clear tombstones.
- Tags/notes survive Snapshots and Tombstones; deleting snapshot keeps them;
  deleting volume removes them.
- Search substring + filters + scopes; SQL-injection-safe bound queries;
  unicode.
- Snapshot Diff classifications + counts.
- Duplicate Finder: size prefilter, on-demand SHA-256, progress/cancel,
  identical-content detection.
- CSV flat + JSON nested export includes tombstones; streaming; special chars.
- Treemap layout deterministic, positive areas, respects bounds, aggregates
  overflow.
- FTP listing parser fixtures; FTP URL/identity building; Keychain
  abstraction tested with fake; SMB identity/mount command building.
- Full `swift test` passes; Release app builds and launches with the
  synthetic fixture; CI workflow runs tests/build.

## Performance target

- Designed for ~100k Entries per Volume (and a few Volumes/Snapshots in one
  Library).
- Batched SQLite transactions (e.g. 1000 rows), WAL, indexes; scan keeps UI
  responsive and is cancellable.
- Search/browse over 100k entries remains interactive.

# DiskShelf v1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans or subagent-driven-development. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship a native macOS SwiftUI disk catalog (DiskShelf) backed by system SQLite that scans local/removable folders, SMB-mounted shares, and FTP/FTPS roots into immutable Snapshots with search, diff, duplicates, tags/notes, export, and treemap.

**Architecture:** `DiskShelfCore` Swift library owns SQLite schema and all business logic (scanning, snapshots, tombstones, search, diff, duplicates, exports, treemap math, FTP/SMB/Keychain abstractions). `DiskShelf` SwiftUI executable is a thin three-pane UI over `AppModel` calling `LibraryStore` actor. Tests target `DiskShelfCore` with temp dirs/SQLite.

**Tech Stack:** Swift 6, SwiftUI, XCTest, system `libsqlite3`, system `libcurl` via C shim, Security framework, NetFS/mount_smbfs, CryptoKit.

**Spec:** `docs/superpowers/specs/2026-12-27-diskshelf-design.md`

## Global Constraints

- macOS 14.0+ deployment target; Swift 6 package.
- No third-party runtime dependencies.
- One auto Library at `~/Library/Application Support/DiskShelf/library.sqlite`.
- Passwords only in macOS Keychain.
- All SQLite values bound; no SQL string interpolation of user values.
- One Scan at a time; batched transactions; cancellable.
- CSV/JSON export always includes Tombstones.
- MIT license.

## Review Focus

- Unreadable files/folders and symlink cycles during local scans.
- Unicode paths and SQL-special characters round-tripping in DB/search/export.
- Snapshot rescan/tombstone semantics (carry-forward, reappearance, deletions).
- Tag/note persistence across Snapshots and snapshot/volume deletion.
- Duplicate and diff correctness when hashes are absent/present and across snapshots.

---

### Task 1: Package scaffold, models, SQLite wrapper, migrations
**Files:** `Package.swift`, `Sources/CSQLite/*`, `Sources/CCurl/*`, `Sources/DiskShelfCore/{Models,SQLite,Schema}.swift`, `Tests/DiskShelfCoreTests/...`
**Produces:** `SQLiteDatabase`, `SQLiteStatement`, `Models` (Volume, Snapshot, Entry, Tag, Note, filters, diff/dup results), schema v1.
**Steps:** write failing schema/model tests; implement; `swift test`; commit.

### Task 2: LibraryStore: volumes, snapshots, entries, annotations
**Files:** `Sources/DiskShelfCore/LibraryStore.swift`, `Sources/DiskShelfCore/LibraryPaths.swift`
**Produces:** actor `LibraryStore` with `open/close`, create/update/delete volumes, `latestSnapshot`, `createSnapshot(volumeID:entries:metadata:...)`, children query, entry lookup, tag/note CRUD, ancestors. Tests for volume/snapshot lifecycle, tombstones, tag/note persistence and cascade delete.

### Task 3: Local scanner + metadata + identity
**Files:** `LocalScanner.swift`, `Metadata/EntryClassifier.swift`, `VolumeIdentity.swift`
**Produces:** POSIX/lstat scanner yielding `ScanEntry` batches with metadata, symlink no-follow, hidden/package flags, permissions/owner, physical size; exclusion glob; progress/cancel; identity resolver for local/removable/SMB/FTP. Tests on temp fixture.

### Task 4: Search/filter + Snapshot Diff + tombstones integration
**Files:** `SearchService.swift`, `DiffService.swift`
**Produces:** `LibraryStore.search(query:filters:scope:)`, `DiffService.diff(base:candidate:)` -> Added/Removed/Changed/Moved with hashes/mtime/size/fileID. Tests.

### Task 5: Duplicate Finder (on-demand SHA-256)
**Files:** `HashService.swift`, `DuplicateFinder.swift`
**Produces:** size grouping -> candidate hashing via injectable hasher -> `DuplicateGroup` results, progress/cancel, cache `entry_hashes`; export duplicate CSV/JSON. Tests with temp files.

### Task 6: CSV/JSON export
**Files:** `ExportService.swift`
**Produces:** streaming flat CSV + nested JSON tree with tombstones; ISO-8601 dates; tests.

### Task 7: FTP/FTPS client + SMB mounter + Keychain
**Files:** `FTPClient.swift`, `FTPListingParser.swift`, `SMBMounter.swift`, `KeychainStore.swift`, `CCurl` target.
**Produces:** libcurl-backed FTP listing/download client with injectable transport for tests, MLSD/Unix LIST parser, volume identity; SMB mount/unmount via mount_smbfs/NetFS with command builder; Keychain protocol + real implementation. Tests on parser/identity/keychain fake.

### Task 8: Treemap layout + scan coordinator
**Files:** `TreemapLayout.swift`, `ScanCoordinator.swift` (or AppModel manages queue)
**Produces:** deterministic squarified layout with aggregation, physical/logical metrics; tests. Scan queue (one active) and progress callbacks.

### Task 9: SwiftUI app (three-pane, browser, inspector, treemap, sheets)
**Files:** `Sources/DiskShelf/*.swift`
**Produces:** `DiskShelfApp`, `AppModel`, sidebar, list browser with breadcrumb, inspector tags/notes, treemap mode, scan progress, add source sheets (Local/SMB/FTP), export, diff sheet, duplicate sheet. Verify build/run and launch smoke.

### Task 10: Packaging, CI, README, GitHub
**Files:** `Scripts/package-app.sh`, `.github/workflows/ci.yml`, `.github/workflows/release.yml`, `README.md`
**Produces:** universal/ad-hoc app bundle + DMG; CI `swift test`/Release build; create `ionutale/diskshelf`, push, verify.

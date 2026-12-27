# DiskShelf

DiskShelf is a lightweight, offline-first macOS disk catalog. Scan removable
disks, local folders, SMB shares, and FTP/FTPS servers once, then browse,
search, compare, tag, and export everything later without the source connected.

## Features

- **SQLite catalog** — one Library stores Volumes, immutable Snapshots,
  Entries, tags, notes, and on-demand content hashes
- **Sources** — local/removable disks, local folders, SMB shares (mounted via
  macOS NetFS; enter a Finder-style server address, with mounted Finder shares
  detected automatically and advanced fields collapsed), and FTP/FTPS servers
- **Rich metadata** — name, path, type/UTI/MIME, extension, logical and physical
  size, created/modified/accessed/deleted timestamps, permissions, owner/group,
  flags, symlink target, file ID/inode, and volume metadata
- **Snapshots & tombstones** — every Scan writes a complete immutable Snapshot;
  missing entries become Tombstones with a deletion timestamp
- **Search & filters** — offline substring search on name, path, kind, tags,
  notes, combined with size/date/kind/Volume/Snapshot filters
- **Snapshot Diff** — Added, Removed, Changed, and Moved entries between two
  Snapshots
- **Duplicate Finder** — size prefilter + on-demand SHA-256 hashing for the
  selected Snapshot(s)
- **Tags & notes** — free-form tags with optional color and plain-text notes,
  shared across Snapshots by Volume + relative path
- **Treemap** — visual disk usage map with a Physical/Logical size toggle
- **Export** — streaming CSV (flat rows) and JSON (nested tree) for a whole
  Snapshot or selected folder; Tombstones are always included
- **Scheduled File Actions** — queue permanent Delete or Move actions from any
  Snapshot while a Volume is offline, optionally gate them with **Not before**,
  and approve them explicitly once all required Volumes are online. Live
  metadata is verified against the recorded Snapshot fingerprint (with Run
  Anyway for metadata conflicts and hard blocks for missing sources/destination
  folders), destinations auto-rename instead of overwriting, cross-Volume moves
  copy → verify size and SHA-256 → delete the source across local/removable
  disks, SMB, and FTP/FTPS, Approve All Ready runs eligible actions sequentially,
  affected Volumes are rescanned automatically, and final actions stay in
  History until cleared

## Requirements

- macOS 14 or later
- Xcode 16 or later with the Swift 6 toolchain (CI builds on the `macos-26` runner)

## Build & run

```sh
swift build
swift test
swift run DiskShelf
```

Build a Release app bundle and DMG:

```sh
./Scripts/package-app.sh
```

Artifacts are written to `dist/`. The script ad-hoc signs by default for local testing;
set `MACOS_SIGNING_IDENTITY` (plus `APPLE_ID`, `APPLE_TEAM_ID`, and
`APPLE_APP_SPECIFIC_PASSWORD`) to sign with a Developer ID and notarize. Release tags in
CI require those signing/notarization secrets unless the repository variable
`ALLOW_ADHOC_RELEASE=true` explicitly opts into an unsigned test release.

## Library storage

The Library lives at:

```text
~/Library/Application Support/DiskShelf/library.sqlite
```

It is a single SQLite database. Remote passwords are stored only in the macOS
Keychain, never in SQLite.

## License

MIT — see [LICENSE](LICENSE).

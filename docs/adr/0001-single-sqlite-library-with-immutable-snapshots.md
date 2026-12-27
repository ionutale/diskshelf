# Single SQLite Library with immutable full Snapshots

DiskShelf keeps all catalog data in one local SQLite Library
(`~/Library/Application Support/DiskShelf/library.sqlite`). Each Scan of a
Volume writes a complete, immutable Snapshot: entries currently present plus
Tombstones carried forward from earlier Snapshots, with the original deletion
timestamp preserved, and entries that disappeared in this Scan recorded as new
Tombstones stamped with the time of that Scan. Tags and notes are stored by
Volume + relative path, so they survive Snapshots and deleted paths.

We chose full immutable Snapshots over a single temporal-row model or a
latest-state-plus-change-log model because it makes Snapshot Diff, tombstone
handling, and browsing an arbitrary historical Snapshot simple and reliable.
At the 100k-entries-per-Volume target the duplicated metadata is affordable.
All Scans run one at a time in batched transactions, so write contention is
bounded. Deleting a Snapshot removes only that Snapshot's entries; deleting a
Volume removes its Snapshots and annotations.

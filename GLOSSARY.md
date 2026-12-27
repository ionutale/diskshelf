# DiskShelf

An offline-first macOS disk catalog for recording storage sources and browsing, searching, comparing, and exporting their contents without the original storage connected.

## Language

**DiskShelf**:
An offline-first macOS disk catalog that records Volume Snapshots for browsing, searching, comparing, and exporting without the original storage connected.
_Avoid_: ADC clone, disk inventory, file browser

**Library**:
The user's single collection of cataloged Volumes, Snapshots, Entries, tags, and notes.
_Avoid_: catalog, database, archive

**Volume**:
A catalogable storage root: a removable or local disk, local folder, SMB share, or FTP/FTPS root.
_Avoid_: source, disk, drive, share

**Scan**:
The act of traversing a Volume to produce a Snapshot.
_Avoid_: crawl, index, import

**Snapshot**:
A complete, immutable record of a Volume produced by one Scan; it contains the current Entries plus Tombstones carried forward from earlier Snapshots.
_Avoid_: backup, version, scan

**Entry**:
A file, folder, symlink, or package recorded in a Snapshot.
_Avoid_: item, node, file

**Tombstone**:
An Entry that was present in an earlier Snapshot but is missing from a later Scan; retained with the time of the Scan that first observed it missing and carried forward in later Snapshots.
_Avoid_: ghost, deleted file

**Tag**:
A free-form label with an optional color attached to a Volume-relative path; shared by Entries at that path across all Snapshots of the Volume.
_Avoid_: label, keyword, category

**Note**:
Free-form plain text attached to a Volume-relative path; shared by Entries at that path across all Snapshots of the Volume.
_Avoid_: comment, description

**Content Hash**:
A digest of a file's bytes computed on demand for Duplicate Finder and content-change checks; ordinary Scans do not compute it.
_Avoid_: checksum, fingerprint

**Snapshot Diff**:
A comparison between two Snapshots of the same Volume that classifies entries as Added, Removed, Changed, or Moved.
_Avoid_: comparison, delta

**Duplicate Group**:
A set of Entries in the selected Snapshots confirmed by Content Hash to have identical file contents.
_Avoid_: duplicate set, clone group

**Treemap**:
A visual folder-subtree map where rectangle area represents physical or logical size and color represents file kind.
_Avoid_: disk map, block map

**Scheduled Action**:
A persistent, user-created request to Move or Delete one Entry, optionally with a Not-before time and requiring explicit approval before execution.
_Avoid_: job, task, deferred command

**Not-before**:
An optional date/time on a Scheduled Action; approval is unavailable before it but is still required afterward.
_Avoid_: timer, cron, run-at

**Action Conflict**:
A state where the live source no longer matches the recorded Snapshot fingerprint, requiring an explicit **Run Anyway** override and confirmation before execution. A missing source or missing destination folder is a non-overridable conflict that can only be cancelled or fixed.
_Avoid_: stale error, validation warning

**Volume Availability**:
Whether a required Volume is currently reachable (online) or not (offline with a reason), checked when Scheduled Actions opens, on Refresh, and before execution.
_Avoid_: connection state, mount status

**Action History**:
Finalized Scheduled Actions (completed, failed, or cancelled) retained for review until cleared.
_Avoid_: log, audit trail

# 04: Same-Volume Move for local/removable Volumes

**What to build:** Users can schedule Move for a local/removable entry to another folder on the same Volume, with an optional Not-before time. The Move sheet chooses a destination folder from the Volume's latest Snapshot (or an editable relative path) and a destination filename. Execution verifies the fingerprint, rejects destination-inside-source, moves/renames within the Volume, auto-renames the destination when it already exists, records history, and rescans the Volume.

**Blocked by:** 03.

**Status:** ready-for-agent

- [ ] Schedule Move opens from browser context menu and Inspector for local/removable entries and offers destination folder picker plus filename and optional Not-before.
- [ ] Validation rejects invalid relative paths, same source/destination, and destinations inside the source path.
- [ ] Approve/execution reuses fingerprint verification, Conflict/Run Anyway, online checks, and Not-before gating.
- [ ] Same-Volume move handles files, folders, and symlinks and auto-renames colliding destinations (`name 2.ext`, `Photos 2`, etc.).
- [ ] Resolved destination path is recorded in history; affected Volume is rescanned.
- [ ] Tests cover validation, move/rename, auto-rename variants, conflicts, execution status, and rescan reporting.

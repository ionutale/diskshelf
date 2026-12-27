# 02: Local Delete approval, execution, fingerprint verification, and rescan

**What to build:** A user can approve a pending local/removable Delete schedule. Approval shows a destructive confirmation, verifies the live source against the recorded Snapshot fingerprint before touching anything, permanently deletes the item (recursively for folders, without following symlinks), records Running/Completed/Failed/Conflict statuses and history, and automatically rescans the affected online local/removable Volume into a new Snapshot.

**Blocked by:** 01.

**Status:** ready-for-agent

- [ ] Approve is available for pending local/removable Delete actions when the source exists; confirmation makes permanent deletion explicit.
- [ ] Live fingerprint checks cover existence, entry type, logical size, modified time, local file ID, and symlink target; mismatches become Conflict and missing sources block execution.
- [ ] Metadata mismatch requires explicit Run Anyway or Cancel; missing source cannot be run anyway.
- [ ] Permanent delete handles files, symlinks (as links, not targets), and recursive folders; errors leave a Failed result with details.
- [ ] Action statuses/history update through Pending → Running → Completed/Failed/Conflict, with completion error/summary recorded.
- [ ] After execution the affected Volume is rescanned into a new Snapshot and the UI reloads.
- [ ] Tests cover matching/mismatching fingerprints, missing source, Run Anyway, recursive delete, failure handling, statuses, and affected-volume reporting/rescan.

# DiskShelf — Scheduled File Actions

- **Date:** 2026-12-27
- **Status:** implemented
- **Scope:** Offline creation of scheduled Move/Delete actions, optional not-before time,
  online detection, explicit approval, execution across local/removable/SMB/FTP/FTPS
  Volumes, and automatic rescans afterward.

## Intent and why

DiskShelf today is a read-only catalog: users can browse Snapshots offline, but changing
files always requires remembering to do it later directly on the disk/share/server. The
goal is to let the user queue file operations while a source is offline, then return to a
single Scheduled Actions view when the source is online, review each queued action, and
approve it explicitly before any filesystem change happens.

## Goals

- Create Move and Delete actions for Entries from any Snapshot of a Volume.
- Allow an optional **Not before** date/time per action.
- Never execute based on a timer: even when due and online, an action runs only after
  explicit approval.
- Show pending actions with source online/offline status, due/not-due state, conflict
  state, and execution progress/results.
- Support every Volume kind: local folder, removable disk, SMB, FTP, FTPS.
- Support same-Volume moves/renames and cross-Volume moves between cataloged Volumes.
- Protect against stale Snapshot data and accidental overwrites.
- Rescan affected Volumes after approved actions finish.
- Keep full action history until cleared.

## Non-goals

- Trash/undo for deletes: **all Delete actions are permanent**.
- Scheduled actions that run automatically without approval.
- Arbitrary filesystem paths not represented by a cataloged Volume (destination must be a
  cataloged Volume).
- Fine-grained permission editing, copy-only actions, or bulk rename rules.
- Executing actions while DiskShelf is closed (no external daemon/launchd helper).

## Settled decisions (from design conversation)

1. **Queue + optional date/time**: pending actions live in SQLite; optional Not-before
   date/time gates approval, but approval is always required.
2. **Move destination**: same Volume or another cataloged Volume.
3. **Delete semantics**: always permanent delete on every source; UI must clearly warn
   before approval.
4. **Online check**: check when Scheduled Actions opens and on manual Refresh; Approve is
   enabled only when required Volumes are online and the Not-before time has passed;
   approving executes immediately.
5. **Stale entries**: verify live path against the recorded Snapshot fingerprint before
   execution; mismatch marks the action **Conflict** and requires explicit **Run Anyway**
   or **Cancel**.
6. **Post-execution**: automatically rescan affected online Volumes to create new
   Snapshots (including Tombstones).
7. **Source Snapshot**: scheduling is allowed from any Snapshot; execution verifies the
   live source.
8. **Destination conflicts**: auto-rename the destination (`name 2.ext`, `name 3.ext`, …)
   instead of overwriting.
9. **Cross-Volume scope**: all Volume kinds may be source and destination.
10. **Overlaps**: overlapping actions are allowed; approved actions run sequentially in
    creation order.

## Approaches considered

1. **Unified operation backend + persistent queue (chosen).**
   Add a `scheduled_actions` SQLite table and a small `FileOperationBackend` abstraction:
   `MountedFileBackend` for local/removable/SMB and `FTPFileBackend` (with `FTPClient`
   over libcurl) for FTP/FTPS. `ScheduledActionExecutor` owns fingerprint verification,
   auto-renaming, status transitions, and affected-Volume reporting; `TransferEngine`
   implements cross-Volume copy→verify→delete, `ScheduledActionRules` and
   `ActionFingerprintVerifier` implement validation and verification,
   `ScheduledActionBatchExecutor` runs actions sequentially, `ScheduledActionRecovery`
   handles interrupted/partial cleanup, `VolumeAvailabilityChecker` checks online state,
   and `VolumeBackendFactory` opens backend sessions (mounting SMB via `SMBMounter` /
   NetFS). UI views drive it through `AppModel`. One safety path for every protocol;
   core logic testable without the UI.
2. **Per-source branches in AppModel (rejected).**
   Less up-front structure, but duplicates verification, progress, conflict, and
   cross-Volume logic across source kinds and becomes hard to test and reason about.
3. **Catalog-only intents + external helper script (rejected).**
   Does not provide in-app approval execution or protocol support and is fragile
   operationally.

## Domain model

### Scheduled Action

A user-created, persistent request to Move or Delete one Entry from a Volume.

Fields:

- `id` (creation order), `kind` (`move` / `delete`)
- source: `source_volume_id`, `source_relative_path`
- destination (Move only): `destination_volume_id`, `destination_relative_path`
  (full destination path including desired filename)
- recorded source Snapshot context: `source_snapshot_id`, `source_snapshot_scanned_at`
  (display only; not a FK dependency for execution)
- recorded fingerprint: entry type, logical size, physical size, modified timestamp,
  file ID (where available), symlink target, name
- `created_at`
- `not_before` (nullable)
- `status`: `pending`, `conflict`, `running`, `completed`, `failed`, `cancelled`
- `approved_at`, `started_at`, `completed_at`
- `resolved_destination_path` (actual path after auto-rename)
- `working_temp_path` (cross-Volume temporary copy awaiting commit/cleanup)
- `override_conflict` (records that an explicit **Run Anyway** override was used)
- `error_message`, `result_message`

Rules:

- Actions persist forever in history until cleared; clearing removes only final states
  (`completed`, `failed`, `cancelled`), never pending/running.
- Deleting a Volume deletes its scheduled actions (cascade), with the existing Volume
  delete warning also mentioning pending actions.
- Move validation: source path != destination path; destination path must not be inside
  the source path (no moving a folder into itself); no absolute paths or `..`
  components; paths are normalized POSIX relative paths.
- **Nested/overlapping Volumes:** cataloged Volumes may point at overlapping physical
  folders (for example `/Users/me` and `/Users/me/Documents`). At scheduling time,
  compare normalized endpoints to reject obvious source/destination containment. At
  execution time, resolve each online Volume's real physical root: if both Volumes
  resolve to the same physical root, treat the Move as a same-Volume Move; if the
  destination would resolve inside the source tree (including via a nested Volume),
  reject the action with a clear overlap error. Copy-into-self is never allowed.
- **Running actions:** `Cancel` is available only for `pending` and `conflict` rows.
  Once an action is `running`, it cannot be cancelled in v1; `Approve All Ready`
  transitions each action to `running` only when its turn starts, so remaining actions
  stay `pending` and can still be cancelled.
- Description of status for UI: **Pending** (ready/due, not due, source offline),
  **Conflict**, **Running**, **Completed**, **Failed**, **Cancelled**; final-state rows
  appear under History.

### Approval and conflicts

- Approval is explicit and always required. Optional Not-before disables Approve until
  that time passes.
- Required Volumes online: source for Delete; source and destination for Move.
- Fingerprint verification before running:
  - missing live source → Conflict; cannot Run Anyway (only Cancel/fail)
  - type, size, modified time, file ID, or symlink target mismatch → Conflict;
    user chooses **Run Anyway…** (with explicit confirmation) or **Cancel**
  - verification only reads metadata; for directories it checks the folder exists, is a
    folder, and recorded file ID/modified time where available.
- Conflict checks run when Scheduled Actions checks/refreshes and again immediately
  before execution.
- Approve confirmation dialog summarizes: operation, source `Volume:path`, destination
  for Move, permanent-delete warning for Delete, Not-before state, and any conflict
  override.

### Execution order

- Approving one action executes it immediately in the background.
- **Approve All Ready** (`ScheduledActionBatchExecutor`) executes eligible actions sequentially in creation order; each
  action is verified and marked `running` only when its turn starts (there is no
  persisted "approved but not started" state).
- Overlapping actions are allowed; later actions verify the live source after earlier
  actions ran, so they naturally succeed or become Conflict/Failed.
- A failed action records its error and does not stop remaining approved actions.
- **Run Anyway** is the explicit override for a metadata Conflict. It is enabled only
  when the required Volumes are online, the Not-before time has passed, and the live
  source still exists; confirming it records the override and executes immediately.
  Missing source or missing destination parent cannot be overridden with Run Anyway.

## Recovery after quit or crash

Execution is in-process only; there is no background daemon and no automatic resume.
On Library open, any action still marked `running` is reconciled to `failed` with an
"Interrupted by app quit" message. Pending actions remain pending. If a cross-Volume
move left a temporary destination tree, its path is stored in the action's
`working_temp_path`; startup tries to remove it when the destination Volume is online
(`.diskshelf-partial-*` names only inside that Volume root), otherwise cleanup is retried
on the next online check or before the next action batch on that Volume. A Volume with
a `running` action cannot be deleted until execution finishes/fails.

## Storage

Schema migrations use `PRAGMA user_version`. Version 2 creates `scheduled_actions`;
version 3 adds `override_conflict`. Current schema version is 3.

```sql
CREATE TABLE scheduled_actions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    kind TEXT NOT NULL,                  -- move/delete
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
    result_message TEXT,
    override_conflict INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_scheduled_actions_status ON scheduled_actions(status, created_at, id);
CREATE INDEX idx_scheduled_actions_source ON scheduled_actions(source_volume_id);
```

`LibraryStore` gains CRUD/conditional status-transition methods; migrations from frozen
v1/v2 fixtures are tested to the current version.

## Online detection

`VolumeAvailability` (checking, online, offline(reason)) per Volume.

- Local/folder: folder exists and is readable.
- Removable: stored endpoint exists; otherwise locate a mounted volume matching the
  Volume UUID parsed from its identity key and reconstruct the relative root.
- SMB: mount with stored Keychain credentials in a temporary dedicated mount point
  without UI prompts, verify root listing, then unmount. Missing/failed credentials
  report offline with reason.
- FTP/FTPS: lightweight root listing via libcurl with stored credentials/timeout;
  failure reports offline with reason.
- Checks run concurrently off the main thread when the Scheduled Actions view opens and
  on Refresh; UI remains usable and shows per-Volume status.

## Operations architecture

### Backends

`FileOperationBackend` session per online Volume:

- **MountedFileBackend** (local/removable/SMB): opened from a resolved root URL; uses
  FileManager/POSIX within that root. SMB is mounted once per execution batch and
  unmounted afterward.
- **FTPFileBackend** (FTP/FTPS): extends `FTPClient`/libcurl with list/stat, MKD/RMD,
  DELE, RNFR/RNTO, download and upload (streaming with temporary files).

Backend primitives: `stat`, `list`, `ensureDirectory`, `rename`, `deleteFile`,
`deleteDirectory`, `download`, `upload`, `moveOnVolume`.

### Action execution

`ScheduledActionExecutor` (core service, async, injectable backends for tests; uses
`TransferEngine`, `ScheduledActionRules`, and `ActionFingerprintVerifier`):

1. Load action, re-verify Not-before, availability, and fingerprint (unless override).
2. Open sessions for required Volumes.
3. Verify destination parent folder exists live; otherwise fail with clear error.
4. **Same-Volume Move**: rename/move within backend; auto-rename destination if occupied;
   reject destination-inside-source.
5. **Same-Volume Delete**: permanent recursive delete; files/link or directory tree.
6. **Cross-Volume Move**:
   - Recursively copy source (files, folders, symlinks) to a unique temporary name/path
     next to the destination.
   - Verify copied content (byte size and SHA-256 for files; recursive tree completeness)
     before finalizing; rename temporary destination to the auto-renamed final path.
   - Only after all copied items verify, delete the source tree.
   - On copy/verify failure: remove partial destination tree, leave source untouched.
   - On source-delete partial failure: mark action Failed with details; destination remains
     complete; rescan affected Volumes.
   - Symlinks are moved/deleted as links, never followed; cross-Volume copy of a symlink
     to a backend that cannot recreate links (FTP) fails with a clear error.
7. Persist status transitions, `resolved_destination_path`, error/result, timestamps.
8. Return affected Volume IDs after any modification (or partial attempt) for rescan.

### Auto-rename rule

If destination path exists: insert ` 2`, ` 3`, … before the final extension
(e.g. `report.pdf` → `report 2.pdf`, `Photos` → `Photos 2`; hidden files and packages
follow the same helper). Never overwrite. Result recorded in history.

### Post-action rescan

After an approved batch completes, AppModel enqueues normal Scans for all affected
Volumes that are online, using the existing scan queue/sheet/progress/cancel machinery.
New Snapshots capture moves/deletions and Tombstones. Rescan errors are reported
separately; action results remain recorded.

## UI

### Scheduling entry points

- Context menu on browser rows/treemap blocks and buttons in Inspector:
  - **Schedule Move…**
  - **Schedule Delete…**
- **Schedule Move sheet**: source summary; Destination Volume picker (defaults to source
  Volume); destination folder picker (folder list from destination's latest Snapshot,
  plus editable relative path); destination filename (defaults to a valid non-conflicting
  name based on the source name, e.g. `report 2.pdf`); optional **Not before** toggle +
  date/time picker; validation messages; Create button.
- **Schedule Delete sheet**: source summary (Volume, path, type, size, Snapshot);
  permanent-delete warning; optional **Not before** toggle + date/time picker; Create
  button. Explicit red destructive styling.

### Scheduled Actions view

- Sidebar entry **Scheduled Actions** above Volumes, with a count badge for pending +
  conflict actions. Selecting it shows the Scheduled Actions view in the main pane.
- Header: Refresh/Check Sources button, Approve All Ready button, per-Volume status
  chips (Checking / Online / Offline reason).
- Pending section in creation order: row shows Move/Delete badge, source → destination,
  created time, Not-before state, status badge/reason. Actions per row:
  - **Approve…** enabled only when due, all required Volumes online, and no conflict
  - **Run Anyway…** for metadata conflicts (explicit confirmation); not for missing
    source
  - **Cancel**
  - **Running** row shows progress/current path; **Conflict** shows reasons.
- History section with filter for Completed/Failed/Cancelled, result details, resolved
  destination path, and **Clear History** (never clears pending/running).
- Approval confirmation dialogs clearly state permanent deletion is irreversible.

## Verification matrix and conflict transitions

Fingerprint checks are re-evaluated on every online refresh and immediately before
execution. Conflict is not sticky: if the live entry matches again, the action returns
to `pending`; otherwise it stays `conflict` until overridden (Run Anyway) or cancelled.

| Field | Local / Removable | SMB | FTP / FTPS |
|---|---|---|---|
| Exists + entry type | required | required | required |
| File logical size | exact | exact | exact |
| File modified time | compare, ±2 s tolerance | compare, ±2 s tolerance | compare when listing provides it, ±60 s tolerance |
| Directory modified time | compare, ±2 s tolerance | compare, ±2 s tolerance | compare when provided, ±60 s tolerance |
| File ID | compare (`st_ino`) | do not compare (synthetic/unstable inode) | not available, skip |
| Symlink target | compare when recorded | compare when recorded | compare when recorded |
| Physical size / directory aggregate size | ignore for verification | ignore | ignore |

For directories, existence and type (folder) are required; a live missing source or
missing destination parent is a Conflict that cannot be Run Anyway. Run Anyway applies
only to metadata mismatches where the live source still exists.

## Safety and error handling

- All paths validated/normalized; reject empty/absolute/`..` and destination inside source.
- No overwrites anywhere; auto-rename only.
- Fingerprint mismatch blocks execution unless explicitly overridden; missing source can
  only be cancelled/failed.
- Source deletion in cross-Volume moves happens only after destination copy verification.
- Partial failures clean up temporary destination; partial source deletion is reported.
- Credentials stay in Keychain; online checks suppress interactive SMB auth dialogs.
- Shell/SQL: all values bound; no SQL interpolation of user strings.
- Rescan errors surfaced without losing action results.

## Testing and acceptance

- Core XCTest coverage:
  - Schema v1→v3 and v2→v3 migrations from frozen fixtures, plus ScheduledAction
    CRUD/conditional transitions/status/history/cascade delete.
  - Validation (paths, destination-inside-source, same source/dest).
  - Not-before gating; status transitions; Approve All Ready creation order; overlapping
    sequential behavior.
  - Fingerprint verify: match, missing, type/size/mtime/fileID/symlink mismatch, Run
    Anyway success, missing source blocked.
  - Same-Volume Move auto-rename (file with extension, folder, hidden file), folder move,
    permanent recursive Delete.
  - Cross-Volume Move local→local with copy→verify→delete, destination auto-rename,
    failure cleanup/rollback of destination, source untouched on copy failure.
  - Backend tests for mounted filesystem and mocked/FTP-listing/command parsing;
    availability checks for local/removable (mounted-volume resolution), SMB lifecycle,
    and FTP failure states.
  - Affected-Volume reporting and integration with AppModel rescan queue (enqueue once
    per affected online Volume).
- UI smoke: schedule Move and Delete offline, set Not-before, reopen Scheduled Actions,
  check online status, approve, observe progress + history + new Snapshot; verify no
  execution without approval; verify permanent-delete warning.
- `swift test` full suite passes; universal Release package builds.

## Design calls made while resolving builder questions

- Nested/overlapping Volumes handled by physical-root resolution at execution and
  endpoint containment checks at scheduling; same physical root becomes a same-Volume
  move.
- Interrupted `running` actions are marked failed on next launch, never auto-resumed;
  temporary destination trees are cleaned via `working_temp_path`.
- Exact fingerprint tolerance matrix above; SMB file IDs ignored, FTP mtimes tolerant and
  optional; Conflict re-evaluates on refresh (not sticky).
- Missing source/destination-parent conflicts cannot be Run Anyway; Run Anyway obeys the
  same online + Not-before gating and executes immediately.
- Cancel is limited to pending/conflict actions; running actions are not cancellable in
  v1.

## Left to the builder

- Exact backend session API shape and FTP libcurl wrapper for QUOTE/upload/download.
- Retry behavior for transient network errors (v1 records Failed; user can re-schedule).
- Progress cadence and row-detail layout polish.

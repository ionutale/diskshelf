# DiskShelf Scheduled File Actions Implementation Plan

**Status:** implemented (tickets `issues/01`–`issues/11`).

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let users queue Move/Delete actions while a Volume is offline, with optional Not-before time, online checks, explicit approval/conflict override, permanent-delete warnings, cross-Volume execution across all source kinds, and automatic post-action rescans.

**Architecture:** Add schema v2 `scheduled_actions` in `DiskShelfCore`, a `FileOperationBackend` abstraction (mounted filesystem + FTP/FTPS libcurl), an `ActionExecutor` for fingerprint verification and operations, and `VolumeAvailabilityChecker`; wire into `AppModel` and add Scheduled Actions UI + scheduling sheets in the SwiftUI app.

**Tech Stack:** Swift 6, SwiftUI, XCTest, SQLite, FileManager/POSIX, libcurl via C shim, NetFS SMB mounting, CryptoKit.

**Spec:** `docs/superpowers/specs/2026-12-27-scheduled-file-actions-design.md`

## Global Constraints

- No automatic execution: approval always required; Not-before only gates approval.
- All Delete actions are permanent; UI shows clear irreversible warnings.
- Cross-Volume moves: copy → verify (size + SHA-256) → delete source; cleanup temp destination on failure.
- Never overwrite: auto-rename destination (`name 2.ext`, …).
- Verify live metadata before running; Conflict blocks unless explicit Run Anyway (missing source/parent cannot override).
- Sequential execution in creation order for Approve All Ready.
- Rescan affected online Volumes after actions complete.
- Existing conventions: system SQLite/libcurl/NetFS, no third-party deps, macOS 14+, tests via `swift test`.

---

### Task 1: Schema v2, models, LibraryStore scheduled actions
**Files:** `Models.swift`, `Schema.swift`, `LibraryStore.swift`, tests in `ScheduledActionStoreTests.swift`
- Add `ScheduledActionKind`, `ScheduledActionStatus`, `ActionFingerprint`, `ScheduledAction`.
- Migration 1→2 creates `scheduled_actions` + indexes; new DBs reach user_version 2; preserve v1 data.
- LibraryStore: insert/list/get/update action; clear final history; cancel; reconcile running→failed on startup; pending action count for volume; cascade delete on volume deletion (migration FK).
- Tests: v1→v2 migration, insert/read roundtrip (all fields), ordering by created_at/id, history clear preserves pending/running, reconcile interrupted, volume cascade.

### Task 2: Validation, auto-rename, fingerprint verification
**Files:** `ScheduledActionRules.swift`
- `ScheduledActionRules.validateRelativePath`, `validateMove(source:dest:)`, endpoint containment check, `uniqueDestinationPath(for:existing:)`, `fingerprint(for:entry:)`.
- `FingerprintVerifier.verify(recorded:live:volumeKind:) -> VerificationResult` with identity/type/size/mtime tolerances (±2s local/SMB, ±60s FTP; ignore SMB/FTP fileID, ignore physical/dir aggregate size; symlink target compare) and conflict reasons.
- Tests for path rejection, nested endpoints, auto-rename cases (extension/hidden/folder), tolerance matches/mismatches, missing metadata.

### Task 3: Operation backends + cross-Volume transfer engine
**Files:** `FileOperationBackend.swift`, `MountedFileBackend.swift`, `TransferEngine.swift`
- Protocol: `metadata(at:)`, `children(at:)`, `rename(from:to:)`, `delete(at:)` (recursive), `createDirectory(at:)`, `createSymbolicLink(at:target:)`, `exportFile(at:toLocalURL:)`, `importFile(fromLocalURL:to:)`, `hashFile(at:)`, `close()`.
- `MountedFileBackend(rootURL:)` using FileManager/POSIX within root; hash Streaming SHA-256; recursive delete; symlink handling.
- Transfer engine: unique destination, copy files/folders/symlinks to temp path, verify SHA-256 + size, rename to final, then delete source; failure cleans temp and leaves source; symlink-to-FTP error.
- Tests with temp directories: same-volume move/delete, cross-volume copy/verify/delete, conflict cleanup, folder trees, auto-rename, symlink handling, path escapes rejected.

### Task 4: FTP/FTPS action backend + libcurl extensions
**Files:** `CCurl` wrappers, `FTPClient.swift`, `FTPActionBackend.swift`, `VolumeBackendFactory.swift`
- Extend libcurl C shim for quote commands (RNFR/RNTO, DELE, RMD, MKD) and streaming upload/download; test parser/helpers.
- `FTPActionBackend` implementing FileOperationBackend over FTPClient.
- `VolumeBackendFactory.makeBackend(for:volume,credentialStore,mounter)` handles local/removable directly, SMB via NetFS mount/unmount, FTP/FTPS directly.
- Tests for FTP metadata from listings, recursive delete command sequence via mock/injectable transport, path URL encoding; local/SMB factory paths (no real network).

### Task 5: Availability checker + action executor
**Files:** `VolumeAvailability.swift`, `ActionExecutor.swift`
- `VolumeAvailabilityChecker.check(volume:credentialStore,mounter:) async -> VolumeAvailability` (local/removable resolution, SMB no-UI probe mount, FTP root listing); concurrent checks in AppModel.
- `ActionExecutor.execute(actionID:approve:overrideConflict:now:store:credentialStore:mounter:backendFactory:) async throws -> ActionExecutionResult`:
  - load action; enforce Not-before/status; open backends; verify fingerprint (missing→blocking conflict; metadata mismatch→override or conflict); destination parent exists; same/cross volume; auto-rename; update temp path/status; cleanup; return affected volumes.
- `Approve All Ready` helper runs eligible pending/conflict? only pending eligible with online volumes+due; sequential creation order; continues on failure.
- Tests with fake backends + temp local volumes: not-before gating, conflict block/override, missing source blocked, execute updates statuses/result, cross-volume affected volumes, failure cleanup, sequential order.

### Task 6: AppModel integration + SwiftUI UI
**Files:** `AppModel.swift`, `ScheduledActionsView.swift`, scheduling sheets, context menus, sidebar
- AppModel: `scheduledActions`, `volumeAvailability`, `checkVolumes()`, schedule helpers, approve/cancel/runAnyway, load/refresh actions, startup reconcile cleanup, execute running background + progress/result, auto-enqueue rescan for affected online volumes, clear history.
- Sidebar Scheduled Actions row with pending+conflict badge; main pane switches to ScheduledActionsView.
- Schedule Move/Delete context menus + Inspector buttons; Move sheet (destination volume, folder picker from latest snapshot/editable path, filename, optional Not-before DatePicker); Delete sheet (permanent warning, optional Not-before); validation.
- Scheduled Actions view: status chips, Pending rows with Approve/Run Anyway/Cancel, running progress, History + Clear, approval confirmations.
- Build + runtime smoke with fixture (offline fixture move/delete scheduling, not-before, online check, approve, rescan snapshot, history). Clean test library.

### Task 7: Docs, CI, verification, push
- Update GLOSSARY/README/spec status; run full `swift test`, `./Scripts/package-app.sh`, smoke.
- Investigate/fix prior failed GitHub Actions run; commit and push to `ionutale/diskshelf`; watch CI green.

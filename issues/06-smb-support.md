# 06: SMB support for scheduled actions

**What to build:** Scheduled Move/Delete works for SMB Volumes as source and destination (same- and cross-Volume), using macOS NetFS mounting with Keychain credentials. Scheduled Actions checks SMB availability on open/Refresh without auth dialogs, and SMB fingerprint verification ignores synthetic file IDs while comparing type, size, modified time, and symlink data.

**Blocked by:** 05.

**Status:** done

- [x] Opening Scheduled Actions / Refresh checks SMB source availability using stored credentials without interactive auth prompts and reports Online/Offline reason.
- [x] SMB backend mounts for execution, performs same- and cross-Volume Move/Delete through mounted filesystem operations, and unmounts afterward.
- [x] SMB fingerprint verification follows the design matrix (type/size/mtime ±2s; no fileID; symlink target when recorded).
- [x] Cross-Volume moves between SMB and local/removable Volumes work with copy→verify→delete and cleanup.
- [x] Tests cover SMB backend/factory/availability logic with injected/fake mounters; failures roll back temp destination data.

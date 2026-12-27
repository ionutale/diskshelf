# 01: Local Delete scheduling inbox

**What to build:** A user can select a file, folder, or symlink in a local/removable Volume Snapshot and schedule its permanent deletion. The schedule is saved in the Library and appears in a new Scheduled Actions sidebar entry/view with its source Volume, path, creation time, permanent-delete badge, and Pending status. Pending schedules survive app relaunch and can be cancelled. No approval or filesystem execution happens yet.

**Blocked by:** None (can start immediately).

**Status:** done

- [x] Schedule Delete is available from browser context menu and Inspector for local/removable Volume entries, including entries from older Snapshots.
- [x] The scheduling sheet clearly states the delete is permanent (no Trash/undo).
- [x] Scheduled Actions appears in the sidebar with a pending count; selecting it shows pending actions in creation order with clear permission/status labels.
- [x] Pending actions persist in SQLite across relaunch; schema upgrades an existing v1 Library without losing data.
- [x] Pending actions can be cancelled and leave the Pending list.
- [x] Core tests cover migration, persistence roundtrip, ordering, cancel, and volume cascade.

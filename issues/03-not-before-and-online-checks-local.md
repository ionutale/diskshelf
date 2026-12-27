# 03: Optional Not-before time and online checks for local/removable Volumes

**What to build:** Users can set an optional Not-before date/time on Delete schedules. Scheduled Actions checks whether local/removable Volumes are online when the view opens and on Refresh, shows Online/Offline reasons, and only enables Approve when the action is due and its source is online. The executor enforces Not-before even if the UI is bypassed.

**Blocked by:** 02.

**Status:** ready-for-agent

- [ ] Delete scheduling sheet has an optional Not-before toggle with date/time picker.
- [ ] Pending rows show Not-before state; Approve stays disabled until the time passes.
- [ ] Opening Scheduled Actions and clicking Refresh checks local/removable availability and shows Online or Offline reason per Volume.
- [ ] Approve stays disabled while the source is offline; online checks do not block the main UI.
- [ ] Executor rejects early approval attempts and updates action state correctly.
- [ ] Tests cover Not-before gating, availability resolution for present/missing folders and removals, and Refresh state changes.

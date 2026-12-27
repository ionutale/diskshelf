# 09: Approve All Ready batch execution and Cancel hardening

**What to build:** Scheduled Actions has an Approve All Ready action that runs every eligible pending action sequentially in creation order. Each action is re-verified when its turn starts, failures/conflicts do not stop later actions, and overlapping actions run in creation order. Cancel is available only for pending/conflict actions; running actions cannot be cancelled.

**Blocked by:** 08.

**Status:** ready-for-agent

- [ ] Approve All Ready executes eligible pending actions one at a time in creation order and never approves non-eligible/offline/not-due/conflicted actions.
- [ ] Each action is re-verified immediately before running; failure of one action does not stop later approved actions.
- [ ] Overlapping actions follow creation order and later actions re-verify against the resulting live state.
- [ ] Cancel is shown/allowed only for pending/conflict rows; running actions show progress without a Cancel action.
- [ ] Tests cover batch ordering, eligibility, re-verification, continue-on-failure, overlaps, and cancel restrictions.

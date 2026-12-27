# 10: Crash recovery, temp cleanup, history clearing, and Volume delete safety

**What to build:** If DiskShelf quits or crashes while an action is running, the next launch marks it Failed with “Interrupted by app quit” and cleans any recorded temporary destination tree when its Volume is online (or retries later). History shows Completed/Failed/Cancelled actions and can be cleared without touching pending/running actions. Deleting a Volume warns about pending scheduled actions and is blocked while one of its actions is running.

**Blocked by:** 09.

**Status:** ready-for-agent

- [ ] On launch, interrupted `running` actions are reconciled to Failed with clear error and timestamp.
- [ ] Temporary destination paths recorded during cross-Volume moves are cleaned when the destination Volume is online; cleanup retries are retained if offline.
- [ ] Scheduled Actions history lists final actions and Clear History removes only completed/failed/cancelled rows.
- [ ] Deleting a Volume warns about pending/conflict actions (which cascade with the Volume) and refuses while a running action references it.
- [ ] Tests cover reconciliation, temp cleanup retry, history clearing, and Volume delete guard/warning data.

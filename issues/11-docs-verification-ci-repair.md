# 11: Docs, full verification, CI repair, and push

**What to build:** Scheduled File Actions is documented and fully verified: updated glossary, README, and design status; full local test suite and UI smoke (offline scheduling, Not-before, online check, approval, conflict override, cross-Volume Move, rescan, history); universal Release app/DMG package; existing GitHub Actions failure diagnosed and fixed; commits pushed to `ionutale/diskshelf` with CI green.

**Blocked by:** 01–10.

**Status:** ready-for-agent

- [ ] GLOSSARY/README/design status reflect the shipped feature accurately.
- [ ] Full `swift test` passes; UI smoke covers scheduling offline, Not-before, online checks, approve/Run Anyway, cross-Volume Move, rescan, history, and cleanup of temporary test data.
- [ ] `./Scripts/package-app.sh` produces a valid universal app/DMG and verifies signatures.
- [ ] The failed GitHub Actions run cause is identified and fixed; pushed commit has a green CI run.

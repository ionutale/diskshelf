# 05: Cross-Volume Move for local/removable Volumes

**What to build:** Move destinations may be another cataloged local/removable Volume. Execution copies the source to a temporary destination path, verifies size and SHA-256 for files plus folder tree completeness, renames into the auto-renamed final destination, and only then deletes the source. Failures clean up temporary destination data and leave the source untouched. Nested/overlapping Volumes are detected and rejected, both affected Volumes are rescanned.

**Blocked by:** 04.

**Status:** ready-for-agent

- [ ] Destination Volume picker allows choosing another local/removable Volume; both Volumes must be online to approve.
- [ ] Cross-Volume Move copies files, folders, and symlinks to a temporary destination name, verifies byte size + SHA-256 for files and tree completeness, then finalizes and deletes source.
- [ ] Copy/verification failure cleans partial destination data and leaves source intact.
- [ ] Destination auto-rename still avoids overwriting; resolved destination path is recorded.
- [ ] Moving into the same physical path or a destination physically inside the source tree (including nested cataloged Volumes) is rejected.
- [ ] Both affected Volumes are rescanned after success/partial failure.
- [ ] Tests cover success, failure cleanup, auto-rename, symlink handling, nested-volume rejection, and affected-volume reporting.

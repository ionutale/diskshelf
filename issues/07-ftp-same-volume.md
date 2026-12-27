# 07: FTP/FTPS same-Volume Move and Delete

**What to build:** FTP and FTPS Volumes support same-Volume Move and permanent Delete. libcurl gains quote/command support for `RNFR`/`RNTO`, `DELE`, `MKD`, and `RMD`; metadata comes from FTP listings; recursive folder delete removes children then directories. Scheduled Actions checks FTP/FTPS availability on open/Refresh, and FTP fingerprint verification uses type, size, mtime with ±60s tolerance when available, and symlink target when recorded, with no fileID check. Cross-Volume moves to/from FTP are not supported yet and show a clear validation/error message.

**Blocked by:** 04.

**Status:** ready-for-agent

- [ ] FTP/FTPS availability check opens a lightweight root listing with stored credentials and reports Online/Offline reason.
- [ ] Same-Volume Move uses `RNFR`/`RNTO`; Delete uses `DELE` and recursive `RMD`, including destination auto-rename.
- [ ] FTP fingerprint verification follows the design matrix (type/size; optional mtime ±60s; no fileID; symlink target when present).
- [ ] Cross-Volume Move involving FTP is clearly rejected until Ticket 08.
- [ ] Tests cover FTP backend metadata/operations and command construction with mocks/fake transport, path encoding, and failure states.

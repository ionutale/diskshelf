# 08: FTP/FTPS cross-Volume Move and all-backend combinations

**What to build:** Cross-Volume Move works with FTP/FTPS as source or destination and with local/removable/SMB/FTP/FTPS as the other side. Streaming libcurl download/upload and directory creation are used with temporary destination paths, copy verification (size + SHA-256), final rename/move, and source deletion only after verification. All Volume-kind source/destination combinations are now supported end to end.

**Blocked by:** 05, 07.

**Status:** ready-for-agent

- [ ] libcurl supports streaming download, streaming upload, directory creation, and remote rename/move with cancellation/error reporting.
- [ ] Cross-Volume moves FTP/FTPS ↔ local/removable/SMB/FTP/FTPS copy through verified temp destination paths and delete source only after success.
- [ ] Failure cleans temporary destination data and leaves source intact; resolved destination path is recorded.
- [ ] Symlinks to FTP destinations fail clearly when they cannot be reproduced.
- [ ] Tests cover all backend combinations with injectable/fake transfer transports, verification mismatch cleanup, and auto-rename.

# SwiftUI, system SQLite, system libraries, direct Developer ID distribution

DiskShelf targets macOS 14+ and is written in Swift 6, using SwiftUI for the
native three-pane interface and a thin Swift wrapper over the system
`libsqlite3`. Networking uses system libraries (`NetFS`/`mount_smbfs` for SMB,
system `libcurl` for FTP/FTPS). There are no third-party runtime packages.

The app is distributed outside the Mac App Store as a Hardened Runtime,
Developer ID signed/notarized DMG/ZIP; CI ad-hoc signs by default and uses
optional signing secrets for notarized releases. A single automatic Library
in Application Support keeps the UX ADC-like and avoids document-management
overhead. We rejected AppKit/Objective-C (slower modern UI development),
GRDB (adds a third-party dependency for basic SQLite access), and a sandboxed
App Store build (poor fit for arbitrary filesystem scans and SMB/FTP access).

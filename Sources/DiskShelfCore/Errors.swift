import Foundation

public enum DiskShelfError: Error, LocalizedError, Sendable, Equatable {
    case cancelled
    case notFound(String)
    case invalidInput(String)
    case unsupported(String)
    case keychain(String)
    case ftp(String)
    case ftpNotFound(String)
    case smb(String)
    case scan(String)
    case export(String)
    case fileOperation(String)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "Cancelled"
        case .notFound(let detail): return "Not found: \(detail)"
        case .invalidInput(let detail): return "Invalid input: \(detail)"
        case .unsupported(let detail): return "Unsupported: \(detail)"
        case .keychain(let detail): return "Keychain error: \(detail)"
        case .ftp(let detail): return "FTP error: \(detail)"
        case .ftpNotFound(let detail): return "FTP not found: \(detail)"
        case .smb(let detail): return "SMB error: \(detail)"
        case .scan(let detail): return "Scan error: \(detail)"
        case .export(let detail): return "Export error: \(detail)"
        case .fileOperation(let detail): return detail
        case .unavailable(let detail): return detail
        }
    }
}

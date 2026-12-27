import Foundation

public enum FTPCommandBuilder {
    public static func validateNoControlCharacters(_ path: String) throws {
        for scalar in path.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            throw DiskShelfError.ftp("Invalid FTP path: control characters are not allowed")
        }
    }

    public static func absolutePath(configuration: FTPConfiguration, relativePath: String) throws -> String {
        try absolutePath(rootPath: configuration.rootPath, relativePath: relativePath)
    }

    public static func absolutePath(rootPath: String, relativePath: String) throws -> String {
        let normalizedRelative = try ScheduledActionRules.validateRelativePath(relativePath)
        try validateNoControlCharacters(normalizedRelative)
        let root = VolumeIdentity.normalizeFTPPath(rootPath)
        let combined: String
        if root == "/" {
            combined = "/" + normalizedRelative
        } else {
            combined = root + "/" + normalizedRelative
        }
        try validateCommandPath(combined)
        return combined
    }

    public static func validateCommandPath(_ path: String) throws {
        guard path.hasPrefix("/") else {
            throw DiskShelfError.ftp("Invalid FTP path: must be absolute")
        }
        try validateNoControlCharacters(path)
    }

    public static func renameCommands(from: String, to: String) throws -> [String] {
        try validateCommandPath(from)
        try validateCommandPath(to)
        return ["RNFR \(from)", "RNTO \(to)"]
    }

    public static func deleteCommand(path: String) throws -> String {
        try validateCommandPath(path)
        return "DELE \(path)"
    }

    public static func removeDirectoryCommand(path: String) throws -> String {
        try validateCommandPath(path)
        return "RMD \(path)"
    }

    public static func makeDirectoryCommand(path: String) throws -> String {
        try validateCommandPath(path)
        return "MKD \(path)"
    }
}

public protocol FTPActionTransport: Sendable {
    func list(relativePath: String) throws -> [FTPListEntry]
    func rename(from: String, to: String) throws
    func deleteFile(relativePath: String) throws
    func removeDirectory(relativePath: String) throws
    func createDirectory(relativePath: String) throws
    func download(relativePath: String, to localURL: URL) throws
    func upload(from localURL: URL, to relativePath: String) throws
    func sha256(relativePath: String) throws -> String
}

extension FTPClient: FTPActionTransport {
    public func rename(from: String, to: String) throws {
        let fromPath = try FTPCommandBuilder.absolutePath(configuration: configuration, relativePath: from)
        let toPath = try FTPCommandBuilder.absolutePath(configuration: configuration, relativePath: to)
        let commands = try FTPCommandBuilder.renameCommands(from: fromPath, to: toPath)
        try performQuote(commands: commands)
    }

    public func deleteFile(relativePath: String) throws {
        let path = try FTPCommandBuilder.absolutePath(configuration: configuration, relativePath: relativePath)
        try performQuote(commands: [try FTPCommandBuilder.deleteCommand(path: path)])
    }

    public func removeDirectory(relativePath: String) throws {
        let path = try FTPCommandBuilder.absolutePath(configuration: configuration, relativePath: relativePath)
        try performQuote(commands: [try FTPCommandBuilder.removeDirectoryCommand(path: path)])
    }

    public func createDirectory(relativePath: String) throws {
        let path = try FTPCommandBuilder.absolutePath(configuration: configuration, relativePath: relativePath)
        try performQuote(commands: [try FTPCommandBuilder.makeDirectoryCommand(path: path)])
    }

    public func sha256(relativePath: String) throws -> String {
        guard let hash = try hashFile(relativePath: relativePath) else {
            throw DiskShelfError.ftp("Unable to hash /\(relativePath)")
        }
        return hash
    }
}

public final class FTPFileBackend: FileOperationBackend, @unchecked Sendable {
    public let configuration: FTPConfiguration
    private let transport: any FTPActionTransport

    public init(configuration: FTPConfiguration, transport: any FTPActionTransport) {
        self.configuration = configuration
        self.transport = transport
    }

    public convenience init(configuration: FTPConfiguration) {
        self.init(configuration: configuration, transport: FTPClient(configuration: configuration))
    }

    public func close() {}

    private func validatedPath(_ relativePath: String, allowRoot: Bool = false) throws -> String {
        let normalized = try ScheduledActionRules.validateRelativePath(relativePath, allowRoot: allowRoot)
        if !normalized.isEmpty {
            try FTPCommandBuilder.validateNoControlCharacters(normalized)
        }
        return normalized
    }

    private func listEntries(at relativePath: String) throws -> [FTPListEntry] {
        let normalized = try validatedPath(relativePath, allowRoot: true)
        let entries = try transport.list(relativePath: normalized)
        for entry in entries {
            guard FTPListingParser.isValidEntryName(entry.name) else {
                throw DiskShelfError.ftp("Invalid remote entry name in /\(normalized): \(entry.name)")
            }
        }
        return entries.filter { $0.name != "." && $0.name != ".." }
    }

    private static func metadata(from entry: FTPListEntry) -> BackendMetadata {
        let isFolder = entry.entryType == .folder
        return BackendMetadata(
            entryType: entry.entryType,
            logicalSize: isFolder ? 0 : entry.size,
            physicalSize: isFolder ? 0 : entry.size,
            modifiedAt: entry.modifiedAt,
            fileID: nil,
            symlinkTarget: entry.symlinkTarget,
            name: entry.name
        )
    }

    public func metadata(at relativePath: String) throws -> BackendMetadata? {
        let normalized = try validatedPath(relativePath, allowRoot: true)
        if normalized.isEmpty {
            return BackendMetadata(
                entryType: .folder,
                logicalSize: 0,
                physicalSize: 0,
                modifiedAt: nil,
                fileID: nil,
                symlinkTarget: nil,
                name: "/"
            )
        }
        let parent = ScheduledActionRules.parentFolder(of: normalized)
        let name = normalized.split(separator: "/").last.map(String.init) ?? normalized
        let entries: [FTPListEntry]
        do {
            entries = try listEntries(at: parent)
        } catch let error as DiskShelfError {
            if case .ftpNotFound = error { return nil }
            throw error
        }
        let entry = entries.first(where: { $0.name == name })
            ?? entries.first(where: { FTPListingParser.namesCollide($0.name, name) })
        guard let entry else {
            return nil
        }
        return Self.metadata(from: entry)
    }

    public func children(at relativePath: String) throws -> [String] {
        try listEntries(at: relativePath)
            .map(\.name)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func rename(from: String, to: String) throws {
        let fromPath = try validatedPath(from)
        let toPath = try validatedPath(to)
        try transport.rename(from: fromPath, to: toPath)
    }

    public func delete(at relativePath: String) throws {
        let normalized = try validatedPath(relativePath)
        guard let live = try metadata(at: normalized) else {
            throw DiskShelfError.ftp("Remote item not found: /\(normalized)")
        }
        try deleteItem(normalized, metadata: live)
    }

    private func deleteItem(_ relativePath: String, metadata: BackendMetadata) throws {
        switch metadata.entryType {
        case .folder:
            let entries = try listEntries(at: relativePath)
            for entry in entries {
                let childPath = try validatedPath(relativePath + "/" + entry.name)
                try deleteItem(childPath, metadata: Self.metadata(from: entry))
            }
            try transport.removeDirectory(relativePath: relativePath)
        case .file, .symlink:
            try transport.deleteFile(relativePath: relativePath)
        }
    }

    public func createDirectory(at relativePath: String) throws {
        let normalized = try validatedPath(relativePath)
        try transport.createDirectory(relativePath: normalized)
    }

    public func createSymbolicLink(at relativePath: String, target: String) throws {
        throw DiskShelfError.unsupported("FTP cannot create symbolic links.")
    }

    public func exportFile(at relativePath: String, to localURL: URL) throws {
        let normalized = try validatedPath(relativePath)
        try transport.download(relativePath: normalized, to: localURL)
    }

    public func importFile(from localURL: URL, to relativePath: String) throws {
        let normalized = try validatedPath(relativePath)
        if try metadata(at: normalized) != nil {
            throw DiskShelfError.ftp("Destination already exists: /\(normalized)")
        }
        try transport.upload(from: localURL, to: normalized)
    }

    public func hashFile(at relativePath: String) throws -> String {
        let normalized = try validatedPath(relativePath)
        return try transport.sha256(relativePath: normalized)
    }
}

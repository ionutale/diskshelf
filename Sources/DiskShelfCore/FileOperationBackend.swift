import Foundation

public struct BackendMetadata: Sendable, Hashable {
    public var entryType: EntryType
    public var logicalSize: Int64
    public var physicalSize: Int64
    public var modifiedAt: Date?
    public var fileID: UInt64?
    public var symlinkTarget: String?
    public var name: String

    public init(
        entryType: EntryType,
        logicalSize: Int64,
        physicalSize: Int64 = 0,
        modifiedAt: Date? = nil,
        fileID: UInt64? = nil,
        symlinkTarget: String? = nil,
        name: String = ""
    ) {
        self.entryType = entryType
        self.logicalSize = logicalSize
        self.physicalSize = physicalSize
        self.modifiedAt = modifiedAt
        self.fileID = fileID
        self.symlinkTarget = symlinkTarget
        self.name = name
    }
}

public protocol FileOperationBackend: AnyObject, Sendable {
    func metadata(at relativePath: String) throws -> BackendMetadata?
    func children(at relativePath: String) throws -> [String]
    func rename(from: String, to: String) throws
    func delete(at relativePath: String) throws
    func createDirectory(at relativePath: String) throws
    func createSymbolicLink(at relativePath: String, target: String) throws
    func exportFile(at relativePath: String, to localURL: URL) throws
    func importFile(from localURL: URL, to relativePath: String) throws
    func hashFile(at relativePath: String) throws -> String
    func close()
}

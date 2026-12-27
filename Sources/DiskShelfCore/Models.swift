import Foundation

public enum VolumeKind: String, Codable, Sendable, CaseIterable {
    case folder
    case removable
    case smb
    case ftp
    case ftps

    public var displayName: String {
        switch self {
        case .folder: return "Folder"
        case .removable: return "Removable Disk"
        case .smb: return "SMB Share"
        case .ftp: return "FTP Server"
        case .ftps: return "FTPS Server"
        }
    }
}

public struct Volume: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var uuid: String
    public var kind: VolumeKind
    public var name: String
    public var identityKey: String
    public var endpoint: String
    public var username: String?
    public var filesystem: String?
    public var capacityBytes: Int64?
    public var createdAt: Date
    public var updatedAt: Date
    public var lastScannedAt: Date?
    public var exclusions: [String]

    public init(
        id: Int64 = 0,
        uuid: String = UUID().uuidString.lowercased(),
        kind: VolumeKind,
        name: String,
        identityKey: String,
        endpoint: String,
        username: String? = nil,
        filesystem: String? = nil,
        capacityBytes: Int64? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastScannedAt: Date? = nil,
        exclusions: [String] = []
    ) {
        self.id = id
        self.uuid = uuid
        self.kind = kind
        self.name = name
        self.identityKey = identityKey
        self.endpoint = endpoint
        self.username = username
        self.filesystem = filesystem
        self.capacityBytes = capacityBytes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastScannedAt = lastScannedAt
        self.exclusions = exclusions
    }
}

public struct Snapshot: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var volumeID: Int64
    public var scannedAt: Date
    public var status: String
    public var entryCount: Int
    public var fileCount: Int
    public var folderCount: Int
    public var totalLogicalBytes: Int64
    public var totalPhysicalBytes: Int64
    public var errorCount: Int
    public var durationSeconds: Double
    public var volumeLabel: String?
    public var filesystem: String?
    public var capacityBytes: Int64?
    public var freeBytes: Int64?

    public init(
        id: Int64 = 0,
        volumeID: Int64,
        scannedAt: Date = Date(),
        status: String = "complete",
        entryCount: Int = 0,
        fileCount: Int = 0,
        folderCount: Int = 0,
        totalLogicalBytes: Int64 = 0,
        totalPhysicalBytes: Int64 = 0,
        errorCount: Int = 0,
        durationSeconds: Double = 0,
        volumeLabel: String? = nil,
        filesystem: String? = nil,
        capacityBytes: Int64? = nil,
        freeBytes: Int64? = nil
    ) {
        self.id = id
        self.volumeID = volumeID
        self.scannedAt = scannedAt
        self.status = status
        self.entryCount = entryCount
        self.fileCount = fileCount
        self.folderCount = folderCount
        self.totalLogicalBytes = totalLogicalBytes
        self.totalPhysicalBytes = totalPhysicalBytes
        self.errorCount = errorCount
        self.durationSeconds = durationSeconds
        self.volumeLabel = volumeLabel
        self.filesystem = filesystem
        self.capacityBytes = capacityBytes
        self.freeBytes = freeBytes
    }
}

public enum EntryType: String, Codable, Sendable, CaseIterable {
    case file
    case folder
    case symlink

    public var displayName: String {
        switch self {
        case .file: return "File"
        case .folder: return "Folder"
        case .symlink: return "Symlink"
        }
    }
}

public struct EntryFlags: OptionSet, Sendable, Hashable {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }

    public static let hidden = EntryFlags(rawValue: 1 << 0)
    public static let package = EntryFlags(rawValue: 1 << 1)
    public static let symlink = EntryFlags(rawValue: 1 << 2)
    public static let alias = EntryFlags(rawValue: 1 << 3)
    public static let hardlinkDuplicate = EntryFlags(rawValue: 1 << 4)
}

public struct Entry: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var snapshotID: Int64
    public var relativePath: String
    public var parentPath: String?
    public var name: String
    public var depth: Int
    public var entryType: EntryType
    public var fileExtension: String?
    public var kind: String
    public var uti: String?
    public var mimeType: String?
    public var logicalSize: Int64
    public var physicalSize: Int64
    public var createdAt: Date?
    public var modifiedAt: Date?
    public var accessedAt: Date?
    public var deletedAt: Date?
    public var permissions: Int?
    public var uid: Int?
    public var gid: Int?
    public var owner: String?
    public var groupName: String?
    public var flags: EntryFlags
    public var symlinkTarget: String?
    public var fileID: UInt64?
    public var isTombstone: Bool

    public init(
        id: Int64 = 0,
        snapshotID: Int64 = 0,
        relativePath: String,
        parentPath: String?,
        name: String,
        depth: Int,
        entryType: EntryType,
        fileExtension: String? = nil,
        kind: String,
        uti: String? = nil,
        mimeType: String? = nil,
        logicalSize: Int64 = 0,
        physicalSize: Int64 = 0,
        createdAt: Date? = nil,
        modifiedAt: Date? = nil,
        accessedAt: Date? = nil,
        deletedAt: Date? = nil,
        permissions: Int? = nil,
        uid: Int? = nil,
        gid: Int? = nil,
        owner: String? = nil,
        groupName: String? = nil,
        flags: EntryFlags = [],
        symlinkTarget: String? = nil,
        fileID: UInt64? = nil,
        isTombstone: Bool = false
    ) {
        self.id = id
        self.snapshotID = snapshotID
        self.relativePath = relativePath
        self.parentPath = parentPath
        self.name = name
        self.depth = depth
        self.entryType = entryType
        self.fileExtension = fileExtension
        self.kind = kind
        self.uti = uti
        self.mimeType = mimeType
        self.logicalSize = logicalSize
        self.physicalSize = physicalSize
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.accessedAt = accessedAt
        self.deletedAt = deletedAt
        self.permissions = permissions
        self.uid = uid
        self.gid = gid
        self.owner = owner
        self.groupName = groupName
        self.flags = flags
        self.symlinkTarget = symlinkTarget
        self.fileID = fileID
        self.isTombstone = isTombstone
    }

    public var isDirectory: Bool { entryType == .folder }
    public var isPackage: Bool { flags.contains(.package) }
    public var isHidden: Bool { flags.contains(.hidden) }
    public var isSymlink: Bool { entryType == .symlink }
}

public struct Tag: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var volumeID: Int64
    public var relativePath: String
    public var name: String
    public var color: String?
    public var createdAt: Date

    public init(id: Int64 = 0, volumeID: Int64, relativePath: String, name: String, color: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.volumeID = volumeID
        self.relativePath = relativePath
        self.name = name
        self.color = color
        self.createdAt = createdAt
    }
}

public struct Note: Hashable, Sendable {
    public var volumeID: Int64
    public var relativePath: String
    public var body: String
    public var updatedAt: Date

    public init(volumeID: Int64, relativePath: String, body: String, updatedAt: Date = Date()) {
        self.volumeID = volumeID
        self.relativePath = relativePath
        self.body = body
        self.updatedAt = updatedAt
    }
}

public struct ScanError: Hashable, Sendable {
    public var relativePath: String
    public var message: String

    public init(relativePath: String, message: String) {
        self.relativePath = relativePath
        self.message = message
    }
}

public struct ScanProgress: Sendable, Hashable {
    public var phase: String
    public var currentPath: String
    public var filesScanned: Int
    public var foldersScanned: Int
    public var bytesScanned: Int64
    public var errors: Int
    public var elapsed: TimeInterval

    public init(phase: String, currentPath: String, filesScanned: Int, foldersScanned: Int, bytesScanned: Int64, errors: Int, elapsed: TimeInterval) {
        self.phase = phase
        self.currentPath = currentPath
        self.filesScanned = filesScanned
        self.foldersScanned = foldersScanned
        self.bytesScanned = bytesScanned
        self.errors = errors
        self.elapsed = elapsed
    }
}

public struct ScannedVolumeMetadata: Sendable, Hashable {
    public var label: String?
    public var filesystem: String?
    public var capacityBytes: Int64?
    public var freeBytes: Int64?

    public init(label: String? = nil, filesystem: String? = nil, capacityBytes: Int64? = nil, freeBytes: Int64? = nil) {
        self.label = label
        self.filesystem = filesystem
        self.capacityBytes = capacityBytes
        self.freeBytes = freeBytes
    }
}

public struct ScanResult: Sendable {
    public var entries: [Entry]
    public var errors: [ScanError]
    public var metadata: ScannedVolumeMetadata
    public var elapsed: TimeInterval

    public init(entries: [Entry], errors: [ScanError], metadata: ScannedVolumeMetadata, elapsed: TimeInterval) {
        self.entries = entries
        self.errors = errors
        self.metadata = metadata
        self.elapsed = elapsed
    }
}

public enum SearchScope: Sendable, Hashable {
    case snapshot(Int64)
    case latestPerVolume
    case allSnapshots
}

public struct SearchFilter: Sendable {
    public var scope: SearchScope
    public var volumeID: Int64?
    public var includeTombstones: Bool
    public var extensions: Set<String>?
    public var kinds: Set<String>?
    public var minLogicalSize: Int64?
    public var maxLogicalSize: Int64?
    public var modifiedAfter: Date?
    public var modifiedBefore: Date?
    public var limit: Int?
    public var offset: Int

    public init(
        scope: SearchScope = .allSnapshots,
        volumeID: Int64? = nil,
        includeTombstones: Bool = false,
        extensions: Set<String>? = nil,
        kinds: Set<String>? = nil,
        minLogicalSize: Int64? = nil,
        maxLogicalSize: Int64? = nil,
        modifiedAfter: Date? = nil,
        modifiedBefore: Date? = nil,
        limit: Int? = 500,
        offset: Int = 0
    ) {
        self.scope = scope
        self.volumeID = volumeID
        self.includeTombstones = includeTombstones
        self.extensions = extensions
        self.kinds = kinds
        self.minLogicalSize = minLogicalSize
        self.maxLogicalSize = maxLogicalSize
        self.modifiedAfter = modifiedAfter
        self.modifiedBefore = modifiedBefore
        self.limit = limit
        self.offset = offset
    }
}

public struct SearchHit: Identifiable, Hashable, Sendable {
    public var id: Int64 { entry.id }
    public var entry: Entry
    public var volumeID: Int64
    public var volumeName: String
    public var snapshotID: Int64
    public var snapshotScannedAt: Date
    public var tags: [Tag]
    public var note: String?

    public init(entry: Entry, volumeID: Int64, volumeName: String, snapshotID: Int64, snapshotScannedAt: Date, tags: [Tag], note: String?) {
        self.entry = entry
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.snapshotID = snapshotID
        self.snapshotScannedAt = snapshotScannedAt
        self.tags = tags
        self.note = note
    }
}

public enum DiffKind: String, Codable, Sendable, CaseIterable {
    case added
    case removed
    case changed
    case moved
}

public struct DiffEntry: Identifiable, Hashable, Sendable {
    public var id: String
    public var kind: DiffKind
    public var oldEntry: Entry?
    public var newEntry: Entry?
    public var reasons: [String]

    public init(id: String, kind: DiffKind, oldEntry: Entry?, newEntry: Entry?, reasons: [String] = []) {
        self.id = id
        self.kind = kind
        self.oldEntry = oldEntry
        self.newEntry = newEntry
        self.reasons = reasons
    }

    public var displayPath: String {
        newEntry?.relativePath ?? oldEntry?.relativePath ?? ""
    }
}

public struct SnapshotDiff: Sendable {
    public var baseSnapshotID: Int64
    public var candidateSnapshotID: Int64
    public var entries: [DiffEntry]

    public init(baseSnapshotID: Int64, candidateSnapshotID: Int64, entries: [DiffEntry]) {
        self.baseSnapshotID = baseSnapshotID
        self.candidateSnapshotID = candidateSnapshotID
        self.entries = entries
    }

    public func count(_ kind: DiffKind) -> Int {
        entries.lazy.filter { $0.kind == kind }.count
    }
}

public struct DuplicateGroup: Identifiable, Hashable, Sendable {
    public var id: String
    public var logicalSize: Int64
    public var digest: String
    public var entries: [Entry]

    public init(id: String, logicalSize: Int64, digest: String, entries: [Entry]) {
        self.id = id
        self.logicalSize = logicalSize
        self.digest = digest
        self.entries = entries
    }

    public var reclaimableBytes: Int64 {
        guard entries.count > 1 else { return 0 }
        return logicalSize * Int64(entries.count - 1)
    }
}

public struct DuplicateReport: Sendable {
    public var scopeSnapshotIDs: [Int64]
    public var groups: [DuplicateGroup]
    public var filesConsidered: Int
    public var candidateFiles: Int
    public var hashedFiles: Int

    public init(scopeSnapshotIDs: [Int64], groups: [DuplicateGroup], filesConsidered: Int, candidateFiles: Int, hashedFiles: Int) {
        self.scopeSnapshotIDs = scopeSnapshotIDs
        self.groups = groups
        self.filesConsidered = filesConsidered
        self.candidateFiles = candidateFiles
        self.hashedFiles = hashedFiles
    }

    public var totalGroups: Int { groups.count }
    public var totalReclaimableBytes: Int64 { groups.reduce(0) { $0 + $1.reclaimableBytes } }
}

public struct HashRecord: Hashable, Sendable {
    public var entryID: Int64
    public var algorithm: String
    public var digest: String
    public var computedAt: Date
}

public struct EntryAnnotation: Sendable, Hashable {
    public var tags: [Tag]
    public var note: String?

    public init(tags: [Tag] = [], note: String? = nil) {
        self.tags = tags
        self.note = note
    }
}

public struct EntryLocation: Sendable, Hashable {
    public var entry: Entry
    public var volume: Volume

    public init(entry: Entry, volume: Volume) {
        self.entry = entry
        self.volume = volume
    }
}

public enum EntrySortKey: String, Sendable, CaseIterable {
    case name
    case kind
    case logicalSize
    case physicalSize
    case modifiedAt
    case createdAt
}


public enum ScheduledActionKind: String, Codable, Sendable, CaseIterable {
    case move
    case delete
}

public enum ScheduledActionStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case conflict
    case running
    case completed
    case failed
    case cancelled

    public var isFinal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        case .pending, .conflict, .running: return false
        }
    }
}

public struct ActionFingerprint: Hashable, Sendable {
    public var entryType: EntryType
    public var logicalSize: Int64
    public var physicalSize: Int64
    public var modifiedAt: Date?
    public var fileID: UInt64?
    public var symlinkTarget: String?
    public var name: String

    public init(entry: Entry) {
        self.entryType = entry.entryType
        self.logicalSize = entry.logicalSize
        self.physicalSize = entry.physicalSize
        self.modifiedAt = entry.modifiedAt
        self.fileID = entry.fileID
        self.symlinkTarget = entry.symlinkTarget
        self.name = entry.name
    }

    public init(metadata: BackendMetadata) {
        self.entryType = metadata.entryType
        self.logicalSize = metadata.logicalSize
        self.physicalSize = metadata.physicalSize
        self.modifiedAt = metadata.modifiedAt
        self.fileID = metadata.fileID
        self.symlinkTarget = metadata.symlinkTarget
        self.name = metadata.name
    }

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

public struct ScheduledAction: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var kind: ScheduledActionKind
    public var sourceVolumeID: Int64
    public var sourceRelativePath: String
    public var destinationVolumeID: Int64?
    public var destinationRelativePath: String?
    public var sourceSnapshotID: Int64?
    public var sourceSnapshotScannedAt: Date?
    public var fingerprint: ActionFingerprint
    public var createdAt: Date
    public var notBefore: Date?
    public var status: ScheduledActionStatus
    public var approvedAt: Date?
    public var startedAt: Date?
    public var completedAt: Date?
    public var resolvedDestinationPath: String?
    public var workingTempPath: String?
    public var errorMessage: String?
    public var resultMessage: String?
    public var didOverrideConflict: Bool

    public init(
        id: Int64 = 0,
        kind: ScheduledActionKind,
        sourceVolumeID: Int64,
        sourceRelativePath: String,
        destinationVolumeID: Int64? = nil,
        destinationRelativePath: String? = nil,
        sourceSnapshotID: Int64? = nil,
        sourceSnapshotScannedAt: Date? = nil,
        fingerprint: ActionFingerprint,
        createdAt: Date = Date(),
        notBefore: Date? = nil,
        status: ScheduledActionStatus = .pending,
        approvedAt: Date? = nil,
        startedAt: Date? = nil,
        completedAt: Date? = nil,
        resolvedDestinationPath: String? = nil,
        workingTempPath: String? = nil,
        errorMessage: String? = nil,
        resultMessage: String? = nil,
        didOverrideConflict: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.sourceVolumeID = sourceVolumeID
        self.sourceRelativePath = sourceRelativePath
        self.destinationVolumeID = destinationVolumeID
        self.destinationRelativePath = destinationRelativePath
        self.sourceSnapshotID = sourceSnapshotID
        self.sourceSnapshotScannedAt = sourceSnapshotScannedAt
        self.fingerprint = fingerprint
        self.createdAt = createdAt
        self.notBefore = notBefore
        self.status = status
        self.approvedAt = approvedAt
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.resolvedDestinationPath = resolvedDestinationPath
        self.workingTempPath = workingTempPath
        self.errorMessage = errorMessage
        self.resultMessage = resultMessage
        self.didOverrideConflict = didOverrideConflict
    }

    public var isFinal: Bool { status.isFinal }

    public var isCrossVolumeMove: Bool {
        kind == .move && destinationVolumeID != nil && destinationVolumeID != sourceVolumeID
    }
}


public struct VolumeDeletionImpact: Equatable, Sendable {
    public var pendingCount: Int
    public var conflictCount: Int
    public var runningCount: Int
    public var finalCount: Int
    public var cleanupPendingCount: Int

    public init(pendingCount: Int = 0, conflictCount: Int = 0, runningCount: Int = 0, finalCount: Int = 0, cleanupPendingCount: Int = 0) {
        self.pendingCount = pendingCount
        self.conflictCount = conflictCount
        self.runningCount = runningCount
        self.finalCount = finalCount
        self.cleanupPendingCount = cleanupPendingCount
    }

    public init(actions: [ScheduledAction]) {
        var pending = 0
        var conflict = 0
        var running = 0
        var final = 0
        var cleanupPending = 0
        for action in actions {
            switch action.status {
            case .pending: pending += 1
            case .conflict: conflict += 1
            case .running: running += 1
            case .completed, .failed, .cancelled:
                final += 1
                if action.status == .failed, let temp = action.workingTempPath, !temp.isEmpty {
                    cleanupPending += 1
                }
            }
        }
        self.init(
            pendingCount: pending,
            conflictCount: conflict,
            runningCount: running,
            finalCount: final,
            cleanupPendingCount: cleanupPending
        )
    }

    public var cascadeCount: Int { pendingCount + conflictCount }
    public var totalCount: Int { pendingCount + conflictCount + runningCount + finalCount }
    public var canDelete: Bool { runningCount == 0 && cleanupPendingCount == 0 }
}

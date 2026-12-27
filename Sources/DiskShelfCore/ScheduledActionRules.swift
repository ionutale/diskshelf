import Foundation

public struct ActionVerificationResult: Equatable, Sendable {
    public var isMatch: Bool
    public var isMissing: Bool
    public var reasons: [String]

    public init(isMatch: Bool, isMissing: Bool, reasons: [String]) {
        self.isMatch = isMatch
        self.isMissing = isMissing
        self.reasons = reasons
    }
}

public enum ScheduledActionRules {
    public static let missingSourceMessage = "Source no longer exists."
    public static let interruptedMessage = "Interrupted by app quit"

    public static func missingDestinationParentMessage(folder: String) -> String {
        "Destination folder no longer exists: /\(folder)"
    }

    public static func validateRelativePath(_ path: String, allowRoot: Bool = false) throws -> String {
        if path.isEmpty {
            if allowRoot { return "" }
            throw DiskShelfError.invalidInput("Path cannot be empty")
        }
        guard !path.hasPrefix("/") && !path.hasPrefix("~") else {
            throw DiskShelfError.invalidInput("Path must be relative: \(path)")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                throw DiskShelfError.invalidInput("Path contains an invalid component: \(path)")
            }
        }
        return path
    }

    public static func validateMove(sourceRelativePath: String, destinationRelativePath: String) throws -> String {
        let source = try validateRelativePath(sourceRelativePath)
        let destination = try validateRelativePath(destinationRelativePath)
        if source == destination {
            throw DiskShelfError.invalidInput("Source and destination are the same path.")
        }
        if destination.hasPrefix(source + "/") {
            throw DiskShelfError.invalidInput("Destination cannot be inside the source folder.")
        }
        return destination
    }

    public static func destinationPath(folder: String, filename: String) throws -> String {
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFolder: String
        if trimmedFolder.isEmpty || trimmedFolder == "/" {
            normalizedFolder = ""
        } else {
            guard !trimmedFolder.hasPrefix("/") else {
                throw DiskShelfError.invalidInput("Destination folder must be a relative path (leave empty for root).")
            }
            normalizedFolder = try validateRelativePath(trimmedFolder)
        }
        guard !filename.isEmpty else {
            throw DiskShelfError.invalidInput("Destination filename cannot be empty.")
        }
        guard !filename.contains("/") else {
            throw DiskShelfError.invalidInput("Destination filename cannot contain '/'.")
        }
        guard filename != "." && filename != ".." else {
            throw DiskShelfError.invalidInput("Destination filename is invalid.")
        }
        let combined = normalizedFolder.isEmpty ? filename : normalizedFolder + "/" + filename
        return try validateRelativePath(combined)
    }

    public static func parentFolder(of relativePath: String) -> String {
        guard let slash = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<slash])
    }

    /// Returns desiredPath if free; otherwise inserts " 2", " 3", … before the final extension.
    /// Never overwrites: the caller's exists closure must check live existence.
    public static func uniqueDestinationPath(for desiredPath: String, exists: (String) throws -> Bool) rethrows -> String {
        if try !exists(desiredPath) { return desiredPath }
        let directory: String
        let fileName: String
        if let slash = desiredPath.lastIndex(of: "/") {
            directory = String(desiredPath[..<slash])
            fileName = String(desiredPath[desiredPath.index(after: slash)...])
        } else {
            directory = ""
            fileName = desiredPath
        }
        let base: String
        let ext: String
        if let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex {
            base = String(fileName[..<dot])
            ext = String(fileName[dot...])
        } else {
            base = fileName
            ext = ""
        }
        var number = 2
        while true {
            let candidateName = "\(base) \(number)\(ext)"
            let candidate = directory.isEmpty ? candidateName : directory + "/" + candidateName
            if try !exists(candidate) { return candidate }
            number += 1
        }
    }

    /// Scheduling-time containment check for cross-Volume moves using normalized endpoints.
    public static func validateCrossVolumeMoveEndpoints(
        sourceEndpoint: String,
        sourceRelativePath: String,
        destinationEndpoint: String,
        destinationRelativePath: String
    ) throws {
        let sourceFull = URL(fileURLWithPath: sourceEndpoint)
            .appendingPathComponent(sourceRelativePath)
            .standardizedFileURL.path
        let destinationFull = URL(fileURLWithPath: destinationEndpoint)
            .appendingPathComponent(destinationRelativePath)
            .standardizedFileURL.path
        if endpointPathIsInside(destinationFull, of: sourceFull) {
            throw DiskShelfError.invalidInput("Destination overlaps the source tree.")
        }
    }

    /// Scheduling/execution-time containment check for cross-Volume moves between FTP/FTPS Volumes
    /// pointing at overlapping remote roots on the same server endpoint.
    public static func validateFTPVolumeOverlap(
        sourceEndpoint: String,
        sourceRelativePath: String,
        destinationEndpoint: String,
        destinationRelativePath: String
    ) throws {
        guard let source = URLComponents(string: sourceEndpoint),
              let destination = URLComponents(string: destinationEndpoint),
              let sourceScheme = source.scheme?.lowercased(),
              let destinationScheme = destination.scheme?.lowercased(),
              (sourceScheme == "ftp" || sourceScheme == "ftps"),
              (destinationScheme == "ftp" || destinationScheme == "ftps"),
              let sourceHost = source.host?.lowercased(),
              let destinationHost = destination.host?.lowercased(),
              !sourceHost.isEmpty,
              sourceHost == destinationHost,
              (source.port ?? 21) == (destination.port ?? 21) else {
            return
        }
        let sourceRoot = source.path.isEmpty ? "/" : source.path
        let destinationRoot = destination.path.isEmpty ? "/" : destination.path
        let sourcePath = try FTPCommandBuilder.absolutePath(rootPath: sourceRoot, relativePath: sourceRelativePath)
        let destinationPath = try FTPCommandBuilder.absolutePath(rootPath: destinationRoot, relativePath: destinationRelativePath)
        if endpointPathIsInside(destinationPath, of: sourcePath) {
            throw DiskShelfError.invalidInput("Destination overlaps the source tree.")
        }
    }

    public static func endpointPathIsInside(_ child: String, of parent: String) -> Bool {
        let childPath = URL(fileURLWithPath: child).standardizedFileURL.path
        let parentPath = URL(fileURLWithPath: parent).standardizedFileURL.path
        if childPath == parentPath { return true }
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        return childPath.hasPrefix(prefix)
    }
}

public enum ActionFingerprintVerifier {
    public static func verify(
        recorded: ActionFingerprint,
        live: BackendMetadata?,
        volumeKind: VolumeKind
    ) -> ActionVerificationResult {
        guard let live else {
            return ActionVerificationResult(
                isMatch: false,
                isMissing: true,
                reasons: [ScheduledActionRules.missingSourceMessage]
            )
        }

        var reasons: [String] = []
        if recorded.entryType != live.entryType {
            reasons.append("Entry type changed (was \(recorded.entryType.rawValue), now \(live.entryType.rawValue))")
        }

        if recorded.entryType == .file && live.entryType == .file && recorded.logicalSize != live.logicalSize {
            reasons.append("Size changed (was \(recorded.logicalSize), now \(live.logicalSize))")
        }

        if recorded.entryType == .symlink {
            if recorded.symlinkTarget != live.symlinkTarget {
                reasons.append("Symlink target changed")
            }
        }

        if let recordedModified = recorded.modifiedAt, let liveModified = live.modifiedAt {
            let tolerance: TimeInterval = (volumeKind == .ftp || volumeKind == .ftps) ? 60 : 2
            if abs(recordedModified.timeIntervalSince(liveModified)) > tolerance {
                reasons.append("Modified time changed")
            }
        }

        if volumeKind == .folder || volumeKind == .removable {
            if let recordedID = recorded.fileID, let liveID = live.fileID, recordedID != liveID {
                reasons.append("File ID changed")
            }
        }

        return ActionVerificationResult(isMatch: reasons.isEmpty, isMissing: false, reasons: reasons)
    }
}

public struct ScheduledActionEvaluation: Equatable, Sendable {
    public var action: ScheduledAction
    public var isMissingSource: Bool
    public var isMissingDestinationParent: Bool

    public init(action: ScheduledAction, isMissingSource: Bool, isMissingDestinationParent: Bool = false) {
        self.action = action
        self.isMissingSource = isMissingSource
        self.isMissingDestinationParent = isMissingDestinationParent
    }

    public var canRunAnyway: Bool {
        !isMissingSource && !isMissingDestinationParent && action.status == .conflict
    }
}

/// Re-evaluates a pending/conflict action during checks/refresh and immediately before execution.
/// Conflict is not sticky: if the live item matches again it returns to pending.
/// Offline required Volumes stay pending (not conflicts). Missing source or destination parent
/// conflicts can never be overridden; metadata mismatches can be overridden with overrideConflict.
public enum ScheduledActionEvaluator {
    public static func evaluate(
        action: ScheduledAction,
        availability: VolumeAvailability,
        live: BackendMetadata?,
        volumeKind: VolumeKind,
        destinationAvailability: VolumeAvailability? = nil,
        destinationParentLive: BackendMetadata? = nil,
        overrideConflict: Bool = false
    ) -> ScheduledActionEvaluation {
        var revised = action
        let destinationAvailabilityResolved: VolumeAvailability
        if action.kind == .move {
            if let destinationAvailability {
                destinationAvailabilityResolved = destinationAvailability
            } else if action.destinationVolumeID == nil || action.destinationVolumeID == action.sourceVolumeID {
                destinationAvailabilityResolved = availability
            } else {
                destinationAvailabilityResolved = .offline(reason: "Destination Volume availability unknown")
            }
        } else {
            destinationAvailabilityResolved = .online
        }

        guard availability == .online, destinationAvailabilityResolved == .online else {
            revised.status = .pending
            revised.errorMessage = nil
            revised.completedAt = nil
            return ScheduledActionEvaluation(action: revised, isMissingSource: false, isMissingDestinationParent: false)
        }

        let verification = ActionFingerprintVerifier.verify(
            recorded: action.fingerprint,
            live: live,
            volumeKind: volumeKind
        )
        if verification.isMissing {
            revised.status = .conflict
            revised.errorMessage = ScheduledActionRules.missingSourceMessage
            revised.completedAt = nil
            return ScheduledActionEvaluation(action: revised, isMissingSource: true, isMissingDestinationParent: false)
        }

        var reasons: [String] = []
        if !verification.isMatch && !overrideConflict {
            reasons.append(contentsOf: verification.reasons)
        }

        var isMissingDestinationParent = false
        if action.kind == .move {
            if let destinationRelativePath = action.destinationRelativePath,
               (try? ScheduledActionRules.validateRelativePath(destinationRelativePath)) != nil {
                let parent = ScheduledActionRules.parentFolder(of: destinationRelativePath)
                if let destinationParentLive {
                    if destinationParentLive.entryType != .folder {
                        isMissingDestinationParent = true
                        reasons.append("Destination parent is not a folder: /\(parent)")
                    }
                } else {
                    isMissingDestinationParent = true
                    reasons.append(ScheduledActionRules.missingDestinationParentMessage(folder: parent))
                }
            } else {
                isMissingDestinationParent = true
                reasons.append("Destination path is missing or invalid.")
            }
        }

        if !reasons.isEmpty {
            revised.status = .conflict
            revised.errorMessage = "Conflict: " + reasons.joined(separator: "; ")
            revised.completedAt = nil
            return ScheduledActionEvaluation(
                action: revised,
                isMissingSource: false,
                isMissingDestinationParent: isMissingDestinationParent
            )
        }
        revised.status = .pending
        revised.errorMessage = nil
        revised.completedAt = nil
        return ScheduledActionEvaluation(action: revised, isMissingSource: false, isMissingDestinationParent: false)
    }
}

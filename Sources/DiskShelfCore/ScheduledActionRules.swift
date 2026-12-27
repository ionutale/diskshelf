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
        let scalars = path.unicodeScalars
        if let first = scalars.first, first.value == 0x2F || first.value == 0x7E {
            throw DiskShelfError.invalidInput("Path must be relative: \(path)")
        }
        for scalar in scalars where scalar.value < 0x20 || scalar.value == 0x7F {
            throw DiskShelfError.invalidInput("Path contains control characters: \(path)")
        }
        var components: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in scalars {
            if scalar.value == 0x2F {
                components.append(String(current))
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
        }
        components.append(String(current))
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
        if destination.unicodeScalars.starts(with: source.unicodeScalars) {
            let remainder = destination.unicodeScalars.dropFirst(source.unicodeScalars.count)
            if remainder.first?.value == 0x2F {
                throw DiskShelfError.invalidInput("Destination cannot be inside the source folder.")
            }
        }
        return destination
    }

    public static func destinationPath(folder: String, filename: String) throws -> String {
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFolder: String
        if trimmedFolder.isEmpty || trimmedFolder == "/" {
            normalizedFolder = ""
        } else {
            normalizedFolder = try validateRelativePath(trimmedFolder)
        }
        guard !filename.isEmpty else {
            throw DiskShelfError.invalidInput("Destination filename cannot be empty.")
        }
        for scalar in filename.unicodeScalars {
            if scalar.value == 0x2F {
                throw DiskShelfError.invalidInput("Destination filename cannot contain '/'.")
            }
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw DiskShelfError.invalidInput("Destination filename contains control characters.")
            }
        }
        guard filename != "." && filename != ".." else {
            throw DiskShelfError.invalidInput("Destination filename is invalid.")
        }
        let combined = normalizedFolder.isEmpty ? filename : normalizedFolder + "/" + filename
        return try validateRelativePath(combined)
    }

    public static func parentFolder(of relativePath: String) -> String {
        guard let slash = relativePath.unicodeScalars.lastIndex(where: { $0.value == 0x2F }) else { return "" }
        return String(relativePath[..<slash])
    }

    /// Returns desiredPath if free; otherwise inserts " 2", " 3", … before the final extension.
    /// Never overwrites: the caller's exists closure must check live existence.
    public static func uniqueDestinationPath(
        for desiredPath: String,
        exists: (String) throws -> Bool
    ) throws -> String {
        if try !exists(desiredPath) { return desiredPath }
        let directory: String
        let fileName: String
        if let slash = desiredPath.unicodeScalars.lastIndex(where: { $0.value == 0x2F }) {
            directory = String(desiredPath[..<slash])
            let after = desiredPath.unicodeScalars.index(after: slash)
            fileName = String(desiredPath[after...])
        } else {
            directory = ""
            fileName = desiredPath
        }
        let base: String
        let ext: String
        if let dot = fileName.unicodeScalars.lastIndex(where: { $0.value == 0x2E }),
           dot != fileName.unicodeScalars.startIndex {
            base = String(fileName[..<dot])
            ext = String(fileName[dot...])
        } else {
            base = fileName
            ext = ""
        }
        var number = 2
        let maxAttempts = 100_000
        while number < maxAttempts {
            let candidateName = "\(base) \(number)\(ext)"
            let candidate = directory.isEmpty ? candidateName : directory + "/" + candidateName
            if try !exists(candidate) { return candidate }
            number += 1
        }
        throw DiskShelfError.fileOperation("Unable to find an available destination name for /\(desiredPath).")
    }

    /// Resolves symlinks in the longest existing prefix of a path, then reattaches any missing suffix.
    public static func canonicalizedPath(_ path: String) -> String {
        var current = URL(fileURLWithPath: path).standardizedFileURL
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: current.path) {
            let last = current.lastPathComponent
            if last.isEmpty || current.path == "/" { break }
            suffix.insert(last, at: 0)
            current.deleteLastPathComponent()
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in suffix {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    /// Scheduling-time containment check for cross-Volume moves using normalized endpoints.
    public static func validateCrossVolumeMoveEndpoints(
        sourceEndpoint: String,
        sourceRelativePath: String,
        destinationEndpoint: String,
        destinationRelativePath: String
    ) throws {
        let sourceFull = canonicalizedPath(
            URL(fileURLWithPath: sourceEndpoint).appendingPathComponent(sourceRelativePath).path
        )
        let destinationFull = canonicalizedPath(
            URL(fileURLWithPath: destinationEndpoint).appendingPathComponent(destinationRelativePath).path
        )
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
        destinationRelativePath: String,
        sourceUsername: String? = nil,
        destinationUsername: String? = nil
    ) throws {
        guard let source = URLComponents(string: sourceEndpoint),
              let destination = URLComponents(string: destinationEndpoint) else {
            throw DiskShelfError.invalidInput("Unable to validate FTP endpoints for overlap.")
        }
        let sourceScheme = source.scheme?.lowercased() ?? ""
        let destinationScheme = destination.scheme?.lowercased() ?? ""
        guard (sourceScheme == "ftp" || sourceScheme == "ftps"),
              (destinationScheme == "ftp" || destinationScheme == "ftps"),
              let sourceHost = source.host?.lowercased(),
              let destinationHost = destination.host?.lowercased(),
              !sourceHost.isEmpty, !destinationHost.isEmpty else {
            throw DiskShelfError.invalidInput("Unable to validate FTP endpoints for overlap.")
        }
        let sourceUser = (sourceUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let destinationUser = (destinationUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Different login homes/chroots may map "/" to different trees.
        guard sourceHost == destinationHost, sourceUser == destinationUser else { return }
        let sourceRoot = source.path.isEmpty ? "/" : source.path
        let destinationRoot = destination.path.isEmpty ? "/" : destination.path
        let sourcePath = try FTPCommandBuilder.absolutePath(rootPath: sourceRoot, relativePath: sourceRelativePath)
        let destinationPath = try FTPCommandBuilder.absolutePath(rootPath: destinationRoot, relativePath: destinationRelativePath)
        let sourceLower = sourcePath.lowercased()
        let destinationLower = destinationPath.lowercased()
        if endpointPathIsInside(destinationLower, of: sourceLower) {
            throw DiskShelfError.invalidInput("Destination overlaps the source tree.")
        }
    }

    public static func endpointPathIsInside(_ child: String, of parent: String) -> Bool {
        let childPath = URL(fileURLWithPath: child).standardizedFileURL.path.lowercased()
        let parentPath = URL(fileURLWithPath: parent).standardizedFileURL.path.lowercased()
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

        if recorded.entryType == .symlink, let recordedTarget = recorded.symlinkTarget {
            if recordedTarget != live.symlinkTarget {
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
/// Offline required Volumes leave the action unchanged (neither new conflicts nor conflict clearing). Missing source or destination parent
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
            return ScheduledActionEvaluation(action: action, isMissingSource: false, isMissingDestinationParent: false)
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

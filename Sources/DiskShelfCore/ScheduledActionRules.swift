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

    public init(action: ScheduledAction, isMissingSource: Bool) {
        self.action = action
        self.isMissingSource = isMissingSource
    }
}

/// Re-evaluates a pending/conflict action during checks/refresh.
/// Conflict is not sticky: if the live item matches again it returns to pending.
public enum ScheduledActionEvaluator {
    public static func evaluate(
        action: ScheduledAction,
        availability: VolumeAvailability,
        live: BackendMetadata?,
        volumeKind: VolumeKind
    ) -> ScheduledActionEvaluation {
        var revised = action
        guard availability == .online else {
            revised.status = .pending
            revised.errorMessage = nil
            revised.completedAt = nil
            return ScheduledActionEvaluation(action: revised, isMissingSource: false)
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
            return ScheduledActionEvaluation(action: revised, isMissingSource: true)
        }
        if !verification.isMatch {
            revised.status = .conflict
            revised.errorMessage = "Conflict: " + verification.reasons.joined(separator: "; ")
            revised.completedAt = nil
            return ScheduledActionEvaluation(action: revised, isMissingSource: false)
        }
        revised.status = .pending
        revised.errorMessage = nil
        revised.completedAt = nil
        return ScheduledActionEvaluation(action: revised, isMissingSource: false)
    }
}

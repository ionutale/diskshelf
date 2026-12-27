import SwiftUI
import DiskShelfCore

private enum HistoryFilter: String, CaseIterable, Identifiable {
    case all
    case completed
    case failed
    case cancelled

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }
}

private struct ActionConfirmationRequest: Identifiable {
    let id = UUID()
    let action: ScheduledAction
    let overrideConflict: Bool
}

struct ScheduledActionsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmation: ActionConfirmationRequest?
    @State private var confirmingApproveAll = false
    @State private var confirmingClearHistory = false
    @State private var historyFilter: HistoryFilter = .all
    @State private var now = Date()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if model.activeScheduledActions.isEmpty && model.finalScheduledActions.isEmpty {
                ContentUnavailableView {
                    Label("No Scheduled Actions", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text("Use “Schedule Delete…” or “Schedule Move…” from a file's context menu or the Inspector to queue an action for later.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text("Open")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                        if model.activeScheduledActions.isEmpty {
                            Text("No open scheduled actions.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        } else {
                            ForEach(model.activeScheduledActions) { action in
                                ScheduledActionRow(
                                    action: action,
                                    now: now,
                                    onApprove: {
                                        confirmation = ActionConfirmationRequest(action: action, overrideConflict: false)
                                    },
                                    onRunAnyway: {
                                        confirmation = ActionConfirmationRequest(action: action, overrideConflict: true)
                                    }
                                )
                                .padding(.horizontal, 16)
                                .id("pending-\(action.id)")
                                Divider()
                                    .padding(.leading, 16)
                            }
                        }

                        Divider()
                            .padding(.top, 8)

                        HStack(spacing: 8) {
                            Text("History")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("History Filter", selection: $historyFilter) {
                                ForEach(HistoryFilter.allCases) { filter in
                                    Text(filter.title).tag(filter)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .frame(width: 130)
                            Button("Clear History", role: .destructive) {
                                confirmingClearHistory = true
                            }
                            .controlSize(.small)
                            .disabled(model.clearableFinalScheduledActions.isEmpty || model.isApprovingScheduledAction)
                            .help("Clear completed, failed, and cancelled actions. Pending, running, and cleanup-pending failed actions are kept.")
                            .alert("Clear History?", isPresented: $confirmingClearHistory) {
                                Button("Cancel", role: .cancel) {}
                                Button("Clear History", role: .destructive) {
                                    Task { await model.clearScheduledActionHistory() }
                                }
                            } message: {
                                Text("Delete \(model.clearableFinalScheduledActions.count) finished history entries? Failed actions awaiting temporary cleanup are kept. This cannot be undone.")
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 6)

                        if filteredHistoryActions.isEmpty {
                            Text(historyEmptyMessage)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        } else {
                            ForEach(filteredHistoryActions) { action in
                                HistoryActionRow(action: action)
                                    .padding(.horizontal, 16)
                                    .id("history-\(action.id)")
                                Divider()
                                    .padding(.leading, 16)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .alert(
            confirmation.map { confirmationTitle(for: $0) } ?? "",
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ),
            presenting: confirmation
        ) { request in
            Button("Cancel", role: .cancel) {
                confirmation = nil
            }
            if request.action.kind == .delete || request.overrideConflict {
                Button(confirmationButtonTitle(for: request), role: .destructive) {
                    let action = request.action
                    let override = request.overrideConflict
                    confirmation = nil
                    Task { await model.approveScheduledAction(action, overrideConflict: override) }
                }
            } else {
                Button(confirmationButtonTitle(for: request)) {
                    let action = request.action
                    let override = request.overrideConflict
                    confirmation = nil
                    Task { await model.approveScheduledAction(action, overrideConflict: override) }
                }
            }
        } message: { request in
            Text(confirmationMessage(for: request))
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                now = Date()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Scheduled Actions")
                        .font(.title2.weight(.semibold))
                    Text("Queue Move and Delete actions for later. Nothing runs until you approve it while the required Volumes are online.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.pendingScheduledActionCount > 0 {
                    Text(openStatusSummary)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
                if model.isApprovingScheduledAction {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Running…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    confirmingApproveAll = true
                } label: {
                    Label("Approve All Ready", systemImage: "checkmark.circle")
                }
                .controlSize(.small)
                .disabled(
                    model.isApprovingScheduledAction
                        || model.isCheckingScheduledActionSources
                        || model.readyPendingScheduledActions.isEmpty
                )
                .help("Run every ready pending action sequentially in creation order")
                .alert("Approve All Ready?", isPresented: $confirmingApproveAll) {
                    Button("Cancel", role: .cancel) {}
                    if model.readyPendingScheduledActions.contains(where: { $0.kind == .delete }) {
                        Button("Approve All Ready", role: .destructive) {
                            Task { await model.approveAllReadyScheduledActions() }
                        }
                    } else {
                        Button("Approve All Ready") {
                            Task { await model.approveAllReadyScheduledActions() }
                        }
                    }
                } message: {
                    Text(approveAllMessage)
                }
                Button {
                    Task { await model.refreshScheduledActions() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(model.isCheckingScheduledActionSources || model.isApprovingScheduledAction)
                .help("Check Volume availability and re-verify live sources")
            }
            if !relevantVolumes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(relevantVolumes) { volume in
                            VolumeAvailabilityChip(
                                volume: volume,
                                availability: model.volumeAvailability[volume.id] ?? .checking
                            )
                        }
                    }
                }
            }
        }
        .padding(16)
    }

    private var openStatusSummary: String {
        let pending = model.scheduledActions.filter { $0.status == .pending }.count
        let conflicts = model.scheduledActions.filter { $0.status == .conflict }.count
        if conflicts > 0 {
            return "\(pending) pending · \(conflicts) conflict\(conflicts == 1 ? "" : "s")"
        }
        return "\(pending) pending"
    }

    private var relevantVolumes: [Volume] {
        var ids = Set<Int64>()
        for action in model.activeScheduledActions {
            for id in model.requiredVolumeIDs(for: action) {
                ids.insert(id)
            }
        }
        return model.volumes.filter { ids.contains($0.id) }
    }

    private var filteredHistoryActions: [ScheduledAction] {
        let all = model.finalScheduledActions
        switch historyFilter {
        case .all: return all
        case .completed: return all.filter { $0.status == .completed }
        case .failed: return all.filter { $0.status == .failed }
        case .cancelled: return all.filter { $0.status == .cancelled }
        }
    }

    private var historyEmptyMessage: String {
        if model.finalScheduledActions.isEmpty {
            return "No completed, failed, or cancelled actions yet."
        }
        return "No \(historyFilter.title.lowercased()) actions."
    }

    private var approveAllMessage: String {
        let ready = model.readyPendingScheduledActions
        let count = ready.count
        let deleteCount = ready.filter { $0.kind == .delete }.count
        var message = "Approve and run \(count) ready pending action\(count == 1 ? "" : "s") sequentially in creation order? Each action is re-verified immediately before it runs. Offline, not-due, or conflicted actions are skipped, and a failure does not stop later actions."
        if deleteCount > 0 {
            message += " \(deleteCount) Delete action\(deleteCount == 1 ? "" : "s") will permanently delete items with no Trash and no undo."
        }
        let details: [String] = ready.enumerated().map { index, action in
            let sourceVolume = model.volume(id: action.sourceVolumeID)?.name ?? "Unavailable Volume"
            let sourcePath = action.sourceRelativePath.isEmpty ? "/" : action.sourceRelativePath
            var line = "\(index + 1). \(action.kind == .delete ? "Delete" : "Move") \(sourceVolume):/\(sourcePath)"
            if action.kind == .move {
                let destinationID = action.destinationVolumeID ?? action.sourceVolumeID
                let destinationVolume = model.volume(id: destinationID)?.name ?? "Unavailable Volume"
                let destinationPath = action.destinationRelativePath ?? ""
                line += " → \(destinationVolume):/\(destinationPath)"
            }
            if let notBefore = action.notBefore {
                line += " (not before \(formatDate(notBefore)))"
            }
            return line
        }
        if !details.isEmpty {
            message += "\n\n" + details.joined(separator: "\n")
        }
        return message
    }

    private func confirmationTitle(for request: ActionConfirmationRequest) -> String {
        if request.overrideConflict {
            return request.action.kind == .move ? "Run Anyway and Move?" : "Run Anyway and Permanently Delete?"
        }
        return request.action.kind == .move ? "Move Item?" : "Permanently Delete?"
    }

    private func confirmationButtonTitle(for request: ActionConfirmationRequest) -> String {
        if request.overrideConflict { return "Run Anyway" }
        return request.action.kind == .move ? "Move Item" : "Delete Permanently"
    }

    private func confirmationMessage(for request: ActionConfirmationRequest) -> String {
        let action = request.action
        let sourceVolumeName = model.volume(id: action.sourceVolumeID)?.name ?? "Unavailable Volume"
        let displayPath = action.sourceRelativePath.isEmpty ? "/" : action.sourceRelativePath
        let itemName = action.fingerprint.name.isEmpty
            ? (action.sourceRelativePath as NSString).lastPathComponent
            : action.fingerprint.name
        if action.kind == .move {
            let destinationID = action.destinationVolumeID ?? action.sourceVolumeID
            let destinationVolumeName = model.volume(id: destinationID)?.name ?? "Unavailable Volume"
            let destinationPath = action.destinationRelativePath ?? ""
            if request.overrideConflict {
                let reason = action.errorMessage ?? "Live metadata no longer matches the recorded Snapshot."
                var overrideMessage = "The live item no longer matches the recorded Snapshot (\(reason)). Running anyway will move “\(itemName)” as it exists now from \(sourceVolumeName) at /\(displayPath) to \(destinationVolumeName) at /\(destinationPath). An existing destination is auto-renamed, never overwritten. This conflict override will be recorded."
                if let notBefore = action.notBefore {
                    overrideMessage += " Not-before: \(formatDate(notBefore))."
                }
                return overrideMessage
            }
            var message = "This will move “\(itemName)” from \(sourceVolumeName) at /\(displayPath) to \(destinationVolumeName) at /\(destinationPath). The live source and destination folder are verified first; an existing destination is auto-renamed, never overwritten."
            if let notBefore = action.notBefore {
                message += " Not-before: \(formatDate(notBefore))."
            }
            return message
        }
        if request.overrideConflict {
            let reason = action.errorMessage ?? "Live metadata no longer matches the recorded Snapshot."
            var overrideMessage = "The live item no longer matches the recorded Snapshot (\(reason)). Running anyway will permanently delete “\(itemName)” as it exists now on \(sourceVolumeName) at /\(displayPath). There is no Trash and this cannot be undone. This conflict override will be recorded."
            if let notBefore = action.notBefore {
                overrideMessage += " Not-before: \(formatDate(notBefore))."
            }
            return overrideMessage
        }
        var message = "This will permanently delete “\(itemName)” from \(sourceVolumeName) at /\(displayPath). There is no Trash and this cannot be undone."
        if let notBefore = action.notBefore {
            message += " Not-before: \(formatDate(notBefore))."
        }
        return message
    }
}

private struct VolumeAvailabilityChip: View {
    let volume: Volume
    let availability: VolumeAvailability

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "externaldrive")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(volume.name)
                .font(.caption.weight(.semibold))
            Text(statusText)
                .font(.caption)
                .foregroundStyle(statusColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(statusColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
        .help(statusText)
    }

    private var statusText: String {
        switch availability {
        case .checking: return "Checking…"
        case .online: return "Online"
        case .offline(let reason): return "Offline — \(reason)"
        }
    }

    private var statusColor: Color {
        switch availability {
        case .checking: return .orange
        case .online: return .green
        case .offline: return .red
        }
    }
}

private struct ScheduledActionRow: View {
    @EnvironmentObject private var model: AppModel
    let action: ScheduledAction
    let now: Date
    let onApprove: () -> Void
    let onRunAnyway: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: action.kind == .delete ? "trash" : "arrow.right.doc.on.clipboard")
                .font(.title3)
                .foregroundStyle(action.kind == .delete ? Color.red : Color.blue)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(action.kind == .delete ? "Delete" : "Move")
                        .font(.headline)
                    if action.kind == .delete {
                        Text("Permanent")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.15), in: Capsule())
                            .foregroundStyle(.red)
                    }
                    StatusPill(status: action.status)
                    if model.isScheduledActionSourceMissing(action) {
                        Text("Source Missing")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.15), in: Capsule())
                            .foregroundStyle(.red)
                    }
                    if model.isScheduledActionDestinationMissing(action) {
                        Text("Destination Missing")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.15), in: Capsule())
                            .foregroundStyle(.red)
                    }
                }
                HStack(spacing: 5) {
                    Image(systemName: "externaldrive")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(volumeName)
                        .font(.callout.weight(.medium))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(action.sourceRelativePath.isEmpty ? "/" : "/" + action.sourceRelativePath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("/" + action.sourceRelativePath)
                }
                if action.kind == .move, let destinationPath = action.destinationRelativePath {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("To")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(destinationVolumeName)
                            .font(.callout.weight(.medium))
                        Text("·")
                            .foregroundStyle(.secondary)
                        Text("/" + destinationPath)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(destinationPath)
                    }
                }
                if let notBefore = action.notBefore {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        Text("Not before \(formatDate(notBefore))")
                        Text(isDue ? "· Due" : "· Not yet due")
                            .foregroundStyle(isDue ? Color.secondary : Color.orange)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text("Created \(formatDate(action.createdAt))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = action.errorMessage, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer(minLength: 8)
            if model.isScheduledActionInFlight(action) || action.status == .running {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Running…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                rowActions
            }
        }
        .padding(.vertical, 6)
    }

    private var isDue: Bool {
        model.isScheduledActionDue(action, now: now)
    }

    @ViewBuilder
    private var rowActions: some View {
        HStack(spacing: 8) {
            if action.status == .pending {
                Button("Approve…") {
                    onApprove()
                }
                .buttonStyle(.bordered)
                .tint(action.kind == .delete ? .red : .accentColor)
                .controlSize(.small)
                .disabled(!model.canApproveScheduledAction(action, now: now) || model.isApprovingScheduledAction)
                .help(approvalHelp)
            } else if action.status == .conflict
                        && !model.isScheduledActionSourceMissing(action)
                        && !model.isScheduledActionDestinationMissing(action) {
                Button("Run Anyway…") {
                    onRunAnyway()
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(!model.canApproveScheduledAction(action, overrideConflict: true, now: now) || model.isApprovingScheduledAction)
                .help(approvalHelp)
            }
            if action.status == .pending || action.status == .conflict {
                Button("Cancel", role: .destructive) {
                    Task { await model.cancelScheduledAction(action) }
                }
                .controlSize(.small)
                .help("Cancel this scheduled action")
            }
        }
    }

    private var approvalHelp: String {
        if model.isApprovingScheduledAction {
            return "Another action is running; wait or cancel this pending action"
        }
        if let notBefore = action.notBefore, now < notBefore {
            return "Not due until \(formatDate(notBefore))"
        }
        if !model.areRequiredVolumesOnline(for: action) {
            let names = model.requiredVolumeIDs(for: action).compactMap { model.volume(id: $0)?.name }
            return names.isEmpty ? "Waiting for Volume availability check" : "Required Volume offline: \(names.joined(separator: ", "))"
        }
        if model.isScheduledActionSourceMissing(action) {
            return "Source is missing; cancel this action"
        }
        if model.isScheduledActionDestinationMissing(action) {
            return "Destination folder is missing; cancel this action"
        }
        if action.status == .conflict {
            return "Override the metadata mismatch after confirmation"
        }
        return action.kind == .move
            ? "Review and move this item"
            : "Review and permanently delete this item"
    }

    private var volumeName: String {
        model.volume(id: action.sourceVolumeID)?.name ?? "Unavailable Volume"
    }

    private var destinationVolumeName: String {
        let destinationID = action.destinationVolumeID ?? action.sourceVolumeID
        return model.volume(id: destinationID)?.name ?? "Unavailable Volume"
    }
}

private struct HistoryActionRow: View {
    @EnvironmentObject private var model: AppModel
    let action: ScheduledAction

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: action.kind == .delete ? "trash" : "arrow.right.doc.on.clipboard")
                .font(.title3)
                .foregroundStyle(action.kind == .delete ? Color.red : Color.blue)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(action.kind == .delete ? "Delete" : "Move")
                        .font(.headline)
                    if action.kind == .delete {
                        Text("Permanent")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.15), in: Capsule())
                            .foregroundStyle(.red)
                    }
                    StatusPill(status: action.status)
                }
                HStack(spacing: 5) {
                    Image(systemName: "externaldrive")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(volumeName)
                        .font(.callout.weight(.medium))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(action.sourceRelativePath.isEmpty ? "/" : "/" + action.sourceRelativePath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("/" + action.sourceRelativePath)
                }
                if action.kind == .move, let destinationPath = action.destinationRelativePath {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("To")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(destinationVolumeName)
                            .font(.callout.weight(.medium))
                        Text("·")
                            .foregroundStyle(.secondary)
                        Text("/" + destinationPath)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(destinationPath)
                    }
                }
                if let resolved = action.resolvedDestinationPath, !resolved.isEmpty {
                    Text("Resolved destination: /\(resolved)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if action.didOverrideConflict {
                    Text("Conflict override used")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if action.status == .failed, let temp = action.workingTempPath, !temp.isEmpty {
                    Text("Temporary copy pending cleanup: /\(temp)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let result = action.resultMessage, !result.isEmpty {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = action.errorMessage, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private var volumeName: String {
        model.volume(id: action.sourceVolumeID)?.name ?? "Unavailable Volume"
    }

    private var destinationVolumeName: String {
        let destinationID = action.destinationVolumeID ?? action.sourceVolumeID
        return model.volume(id: destinationID)?.name ?? "Unavailable Volume"
    }

    private var statusLine: String {
        let date = (action.completedAt ?? action.createdAt).formatted(date: .abbreviated, time: .shortened)
        switch action.status {
        case .completed: return "Completed \(date)"
        case .failed: return "Failed \(date)"
        case .cancelled: return "Cancelled \(date)"
        case .pending, .conflict, .running: return date
        }
    }
}

private struct StatusPill: View {
    let status: ScheduledActionStatus

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint)
    }

    private var label: String {
        switch status {
        case .pending: return "Pending"
        case .conflict: return "Conflict"
        case .running: return "Running"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private var tint: Color {
        switch status {
        case .pending: return .orange
        case .conflict: return .red
        case .running: return .blue
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}

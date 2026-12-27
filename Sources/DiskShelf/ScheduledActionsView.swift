import SwiftUI
import DiskShelfCore

private struct ActionConfirmationRequest: Identifiable {
    let id = UUID()
    let action: ScheduledAction
    let overrideConflict: Bool
}

struct ScheduledActionsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmation: ActionConfirmationRequest?

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Scheduled Actions")
                        .font(.title2.weight(.semibold))
                    Text("Move and Delete actions queued while a Volume is offline. Nothing runs until you approve it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.pendingScheduledActionCount > 0 {
                    Text("\(model.pendingScheduledActionCount) pending")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }
            .padding(16)
            Divider()

            if model.pendingScheduledActions.isEmpty {
                ContentUnavailableView {
                    Label("No Scheduled Actions", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text("Use “Schedule Delete…” from a file's context menu or the Inspector to queue an action for later.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section("Pending") {
                        ForEach(model.pendingScheduledActions) { action in
                            ScheduledActionRow(
                                action: action,
                                onApprove: {
                                    confirmation = ActionConfirmationRequest(action: action, overrideConflict: false)
                                },
                                onRunAnyway: {
                                    confirmation = ActionConfirmationRequest(action: action, overrideConflict: true)
                                }
                            )
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .alert(
            confirmation.map { $0.overrideConflict ? "Run Anyway and Permanently Delete?" : "Permanently Delete?" } ?? "",
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ),
            presenting: confirmation
        ) { request in
            Button("Cancel", role: .cancel) {
                confirmation = nil
            }
            Button(request.overrideConflict ? "Run Anyway" : "Delete Permanently", role: .destructive) {
                let action = request.action
                let override = request.overrideConflict
                confirmation = nil
                Task { await model.approveScheduledAction(action, overrideConflict: override) }
            }
        } message: { request in
            Text(confirmationMessage(for: request))
        }
    }

    private func confirmationMessage(for request: ActionConfirmationRequest) -> String {
        let action = request.action
        let volumeName = model.volume(id: action.sourceVolumeID)?.name ?? "Unavailable Volume"
        let displayPath = action.sourceRelativePath.isEmpty ? "/" : action.sourceRelativePath
        let itemName = action.fingerprint.name.isEmpty
            ? (action.sourceRelativePath as NSString).lastPathComponent
            : action.fingerprint.name
        if request.overrideConflict {
            let reason = action.errorMessage ?? "Live metadata no longer matches the recorded Snapshot."
            return "The live item no longer matches the recorded Snapshot (\(reason)). Running anyway will permanently delete “\(itemName)” as it exists now on \(volumeName) at /\(displayPath). There is no Trash and this cannot be undone."
        }
        var message = "This will permanently delete “\(itemName)” from \(volumeName) at /\(displayPath). There is no Trash and this cannot be undone."
        if let notBefore = action.notBefore {
            message += " Not-before: \(formatDate(notBefore))."
        }
        return message
    }
}

private struct ScheduledActionRow: View {
    @EnvironmentObject private var model: AppModel
    let action: ScheduledAction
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
                }
                HStack(spacing: 5) {
                    Image(systemName: "externaldrive")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(volumeName)
                        .font(.callout.weight(.medium))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(action.sourceRelativePath.isEmpty ? "/" : action.sourceRelativePath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(action.sourceRelativePath)
                }
                if let notBefore = action.notBefore {
                    Text("Not before \(formatDate(notBefore))")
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
            if model.isScheduledActionInFlight(action) {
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

    @ViewBuilder
    private var rowActions: some View {
        HStack(spacing: 8) {
            if action.status == .pending {
                Button("Approve…") {
                    onApprove()
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(model.isScheduledActionSourceMissing(action))
                .help("Review and permanently delete this item")
            } else if action.status == .conflict && !model.isScheduledActionSourceMissing(action) {
                Button("Run Anyway…") {
                    onRunAnyway()
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .help("Override the metadata mismatch after confirmation")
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

    private var volumeName: String {
        model.volume(id: action.sourceVolumeID)?.name ?? "Unavailable Volume"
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

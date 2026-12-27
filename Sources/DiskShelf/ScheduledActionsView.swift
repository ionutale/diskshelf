import SwiftUI
import DiskShelfCore

struct ScheduledActionsView: View {
    @EnvironmentObject private var model: AppModel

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
                    ForEach(model.pendingScheduledActions) { action in
                        ScheduledActionRow(action: action)
                    }
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct ScheduledActionRow: View {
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
            Button("Cancel", role: .destructive) {
                Task { await model.cancelScheduledAction(action) }
            }
            .controlSize(.small)
            .help("Cancel this scheduled action")
        }
        .padding(.vertical, 6)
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

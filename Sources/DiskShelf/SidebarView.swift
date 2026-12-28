import SwiftUI
import DiskShelfCore

private enum SidebarDeleteTarget: Identifiable {
    case volume(Volume)

    var id: String {
        switch self {
        case .volume(let volume): return "volume-\(volume.id)"
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    @State private var deleteTarget: SidebarDeleteTarget?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DiskShelf")
                        .font(.title3.weight(.bold))
                    Text("Offline Disk Catalog")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("Scan Folder…") { model.chooseLocalFolder() }
                    Button("Scan Mounted Volume…") { model.sheet = .mountedVolumes }
                    Divider()
                    Button("Add SMB Share…") { model.sheet = .addSMB }
                    Button("Add FTP/FTPS Server…") { model.sheet = .addFTP }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.title3)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Add Source")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()

            Button {
                model.showScheduledActions()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(model.showingScheduledActions ? Color.accentColor : .secondary)
                    Text("Scheduled Actions")
                        .font(.callout.weight(.medium))
                    Spacer()
                    if model.pendingScheduledActionCount > 0 {
                        Text("\(model.pendingScheduledActionCount)")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.22), in: Capsule())
                            .help("Pending and conflicted scheduled actions; running actions are not counted")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(model.showingScheduledActions ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .padding(.horizontal, 8)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 4)
            Divider()

            if model.volumes.isEmpty {
                ContentUnavailableView {
                    Label("No Volumes Yet", systemImage: "externaldrive.badge.plus")
                } description: {
                    Text("Add a folder, removable disk, SMB share, or FTP/FTPS server to start cataloging.")
                } actions: {
                    Button("Scan Folder…") { model.chooseLocalFolder() }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.volumes) { volume in
                            let snapshots = model.snapshotsByVolume[volume.id] ?? []
                            let isSelected = !model.showingScheduledActions && model.selectedVolumeID == volume.id
                            HStack(spacing: 8) {
                                Image(systemName: volumeSymbolName(volume.kind))
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(volume.name)
                                        .font(.headline)
                                        .lineLimit(1)
                                    if let latest = snapshots.first {
                                        Text("\(latest.entryCount) entries · \(formatDateLong(latest.scannedAt))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    } else {
                                        Text("\(volume.kind.displayName) · Not scanned yet")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                Menu {
                                    Button("Rescan") { model.rescan(volume: volume) }
                                    Button("Edit Volume…") { model.sheet = .editVolume(volume) }
                                    Divider()
                                    Button("Delete Volume…", role: .destructive) {
                                        deleteTarget = .volume(volume)
                                    }
                                    .disabled(!model.deletionImpact(for: volume).canDelete)
                                    .help(deleteVolumeHelp(for: volume))
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help("Volume actions")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                            )
                            .onTapGesture {
                                Task { await model.selectVolume(volume) }
                            }
                            .contextMenu {
                                Button("Rescan \(volume.name)") { model.rescan(volume: volume) }
                                Button("Edit Volume…") { model.sheet = .editVolume(volume) }
                                Divider()
                                Button("Delete Volume…", role: .destructive) {
                                    deleteTarget = .volume(volume)
                                }
                                .disabled(!model.deletionImpact(for: volume).canDelete)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }
        }
        .alert(item: $deleteTarget) { target in
            switch target {
            case .volume(let volume):
                let snapshotCount = model.snapshotsByVolume[volume.id]?.count ?? 0
                let impact = model.deletionImpact(for: volume)
                if !impact.canDelete {
                    let reason = impact.runningCount > 0
                        ? "A scheduled action is currently running on this Volume. Wait for it to finish or fail before deleting the Volume."
                        : "A failed cross-Volume move still has a partial temporary copy awaiting cleanup on this Volume. Bring the Volume online and refresh so cleanup can finish before deleting the Volume."
                    return Alert(
                        title: Text("Cannot Delete Volume “\(volume.name)”"),
                        message: Text(reason),
                        dismissButton: .cancel()
                    )
                }
                var message = "This permanently removes the volume, \(snapshotCount) Snapshot(s), and all its tags and notes from the Library. The source itself is not touched."
                if impact.cascadeCount > 0 {
                    message += " It also removes \(impact.cascadeCount) pending/conflict scheduled action(s) for this Volume."
                }
                if impact.finalCount > 0 {
                    message += " \(impact.finalCount) scheduled action history record(s) will also be removed."
                }
                return Alert(
                    title: Text("Delete Volume “\(volume.name)”?"),
                    message: Text(message),
                    primaryButton: .destructive(Text("Delete Volume")) {
                        Task { await model.deleteVolume(volume) }
                    },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    private func deleteVolumeHelp(for volume: Volume) -> String {
        let impact = model.deletionImpact(for: volume)
        if impact.runningCount > 0 {
            return "A scheduled action is running on this Volume"
        }
        if impact.cleanupPendingCount > 0 {
            return "A failed action still has a temporary copy awaiting cleanup on this Volume"
        }
        return "Delete this Volume from the Library"
    }
}

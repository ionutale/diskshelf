import SwiftUI
import DiskShelfCore

private enum SidebarDeleteTarget: Identifiable {
    case snapshot(Snapshot, Volume?)
    case volume(Volume)

    var id: String {
        switch self {
        case .snapshot(let snapshot, _): return "snapshot-\(snapshot.id)"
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
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.volumes) { volume in
                            let snapshots = model.snapshotsByVolume[volume.id] ?? []
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Image(systemName: volumeSymbolName(volume.kind))
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(volume.name)
                                            .font(.headline)
                                            .lineLimit(1)
                                        Text(volume.kind.displayName)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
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
                                }
                                .padding(.horizontal, 10)
                                .padding(.top, 2)

                                if snapshots.isEmpty {
                                    Text("Not scanned yet")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 4)
                                } else {
                                    ForEach(snapshots) { snapshot in
                                        SnapshotRow(
                                            snapshot: snapshot,
                                            volumeName: volume.name,
                                            isLatest: snapshot.id == snapshots.first?.id,
                                            isSelected: !model.showingScheduledActions && model.selectedSnapshotID == snapshot.id
                                        )
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            Task { await model.selectSnapshot(snapshot) }
                                        }
                                        .contextMenu {
                                            Button("Rescan \(volume.name)") { model.rescan(volume: volume) }
                                            Button("Compare Snapshots…") { model.sheet = .compareSnapshots }
                                            Divider()
                                            Button("Delete Snapshot…", role: .destructive) {
                                                deleteTarget = .snapshot(snapshot, volume)
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .alert(item: $deleteTarget) { target in
            switch target {
            case .snapshot(let snapshot, let volume):
                return Alert(
                    title: Text("Delete Snapshot?"),
                    message: Text("This removes \(snapshot.entryCount) entries from \(formatDateLong(snapshot.scannedAt)) for “\(volume?.name ?? "this volume")”. Tags and notes are kept."),
                    primaryButton: .destructive(Text("Delete")) {
                        Task { await model.deleteSnapshot(snapshot) }
                    },
                    secondaryButton: .cancel()
                )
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

private struct SnapshotRow: View {
    let snapshot: Snapshot
    let volumeName: String
    let isLatest: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.caption)
                .foregroundStyle(isSelected ? .primary : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(formatDateLong(snapshot.scannedAt))
                        .font(.callout)
                        .lineLimit(1)
                    if isLatest {
                        Text("LATEST")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                    }
                }
                Text("\(snapshot.entryCount) entries · \(formatBytes(snapshot.totalLogicalBytes))" + (snapshot.errorCount > 0 ? " · \(snapshot.errorCount) errors" : ""))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.clear)
        )
    }
}

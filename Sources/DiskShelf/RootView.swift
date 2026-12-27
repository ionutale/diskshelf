import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 340)
        } content: {
            MainContentView()
                .navigationSplitViewColumnWidth(min: 520, ideal: 720)
        } detail: {
            InspectorView()
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 380)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if let volume = model.selectedVolume {
                        model.rescan(volume: volume)
                    }
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .help("Rescan selected Volume")
                .disabled(model.selectedVolume == nil)

                Button {
                    model.sheet = .duplicates
                } label: {
                    Label("Duplicates", systemImage: "doc.on.doc")
                }
                .help("Find Duplicate Files")
                .disabled(model.selectedSnapshot == nil)

                Button {
                    model.sheet = .compareSnapshots
                } label: {
                    Label("Compare", systemImage: "arrow.left.arrow.right")
                }
                .help("Compare Snapshots")
                .disabled(model.selectedVolume == nil)

                Menu {
                    Button("Export Snapshot as CSV…") {
                        Task { await model.exportCurrent(format: .csv, subtreeOnly: false) }
                    }
                    Button("Export Snapshot as JSON…") {
                        Task { await model.exportCurrent(format: .json, subtreeOnly: false) }
                    }
                    Divider()
                    Button("Export Current Folder as CSV…") {
                        Task { await model.exportCurrent(format: .csv, subtreeOnly: true) }
                    }
                    .disabled(model.currentPath.isEmpty)
                    Button("Export Current Folder as JSON…") {
                        Task { await model.exportCurrent(format: .json, subtreeOnly: true) }
                    }
                    .disabled(model.currentPath.isEmpty)
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(model.selectedSnapshot == nil)

                Menu {
                    Button("Scan Folder…") { model.chooseLocalFolder() }
                    Button("Scan Mounted Volume…") { model.sheet = .mountedVolumes }
                    Divider()
                    Button("Add SMB Share…") { model.sheet = .addSMB }
                    Button("Add FTP/FTPS Server…") { model.sheet = .addFTP }
                } label: {
                    Label("Add Source", systemImage: "plus")
                }
                .help("Add a Source to the Library")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ScanStatusBar()
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .addSMB:
                AddSMBView()
            case .addFTP:
                AddFTPView()
            case .mountedVolumes:
                MountedVolumesView()
            case .editVolume(let volume):
                EditVolumeView(volume: volume)
            case .duplicates:
                DuplicateFinderView()
            case .compareSnapshots:
                CompareSnapshotsView()
            case .scheduleDelete(let entry, let volumeID):
                ScheduleDeleteView(entry: entry, volumeID: volumeID)
            case .scheduleMove(let entry, let volumeID):
                ScheduleMoveView(entry: entry, volumeID: volumeID)
            }
        }
        .alert("DiskShelf", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .task {
            await model.bootstrap()
        }
    }
}

struct ScanStatusBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let status = model.scanStatus {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scanning \(status.volumeName)")
                        .font(.caption.weight(.semibold))
                    if let progress = status.progress {
                        Text("\(progress.filesScanned) files · \(progress.foldersScanned) folders · \(formatBytes(progress.bytesScanned)) · \(progress.currentPath.isEmpty ? "/" : progress.currentPath)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Connecting and preparing…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.queuedScanCount > 0 {
                    Text("\(model.queuedScanCount) queued")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Cancel") {
                    model.cancelActiveScan()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }
}

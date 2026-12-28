import SwiftUI
import DiskShelfCore

extension Entry {
    var modifiedSortValue: Double {
        modifiedAt?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
    }
}

struct MainContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.showingScheduledActions {
                ScheduledActionsView()
            } else {
                BreadcrumbBar()
                Divider()
                SearchFilterBar()
                Divider()

                if model.selectedSnapshotID == nil && !model.isSearchActive {
                    ContentUnavailableView {
                        Label("No Snapshot Selected", systemImage: "tray")
                    } description: {
                        Text("Add a Source and run a Scan to start cataloging your disks, shares, and servers.")
                    } actions: {
                        Button("Scan Folder…") { model.chooseLocalFolder() }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.isSearchActive {
                    SearchResultsView()
                } else {
                    BrowserHeader()
                    Divider()
                    switch model.browserMode {
                    case .list:
                        EntryTableView()
                    case .treemap:
                        TreemapBrowserView()
                    }
                }
            }
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search names, paths, tags, notes")
        .onChange(of: model.searchKey) { _, _ in
            model.scheduleSearch()
        }
    }
}

private struct BrowserHeader: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Picker("View", selection: $model.browserMode) {
                ForEach(BrowserMode.allCases) { mode in
                    Label(mode.rawValue, systemImage: mode.systemImage).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 148)

            if model.browserMode == .treemap {
                Picker("Size", selection: $model.treemapMetric) {
                    Text("Physical").tag(TreemapMetric.physical)
                    Text("Logical").tag(TreemapMetric.logical)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 136)
                .help("Treemap size metric")
            }

            Spacer(minLength: 4)

            Toggle("Deleted", isOn: Binding(
                get: { model.showTombstones },
                set: { newValue in
                    Task { await model.setShowTombstones(newValue) }
                }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .fixedSize()

            Text("\(model.entries.count) items")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}

private struct BreadcrumbBar: View {
    @EnvironmentObject private var model: AppModel
    @State private var snapshotPendingDelete: Snapshot?

    var body: some View {
        let components = model.breadcrumbComponents()
        HStack(spacing: 6) {
            Button {
                Task { await model.navigateUp() }
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.borderless)
            .disabled(model.currentPath.isEmpty)
            .help("Back")

            Button {
                Task { await model.openFolder("") }
            } label: {
                Label(model.selectedVolumeName, systemImage: volumeSymbolName(model.selectedVolume?.kind ?? .folder))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            ForEach(components.indices, id: \.self) { index in
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button(components[index]) {
                    Task { await model.openFolder(model.path(forBreadcrumbIndex: index)) }
                }
                .buttonStyle(.plain)
                .font(.callout)
                .lineLimit(1)
            }

            Spacer()

            if let snapshot = model.selectedSnapshot {
                let snapshots = model.snapshotsByVolume[snapshot.volumeID] ?? []
                Menu {
                    ForEach(snapshots) { candidate in
                        Button {
                            Task { await model.selectSnapshot(candidate) }
                        } label: {
                            Label(
                                snapshotMenuTitle(candidate, isLatest: candidate.id == snapshots.first?.id),
                                systemImage: candidate.id == snapshot.id ? "checkmark" : "clock"
                            )
                        }
                    }
                    Divider()
                    Button("Compare Snapshots…") {
                        model.sheet = .compareSnapshots
                    }
                    .disabled(snapshots.count < 2)
                    Button("Delete This Snapshot…", role: .destructive) {
                        snapshotPendingDelete = snapshot
                    }
                } label: {
                    Label("Snapshot: \(formatDateLong(snapshot.scannedAt))", systemImage: "clock.arrow.circlepath")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose Snapshot")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 38)
        .alert(item: $snapshotPendingDelete) { snapshot in
            Alert(
                title: Text("Delete Snapshot?"),
                message: Text("This removes \(snapshot.entryCount) entries from \(formatDateLong(snapshot.scannedAt)) for “\(model.selectedVolumeName)”. Tags and notes are kept."),
                primaryButton: .destructive(Text("Delete")) {
                    Task { await model.deleteSnapshot(snapshot) }
                },
                secondaryButton: .cancel()
            )
        }
    }

    private func snapshotMenuTitle(_ snapshot: Snapshot, isLatest: Bool) -> String {
        let base = "\(formatDateLong(snapshot.scannedAt)) · \(snapshot.entryCount) entries"
        return isLatest ? "\(base) · Latest" : base
    }
}

private struct SearchFilterBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Picker("Scope", selection: $model.searchScope) {
                ForEach(SearchScopeOption.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .labelsHidden()
            .frame(width: 148)
            .help("Search scope")

            Toggle("Deleted", isOn: $model.searchIncludeTombstones)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .fixedSize()
                .help("Include Tombstones in search")

            TextField("Ext", text: $model.searchExtension, prompt: Text("jpg,png"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 82)
            TextField("Min", text: $model.searchMinSizeMB, prompt: Text("Min MB"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 48)
            TextField("Max", text: $model.searchMaxSizeMB, prompt: Text("Max MB"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 48)

            if model.isSearching {
                ProgressView()
                    .controlSize(.small)
            }

            Spacer(minLength: 2)

            if model.isSearchActive {
                Button("Clear") {
                    model.clearSearch()
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

private struct EntryTableView: View {
    @EnvironmentObject private var model: AppModel

    private var selectionBinding: Binding<Set<Int64>> {
        Binding(
            get: { model.selectedEntryID.map { [$0] } ?? [] },
            set: { newValue in
                model.selectEntry(id: newValue.first)
            }
        )
    }

    var body: some View {
        if model.entries.isEmpty && model.currentPath.isEmpty && model.selectedSnapshot != nil {
            ContentUnavailableView {
                Label("Empty Volume", systemImage: "folder")
            } description: {
                Text("This Snapshot has no entries yet.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Table(model.sortedEntries, selection: selectionBinding, sortOrder: $model.sortOrder) {
                TableColumn("Name", value: \.name) { entry in
                    HStack(spacing: 6) {
                        Image(systemName: entrySymbolName(entry))
                            .foregroundStyle(entry.isTombstone ? .secondary : Color.accentColor)
                            .frame(width: 16)
                        Text(entry.name)
                            .foregroundStyle(entry.isTombstone ? .secondary : .primary)
                            .lineLimit(1)
                        if entry.isTombstone {
                            Text("deleted")
                                .font(.caption2)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.red.opacity(0.15), in: Capsule())
                                .foregroundStyle(.red)
                        }
                        Spacer(minLength: 0)
                    }
                    .help(entry.relativePath.isEmpty ? "/" : entry.relativePath)
                }
                TableColumn("Kind", value: \.kind) { entry in
                    Text(entry.kind)
                        .foregroundStyle(entry.isTombstone ? .secondary : .primary)
                        .lineLimit(1)
                }
                TableColumn("Size", value: \.logicalSize) { entry in
                    Text(formatBytes(entry.logicalSize))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .help("Logical: \(entry.logicalSize) bytes · Physical: \(entry.physicalSize) bytes")
                        .foregroundStyle(entry.isTombstone ? .secondary : .primary)
                }
                TableColumn("Modified", value: \.modifiedSortValue) { entry in
                    Text(formatDate(entry.modifiedAt))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                TableColumn("Tags") { entry in
                    Text(tagString(for: entry))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contextMenu(forSelectionType: Int64.self) { ids in
                if let id = ids.first, let entry = model.entries.first(where: { $0.id == id }) {
                    if entry.isDirectory {
                        Button("Open Folder") {
                            Task { await model.openFolder(entry.relativePath) }
                        }
                    }
                    Button("Copy Path") {
                        copyToPasteboard(entry.relativePath.isEmpty ? "/" : entry.relativePath)
                    }
                    Button("Reveal in Finder") {
                        reveal(entry: entry)
                    }
                    .disabled(!canReveal(entry: entry))
                    if let volume = model.selectedVolume,
                       model.supportsScheduledActions(volume),
                       !entry.relativePath.isEmpty,
                       !entry.isTombstone {
                        Divider()
                        Button("Schedule Move…") {
                            model.presentScheduleMove(entry: entry, volumeID: volume.id)
                        }
                        Button("Schedule Delete…", role: .destructive) {
                            model.presentScheduleDelete(entry: entry, volumeID: volume.id)
                        }
                    }
                }
            } primaryAction: { ids in
                if let id = ids.first, let entry = model.entries.first(where: { $0.id == id }), entry.isDirectory {
                    Task { await model.openFolder(entry.relativePath) }
                }
            }
            .onChange(of: model.selectedEntryID) { _, newValue in
                if let newValue, !model.entries.contains(where: { $0.id == newValue }) {
                    // Selection came from treemap/search; Table binding will reflect it if present.
                    _ = newValue
                }
            }
        }
    }

    private func tagString(for entry: Entry) -> String {
        guard let annotation = model.volumeAnnotations[entry.relativePath], !annotation.tags.isEmpty else {
            return ""
        }
        return annotation.tags.map(\.name).sorted().joined(separator: ", ")
    }

    private func canReveal(entry: Entry) -> Bool {
        guard let volume = model.selectedVolume, volume.kind == .folder || volume.kind == .removable else { return false }
        let url = URL(fileURLWithPath: volume.endpoint).appendingPathComponent(entry.relativePath)
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func reveal(entry: Entry) {
        guard let volume = model.selectedVolume, volume.kind == .folder || volume.kind == .removable else { return }
        let url = URL(fileURLWithPath: volume.endpoint).appendingPathComponent(entry.relativePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

private struct SearchResultsView: View {
    @EnvironmentObject private var model: AppModel

    private var selectionBinding: Binding<Set<Int64>> {
        Binding(
            get: { model.selectedEntryID.map { [$0] } ?? [] },
            set: { newValue in model.selectEntry(id: newValue.first) }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.isSearching ? "Searching…" : "\(model.searchResults.count) results")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if model.searchResults.isEmpty && !model.isSearching {
                ContentUnavailableView {
                    Label("No Matches", systemImage: "magnifyingglass")
                } description: {
                    Text("Try a different query, scope, or filter.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(model.searchResults, selection: selectionBinding) {
                    TableColumn("Name") { hit in
                        HStack(spacing: 6) {
                            Image(systemName: entrySymbolName(hit.entry))
                                .foregroundStyle(hit.entry.isTombstone ? .secondary : Color.accentColor)
                            Text(hit.entry.name)
                                .foregroundStyle(hit.entry.isTombstone ? .secondary : .primary)
                                .lineLimit(1)
                            if hit.entry.isTombstone {
                                Text("deleted")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    TableColumn("Kind") { hit in
                        Text(hit.entry.kind).lineLimit(1)
                    }
                    TableColumn("Size") { hit in
                        Text(formatBytes(hit.entry.logicalSize))
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    TableColumn("Path") { hit in
                        Text(hit.entry.relativePath.isEmpty ? "/" : hit.entry.relativePath)
                            .lineLimit(1)
                            .help(hit.entry.relativePath)
                    }
                    TableColumn("Volume") { hit in
                        Text(hit.volumeName).lineLimit(1)
                    }
                    TableColumn("Snapshot") { hit in
                        Text(formatDateLong(hit.snapshotScannedAt))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contextMenu(forSelectionType: Int64.self) { ids in
                    if let id = ids.first,
                       let hit = model.searchResults.first(where: { $0.entry.id == id }),
                       let volume = model.volume(id: hit.volumeID),
                       model.supportsScheduledActions(volume),
                       !hit.entry.relativePath.isEmpty,
                       !hit.entry.isTombstone {
                        Button("Schedule Move…") {
                            model.presentScheduleMove(entry: hit.entry, volumeID: hit.volumeID)
                        }
                        Button("Schedule Delete…", role: .destructive) {
                            model.presentScheduleDelete(entry: hit.entry, volumeID: hit.volumeID)
                        }
                    }
                }
            }
        }
    }
}

private struct TreemapBrowserView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.entries.isEmpty {
            ContentUnavailableView {
                Label("Nothing to Show", systemImage: "square.grid.3x3")
            } description: {
                Text("This folder has no sized entries to visualize.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { proxy in
                let width = Double(proxy.size.width)
                let height = Double(proxy.size.height)
                let blocks = TreemapLayout.layout(
                    entries: model.entries,
                    metric: model.treemapMetric,
                    width: width,
                    height: height,
                    maxItems: 200
                )
                ZStack(alignment: .topLeading) {
                    Color(nsColor: .windowBackgroundColor)
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        treemapBlock(block)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func treemapBlock(_ block: TreemapBlock) -> some View {
        let width = max(block.rect.width, 0.5)
        let height = max(block.rect.height, 0.5)
        let isSelected = block.entry?.id == model.selectedEntryID && model.selectedEntryID != nil
        let fillColor: Color = {
            if block.isAggregate {
                return Color.gray.opacity(0.35)
            }
            guard let entry = block.entry else { return Color.gray.opacity(0.25) }
            let index = KindPalette.colorIndex(for: entry.kind)
            return colorFromHex(KindPalette.hexColors[index])
        }()
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(fillColor.opacity(block.entry?.isTombstone == true ? 0.35 : 0.9))
            if block.isAggregate {
                Text("\(block.aggregateCount) smaller items")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.black.opacity(0.75))
                    .lineLimit(2)
                    .padding(4)
            } else if let entry = block.entry {
                Text(entry.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.black.opacity(0.85))
                    .lineLimit(2)
                    .padding(4)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipped()
        .overlay(
            Rectangle()
                .stroke(isSelected ? Color.accentColor : Color.white.opacity(0.25), lineWidth: isSelected ? 3 : 0.5)
        )
        .position(x: block.rect.x + block.rect.width / 2, y: block.rect.y + block.rect.height / 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if let entry = block.entry, entry.isDirectory {
                Task { await model.openFolder(entry.relativePath) }
            }
        }
        .onTapGesture {
            if let entry = block.entry {
                model.selectEntry(id: entry.id)
            }
        }
        .help(block.isAggregate ? "\(block.aggregateCount) smaller items" : (block.entry?.relativePath ?? ""))
        .accessibilityLabel(block.isAggregate ? "\(block.aggregateCount) smaller items" : (block.entry?.name ?? ""))
        .contextMenu {
            if let entry = block.entry,
               let volume = model.selectedVolume,
               model.supportsScheduledActions(volume),
               !entry.relativePath.isEmpty,
               !entry.isTombstone {
                Button("Schedule Move…") {
                    model.presentScheduleMove(entry: entry, volumeID: volume.id)
                }
                Button("Schedule Delete…", role: .destructive) {
                    model.presentScheduleDelete(entry: entry, volumeID: volume.id)
                }
            }
        }
    }
}

import Foundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import DiskShelfCore

enum BrowserMode: String, CaseIterable, Identifiable {
    case list = "List"
    case treemap = "Treemap"

    var id: String { rawValue }
    var systemImage: String {
        switch self {
        case .list: return "list.bullet"
        case .treemap: return "square.grid.3x3"
        }
    }
}

enum SearchScopeOption: String, CaseIterable, Identifiable {
    case currentSnapshot = "Current Snapshot"
    case latestPerVolume = "Latest per Volume"
    case allSnapshots = "All Snapshots"

    var id: String { rawValue }
}

enum DuplicateScope: String, CaseIterable, Identifiable {
    case currentSnapshot = "Current Snapshot"
    case allVolumeSnapshots = "All Snapshots of Volume"

    var id: String { rawValue }
}

struct DuplicateProgressInfo: Equatable, Sendable {
    var processed: Int
    var total: Int
}

struct MountedVolumeInfo: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    var name: String
    var url: URL
    var capacityBytes: Int64?
    var isRemovable: Bool
}

struct ScanStatus: Equatable, Sendable {
    var volumeID: Int64
    var volumeName: String
    var progress: ScanProgress?
}

enum AppSheet: Identifiable {
    case addSMB
    case addFTP
    case mountedVolumes
    case editVolume(Volume)
    case duplicates
    case compareSnapshots
    case scheduleDelete(entry: Entry, volumeID: Int64)
    case scheduleMove(entry: Entry, volumeID: Int64)

    var id: String {
        switch self {
        case .addSMB: return "addSMB"
        case .addFTP: return "addFTP"
        case .mountedVolumes: return "mountedVolumes"
        case .editVolume(let volume): return "editVolume-\(volume.id)"
        case .duplicates: return "duplicates"
        case .compareSnapshots: return "compareSnapshots"
        case .scheduleDelete(let entry, let volumeID): return "scheduleDelete-\(entry.id)-\(volumeID)"
        case .scheduleMove(let entry, let volumeID): return "scheduleMove-\(entry.id)-\(volumeID)"
        }
    }
}

private enum ScanTaskOutcome: Sendable {
    case success(Snapshot, Volume, ScanControl)
    case cancelled
    case failure(String)
}

final class ScanControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelledFlag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledFlag
    }

    func cancel() {
        lock.lock()
        cancelledFlag = true
        lock.unlock()
    }
}

@MainActor
final class AppModel: ObservableObject {
    let store: LibraryStore
    let credentialStore: any CredentialStore
    let mounter: any SMBMounting

    @Published var volumes: [Volume] = []
    @Published var snapshotsByVolume: [Int64: [Snapshot]] = [:]
    @Published var selectedSnapshotID: Int64?
    @Published var selectedVolumeID: Int64?
    @Published var currentPath: String = ""
    @Published var entries: [Entry] = []
    @Published var showTombstones: Bool = true
    @Published var selectedEntryID: Int64?
    @Published var selectedEntry: Entry?
    @Published var selectedEntryVolumeID: Int64?
    @Published var selectedEntryTags: [Tag] = []
    @Published var noteDraft: String = ""
    @Published var volumeAnnotations: [String: EntryAnnotation] = [:]
    @Published var browserMode: BrowserMode = .list
    @Published var treemapMetric: TreemapMetric = .physical
    @Published var sortOrder: [KeyPathComparator<Entry>] = [KeyPathComparator(\.name, order: .forward)]

    // Search
    @Published var searchText: String = ""
    @Published var searchScope: SearchScopeOption = .currentSnapshot
    @Published var searchIncludeTombstones: Bool = false
    @Published var searchExtension: String = ""
    @Published var searchMinSizeMB: String = ""
    @Published var searchMaxSizeMB: String = ""
    @Published var searchResults: [SearchHit] = []
    @Published var isSearching: Bool = false

    // Scans
    @Published var scanStatus: ScanStatus?
    @Published var queuedScanCount: Int = 0

    // Duplicates / diff
    @Published var duplicateReport: DuplicateReport?
    @Published var duplicateProgress: DuplicateProgressInfo?
    @Published var isFindingDuplicates: Bool = false
    @Published var diffResult: SnapshotDiff?
    @Published var isDiffing: Bool = false

    @Published var alertMessage: String?
    @Published var sheet: AppSheet?
    @Published var scheduledActions: [ScheduledAction] = []
    @Published var showingScheduledActions: Bool = false
    @Published var scheduledActionInFlightIDs: Set<Int64> = []
    @Published var missingScheduledActionIDs: Set<Int64> = []
    @Published var missingScheduledActionDestinationIDs: Set<Int64> = []
    @Published var volumeAvailability: [Int64: VolumeAvailability] = [:]
    @Published var isCheckingScheduledActionSources: Bool = false
    @Published var isRunningScheduledActionBatch: Bool = false

    private var scanQueue: [Volume] = []
    private var activeScanControl: ScanControl?
    private var searchTask: Task<Void, Never>?
    private var duplicateTask: Task<Void, Never>?
    private var bootstrapped = false

    init() {
        let libraryURL = LibraryPaths.defaultLibraryURL()
        do {
            try FileManager.default.createDirectory(at: LibraryPaths.applicationSupportDirectory(), withIntermediateDirectories: true)
            self.store = try LibraryStore(url: libraryURL)
        } catch {
            fatalError("Unable to open DiskShelf Library at \(libraryURL.path): \(error)")
        }
        self.credentialStore = KeychainCredentialStore()
        self.mounter = NetFSMBMounter()
    }

    // MARK: - Bootstrap / library reload

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        await performLaunchScheduledActionRecovery()
        await reloadLibrary(selecting: selectedSnapshotID)
    }

    private func performLaunchScheduledActionRecovery() async {
        do {
            _ = try await store.reconcileInterruptedScheduledActions(at: Date())
        } catch {
            report(error)
        }
        let checker = VolumeAvailabilityChecker(credentialStore: credentialStore, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentialStore, mounter: mounter)
        _ = await ScheduledActionRecovery.cleanupTemporaryPaths(
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }
    }

    private func cleanupStaleTemporaryPaths(checker: VolumeAvailabilityChecker, factory: VolumeBackendFactory) async {
        let hasCandidates = scheduledActions.contains { $0.status == .failed && $0.workingTempPath != nil }
        guard hasCandidates else { return }
        let cleaned = await ScheduledActionRecovery.cleanupTemporaryPaths(
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }
        if !cleaned.isEmpty {
            await reloadScheduledActionsLight()
        }
    }

    func reloadLibrary(selecting snapshotID: Int64?) async {
        let keepScheduledActions = showingScheduledActions
        do {
            let loadedVolumes = try await store.volumes()
            var loadedSnapshots: [Int64: [Snapshot]] = [:]
            for volume in loadedVolumes {
                loadedSnapshots[volume.id] = try await store.snapshots(volumeID: volume.id)
            }
            volumes = loadedVolumes
            snapshotsByVolume = loadedSnapshots
            await reloadScheduledActions()

            if let snapshotID, let snapshot = findSnapshot(id: snapshotID) {
                await selectSnapshot(snapshot)
            } else if let current = selectedSnapshotID, let snapshot = findSnapshot(id: current) {
                await selectSnapshot(snapshot)
            } else if let firstVolume = loadedVolumes.first, let latest = loadedSnapshots[firstVolume.id]?.first {
                await selectSnapshot(latest)
            } else {
                selectedSnapshotID = nil
                selectedVolumeID = nil
                currentPath = ""
                entries = []
                selectedEntryID = nil
                selectedEntry = nil
                selectedEntryTags = []
                noteDraft = ""
                searchResults = []
            }
            if keepScheduledActions {
                showingScheduledActions = true
            }
        } catch {
            report(error)
        }
    }

    func findSnapshot(id: Int64) -> Snapshot? {
        for snapshots in snapshotsByVolume.values {
            if let match = snapshots.first(where: { $0.id == id }) { return match }
        }
        return nil
    }

    func volume(id: Int64) -> Volume? {
        volumes.first { $0.id == id }
    }

    var selectedSnapshot: Snapshot? {
        guard let id = selectedSnapshotID else { return nil }
        return findSnapshot(id: id)
    }

    var selectedVolume: Volume? {
        guard let id = selectedVolumeID else { return nil }
        return volume(id: id)
    }

    var selectedVolumeName: String {
        selectedVolume?.name ?? "Library"
    }

    // MARK: - Snapshot browsing

    func selectSnapshot(_ snapshot: Snapshot) async {
        showingScheduledActions = false
        selectedSnapshotID = snapshot.id
        selectedVolumeID = snapshot.volumeID
        currentPath = ""
        selectedEntryID = nil
        selectedEntry = nil
        selectedEntryVolumeID = nil
        selectedEntryTags = []
        noteDraft = ""
        volumeAnnotations = [:]
        await reloadEntries()
        if isSearchActive {
            scheduleSearch()
        } else {
            searchResults = []
        }
    }

    func reloadEntries() async {
        guard let snapshotID = selectedSnapshotID else {
            entries = []
            return
        }
        do {
            entries = try await store.children(
                snapshotID: snapshotID,
                parentPath: currentPath,
                includeTombstones: showTombstones,
                sortKey: .name,
                ascending: true
            )
            if let snapshot = findSnapshot(id: snapshotID) {
                volumeAnnotations = try await store.annotations(volumeID: snapshot.volumeID)
            }
            if let selectedEntryID, let updated = entries.first(where: { $0.id == selectedEntryID }) {
                selectedEntry = updated
            } else if selectedEntryID != nil && searchResults.isEmpty {
                selectedEntryID = nil
                selectedEntry = nil
                selectedEntryVolumeID = nil
                selectedEntryTags = []
                noteDraft = ""
            }
        } catch {
            report(error)
        }
    }

    func setShowTombstones(_ show: Bool) async {
        showTombstones = show
        selectedEntryID = nil
        selectedEntry = nil
        selectedEntryTags = []
        noteDraft = ""
        await reloadEntries()
    }

    func openFolder(_ path: String) async {
        currentPath = path
        selectedEntryID = nil
        selectedEntry = nil
        selectedEntryVolumeID = nil
        selectedEntryTags = []
        noteDraft = ""
        await reloadEntries()
    }

    func navigateUp() async {
        guard !currentPath.isEmpty else { return }
        var components = currentPath.split(separator: "/").map(String.init)
        components.removeLast()
        await openFolder(components.joined(separator: "/"))
    }

    func openSelectedFolder() async {
        guard let selectedEntry, selectedEntry.isDirectory else { return }
        await openFolder(selectedEntry.relativePath)
    }

    func breadcrumbComponents() -> [String] {
        currentPath.split(separator: "/").map(String.init)
    }

    func path(forBreadcrumbIndex index: Int) -> String {
        let comps = breadcrumbComponents()
        guard index >= 0, index < comps.count else { return "" }
        return comps[0...index].joined(separator: "/")
    }

    // MARK: - Selection / inspector

    func selectEntry(id: Int64?) {
        selectedEntryID = id
        guard let id else {
            selectedEntry = nil
            selectedEntryVolumeID = nil
            selectedEntryTags = []
            noteDraft = ""
            return
        }
        Task {
            await loadSelectedEntry(id: id)
        }
    }

    private func loadSelectedEntry(id: Int64) async {
        var entry: Entry?
        var volumeID: Int64?
        if let match = entries.first(where: { $0.id == id }) {
            entry = match
            volumeID = selectedVolumeID
        } else if let hit = searchResults.first(where: { $0.entry.id == id }) {
            entry = hit.entry
            volumeID = hit.volumeID
        }
        guard let entry, let volumeID else { return }
        selectedEntry = entry
        selectedEntryVolumeID = volumeID
        do {
            selectedEntryTags = try await store.tags(volumeID: volumeID, relativePath: entry.relativePath)
            noteDraft = try await store.note(volumeID: volumeID, relativePath: entry.relativePath)?.body ?? ""
        } catch {
            report(error)
        }
    }

    func addTag(name: String, color: String?) async {
        guard let entry = selectedEntry, let volumeID = selectedEntryVolumeID else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try await store.setTag(volumeID: volumeID, relativePath: entry.relativePath, name: trimmed, color: color)
            selectedEntryTags = try await store.tags(volumeID: volumeID, relativePath: entry.relativePath)
            volumeAnnotations = try await store.annotations(volumeID: volumeID)
            scheduleSearchIfNeeded()
        } catch {
            report(error)
        }
    }

    func removeTag(_ tag: Tag) async {
        do {
            try await store.deleteTag(id: tag.id)
            if let entry = selectedEntry, let volumeID = selectedEntryVolumeID {
                selectedEntryTags = try await store.tags(volumeID: volumeID, relativePath: entry.relativePath)
                volumeAnnotations = try await store.annotations(volumeID: volumeID)
            }
            scheduleSearchIfNeeded()
        } catch {
            report(error)
        }
    }

    func saveNote() async {
        guard let entry = selectedEntry, let volumeID = selectedEntryVolumeID else { return }
        do {
            _ = try await store.setNote(volumeID: volumeID, relativePath: entry.relativePath, body: noteDraft)
            volumeAnnotations = try await store.annotations(volumeID: volumeID)
            scheduleSearchIfNeeded()
        } catch {
            report(error)
        }
    }

    // MARK: - Search

    var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !searchExtension.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !searchMinSizeMB.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !searchMaxSizeMB.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || searchScope != .currentSnapshot
            || searchIncludeTombstones
    }

    var searchKey: String {
        [
            searchText,
            searchScope.rawValue,
            searchIncludeTombstones ? "1" : "0",
            searchExtension,
            searchMinSizeMB,
            searchMaxSizeMB,
            selectedSnapshotID.map(String.init) ?? "",
            selectedVolumeID.map(String.init) ?? ""
        ].joined(separator: "|")
    }

    func scheduleSearch() {
        searchTask?.cancel()
        let key = searchKey
        guard isSearchActive else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.performSearch(forKey: key)
        }
    }

    private func scheduleSearchIfNeeded() {
        if isSearchActive { scheduleSearch() }
    }

    private func performSearch(forKey key: String) async {
        guard key == searchKey, isSearchActive else {
            isSearching = false
            return
        }
        guard let selectedSnapshotID else {
            searchResults = []
            isSearching = false
            return
        }
        let scope: SearchScope
        switch searchScope {
        case .currentSnapshot:
            scope = .snapshot(selectedSnapshotID)
        case .latestPerVolume:
            scope = .latestPerVolume
        case .allSnapshots:
            scope = .allSnapshots
        }

        let extensions: Set<String>? = {
            let parts = searchExtension
                .split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : Set(parts)
        }()
        let minBytes = Int64(searchMinSizeMB).map { $0 * 1_024 * 1_024 }
        let maxBytes = Int64(searchMaxSizeMB).map { $0 * 1_024 * 1_024 }
        let filter = SearchFilter(
            scope: scope,
            includeTombstones: searchIncludeTombstones,
            extensions: extensions,
            minLogicalSize: minBytes,
            maxLogicalSize: maxBytes,
            limit: 1000
        )
        do {
            let hits = try await store.search(query: searchText, filter: filter)
            guard key == searchKey, !Task.isCancelled else { return }
            searchResults = hits
            isSearching = false
        } catch {
            if !Task.isCancelled {
                isSearching = false
                report(error)
            }
        }
    }

    func clearSearch() {
        searchTask?.cancel()
        searchText = ""
        searchExtension = ""
        searchMinSizeMB = ""
        searchMaxSizeMB = ""
        searchScope = .currentSnapshot
        searchIncludeTombstones = false
        searchResults = []
        isSearching = false
    }

    // MARK: - Scanning

    func enqueueScan(_ volume: Volume) {
        scanQueue.append(volume)
        queuedScanCount = scanQueue.count
        startNextScanIfNeeded()
    }

    func rescan(volume: Volume) {
        enqueueScan(volume)
    }

    func cancelActiveScan() {
        activeScanControl?.cancel()
    }

    private func startNextScanIfNeeded() {
        guard activeScanControl == nil, !scanQueue.isEmpty else { return }
        let volume = scanQueue.removeFirst()
        queuedScanCount = scanQueue.count
        let control = ScanControl()
        activeScanControl = control
        scanStatus = ScanStatus(volumeID: volume.id, volumeName: volume.name, progress: nil)

        let store = self.store
        let credentials = self.credentialStore
        let mounter = self.mounter
        let options = ScanOptions(exclusions: volume.exclusions)
        let progressHandler: @Sendable (ScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                self?.updateScanProgress(progress, control: control)
            }
        }

        let scanOutcomeTask = Task.detached(priority: .userInitiated) { [store, credentials, mounter, options, progressHandler, control, volume] () -> ScanTaskOutcome in
            do {
                let result = try VolumeScanService.scan(
                    volume: volume,
                    credentialStore: credentials,
                    mounter: mounter,
                    options: options,
                    progress: progressHandler,
                    isCancelled: { control.isCancelled }
                )
                let snapshot = try await store.createSnapshot(
                    volumeID: volume.id,
                    entries: result.entries,
                    metadata: result.metadata,
                    errorCount: result.errors.count,
                    scannedAt: Date(),
                    durationSeconds: result.elapsed
                )
                return .success(snapshot, volume, control)
            } catch let error as DiskShelfError where error == .cancelled {
                return .cancelled
            } catch {
                return .failure(error.localizedDescription)
            }
        }
        Task { @MainActor [weak self] in
            let outcome = await scanOutcomeTask.value
            guard let self else { return }
            switch outcome {
            case .success(let snapshot, let scannedVolume, let scanControl):
                self.finishScanSuccess(snapshot: snapshot, volume: scannedVolume, control: scanControl)
            case .cancelled:
                self.finishScanFailure(error: DiskShelfError.cancelled, volume: volume, control: control)
            case .failure(let message):
                self.finishScanFailure(error: DiskShelfError.scan(message), volume: volume, control: control)
            }
        }
    }

    private func updateScanProgress(_ progress: ScanProgress, control: ScanControl) {
        guard activeScanControl === control else { return }
        scanStatus?.progress = progress
    }

    private func finishScanSuccess(snapshot: Snapshot, volume: Volume, control: ScanControl) {
        guard activeScanControl === control else { return }
        activeScanControl = nil
        scanStatus = nil
        Task {
            await reloadLibrary(selecting: snapshot.id)
            self.startNextScanIfNeeded()
        }
    }

    private func finishScanFailure(error: Error, volume: Volume, control: ScanControl) {
        guard activeScanControl === control else { return }
        activeScanControl = nil
        scanStatus = nil
        if let dsError = error as? DiskShelfError, dsError == .cancelled {
            // Cancelled: keep previous snapshots.
        } else {
            report(error)
        }
        startNextScanIfNeeded()
    }

    // MARK: - Adding / editing volumes

    func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "Scan Folder"
        panel.message = "Choose a folder to catalog"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await addLocalFolder(url) }
    }

    func addLocalFolder(_ url: URL) async {
        let info = VolumeIdentity.localVolumeInfo(for: url)
        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let kind: VolumeKind = info.isRemovable ? .removable : .folder
        let volume = await resolveVolume(
            kind: kind,
            name: name,
            identityKey: info.identityKey,
            endpoint: url.path,
            username: nil
        )
        guard let volume else { return }
        await reloadLibrary(selecting: selectedSnapshotID)
        enqueueScan(volume)
    }

    func addMountedVolume(_ mounted: MountedVolumeInfo) async {
        await addLocalFolder(mounted.url)
    }

    func addSMBShare(host: String, share: String, username: String, password: String, name: String) async -> Bool {
        do {
            let target = try SMBTarget(host: host, share: share)
            let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? target.share : name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let volume = await resolveVolume(
                kind: .smb,
                name: displayName,
                identityKey: target.identityKey,
                endpoint: target.endpoint,
                username: username.isEmpty ? nil : username
            ) else { return false }
            try credentialStore.setPassword(password.isEmpty ? nil : password, forKey: DefaultContentHasher.key(for: volume))
            await reloadLibrary(selecting: selectedSnapshotID)
            enqueueScan(volume)
            return true
        } catch {
            report(error)
            return false
        }
    }

    func addFTPServer(scheme: String, host: String, port: Int, rootPath: String, username: String, password: String, name: String) async -> Bool {
        do {
            let config = FTPConfiguration(
                scheme: scheme,
                host: host,
                port: port,
                username: username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "anonymous" : username,
                password: password.isEmpty ? nil : password,
                rootPath: rootPath
            )
            guard !config.host.isEmpty else { throw DiskShelfError.invalidInput("Host cannot be empty") }
            let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : name.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind: VolumeKind = scheme.lowercased() == "ftps" ? .ftps : .ftp
            guard let volume = await resolveVolume(
                kind: kind,
                name: displayName,
                identityKey: config.identityKey,
                endpoint: config.endpoint,
                username: config.username
            ) else { return false }
            try credentialStore.setPassword(password.isEmpty ? nil : password, forKey: DefaultContentHasher.key(for: volume))
            await reloadLibrary(selecting: selectedSnapshotID)
            enqueueScan(volume)
            return true
        } catch {
            report(error)
            return false
        }
    }

    private func resolveVolume(
        kind: VolumeKind,
        name: String,
        identityKey: String,
        endpoint: String,
        username: String?
    ) async -> Volume? {
        do {
            let existingIdentity = try await store.volumes(identityKey: identityKey)
            if let first = existingIdentity.first {
                var updated = first
                updated.endpoint = endpoint
                updated.username = username
                updated.kind = kind
                updated.updatedAt = Date()
                try await store.updateVolume(updated)
                return updated
            }
            let sameName = (try await store.volumes()).first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if let sameName {
                let alert = NSAlert()
                alert.messageText = "A volume named “\(sameName.name)” already exists."
                alert.informativeText = "This source has a different identity. Do you want to reuse the existing volume (its snapshots and tags stay together) or create a new volume?"
                alert.addButton(withTitle: "Reuse Existing Volume")
                alert.addButton(withTitle: "Create New Volume")
                alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                if response == .alertFirstButtonReturn {
                    var updated = sameName
                    updated.identityKey = identityKey
                    updated.endpoint = endpoint
                    updated.username = username
                    updated.kind = kind
                    updated.updatedAt = Date()
                    try await store.updateVolume(updated)
                    return updated
                } else if response == .alertThirdButtonReturn {
                    return nil
                }
            }
            let volume = Volume(
                kind: kind,
                name: name,
                identityKey: identityKey,
                endpoint: endpoint,
                username: username
            )
            return try await store.insertVolume(volume)
        } catch {
            report(error)
            return nil
        }
    }

    func updateVolume(_ volume: Volume) async {
        var updated = volume
        updated.updatedAt = Date()
        do {
            try await store.updateVolume(updated)
            await reloadLibrary(selecting: selectedSnapshotID)
        } catch {
            report(error)
        }
    }

    func deleteSnapshot(_ snapshot: Snapshot) async {
        do {
            try await store.deleteSnapshot(id: snapshot.id)
            let fallback = snapshotsByVolume[snapshot.volumeID]?.first { $0.id != snapshot.id }?.id
            await reloadLibrary(selecting: fallback)
        } catch {
            report(error)
        }
    }

    func deletionImpact(for volume: Volume) -> VolumeDeletionImpact {
        let related = scheduledActions.filter {
            $0.sourceVolumeID == volume.id || $0.destinationVolumeID == volume.id
        }
        return VolumeDeletionImpact(actions: related)
    }

    func deleteVolume(_ volume: Volume) async {
        let impact = deletionImpact(for: volume)
        guard impact.canDelete else {
            alertMessage = "Cannot delete “\(volume.name)” while a scheduled action is running on it."
            return
        }
        do {
            try await store.deleteVolume(id: volume.id)
            try? credentialStore.deletePassword(forKey: DefaultContentHasher.key(for: volume))
            let remainingSnapshotID = volumes.first { $0.id != volume.id }.flatMap { snapshotsByVolume[$0.id]?.first?.id }
            await reloadLibrary(selecting: remainingSnapshotID)
        } catch {
            report(error)
        }
    }

    func clearScheduledActionHistory() async {
        do {
            _ = try await store.clearFinalScheduledActions()
            await reloadScheduledActions()
        } catch {
            report(error)
        }
    }

    func mountedVolumes() -> [MountedVolumeInfo] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeTotalCapacityKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        var result: [MountedVolumeInfo] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            if path == "/" { continue }
            guard path.hasPrefix("/Volumes/") else { continue }
            let values = try? url.resourceValues(forKeys: keys)
            let name = values?.volumeName ?? url.lastPathComponent
            let removable = (values?.volumeIsRemovable ?? false) || (values?.volumeIsEjectable ?? false)
            result.append(MountedVolumeInfo(
                name: name,
                url: url,
                capacityBytes: values?.volumeTotalCapacity.map { Int64($0) },
                isRemovable: removable
            ))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Duplicate Finder

    func startDuplicateFinder(scope: DuplicateScope) {
        duplicateTask?.cancel()
        duplicateReport = nil
        duplicateProgress = nil
        guard let snapshot = selectedSnapshot else {
            alertMessage = "Select a Snapshot first."
            return
        }
        let snapshotIDs: [Int64]
        switch scope {
        case .currentSnapshot:
            snapshotIDs = [snapshot.id]
        case .allVolumeSnapshots:
            snapshotIDs = (snapshotsByVolume[snapshot.volumeID] ?? [snapshot]).map(\.id)
        }
        isFindingDuplicates = true
        let store = self.store
        let hasher = DefaultContentHasher(credentialStore: credentialStore, smbMounter: mounter)
        let progressHandler: @Sendable (Int, Int) -> Void = { [weak self] processed, total in
            Task { @MainActor in
                guard let self, self.isFindingDuplicates else { return }
                self.duplicateProgress = DuplicateProgressInfo(processed: processed, total: total)
            }
        }
        duplicateTask = Task { [weak self] in
            do {
                let report = try await DuplicateFinder.find(
                    snapshotIDs: snapshotIDs,
                    store: store,
                    hasher: hasher,
                    progress: progressHandler,
                    isCancelled: { Task.isCancelled }
                )
                guard !Task.isCancelled else {
                    await MainActor.run { self?.isFindingDuplicates = false }
                    return
                }
                await MainActor.run {
                    self?.duplicateReport = report
                    self?.isFindingDuplicates = false
                }
            } catch {
                if let dsError = error as? DiskShelfError, dsError == .cancelled {
                    await MainActor.run { self?.isFindingDuplicates = false }
                } else {
                    await MainActor.run {
                        self?.isFindingDuplicates = false
                        self?.report(error)
                    }
                }
            }
        }
    }

    func cancelDuplicateFinder() {
        duplicateTask?.cancel()
        isFindingDuplicates = false
    }

    func clearDuplicateReport() {
        duplicateTask?.cancel()
        duplicateReport = nil
        duplicateProgress = nil
        isFindingDuplicates = false
    }

    func exportDuplicateReport(_ duplicateReport: DuplicateReport) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "DiskShelf-Duplicates.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(DuplicateFinder.csvString(report: duplicateReport).utf8).write(to: url, options: .atomic)
        } catch {
            self.report(error)
        }
    }

    // MARK: - Snapshot Diff

    func startDiff(base: Snapshot, candidate: Snapshot) {
        diffResult = nil
        isDiffing = true
        let store = self.store
        Task { [weak self] in
            do {
                let result = try await store.diff(baseSnapshotID: base.id, candidateSnapshotID: candidate.id)
                await MainActor.run {
                    self?.diffResult = result
                    self?.isDiffing = false
                }
            } catch {
                await MainActor.run {
                    self?.isDiffing = false
                    self?.report(error)
                }
            }
        }
    }

    func clearDiff() {
        diffResult = nil
        isDiffing = false
    }

    // MARK: - Scheduled Actions

    var pendingScheduledActionCount: Int {
        scheduledActions.filter { $0.status == .pending || $0.status == .conflict }.count
    }

    var pendingScheduledActions: [ScheduledAction] {
        scheduledActions.filter { $0.status == .pending || $0.status == .conflict }
    }

    var activeScheduledActions: [ScheduledAction] {
        scheduledActions.filter { !$0.isFinal }
    }

    var finalScheduledActions: [ScheduledAction] {
        scheduledActions.filter { $0.isFinal }.sorted { lhs, rhs in
            let lhsDate = lhs.completedAt ?? lhs.createdAt
            let rhsDate = rhs.completedAt ?? rhs.createdAt
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.id > rhs.id
        }
    }

    var readyPendingScheduledActions: [ScheduledAction] {
        pendingScheduledActions.filter { $0.status == .pending && canApproveScheduledAction($0) }
    }

    func supportsScheduledActions(_ volume: Volume) -> Bool {
        Self.supportsScheduledActions(volume.kind)
    }

    private static func supportsScheduledActions(_ kind: VolumeKind) -> Bool {
        kind == .folder || kind == .removable || kind == .smb || kind == .ftp || kind == .ftps
    }

    private static func supportsLocalRootResolution(_ kind: VolumeKind) -> Bool {
        kind == .folder || kind == .removable
    }

    private static func isFTPKind(_ kind: VolumeKind) -> Bool {
        kind == .ftp || kind == .ftps
    }

    func reloadScheduledActions() async {
        do {
            scheduledActions = try await store.scheduledActions()
            if !isRunningScheduledActionBatch {
                await refreshScheduledActionChecks()
            }
        } catch {
            report(error)
        }
    }

    private func reloadScheduledActionsLight() async {
        do {
            scheduledActions = try await store.scheduledActions()
        } catch {
            // Polling during a batch is best-effort; a final reload runs afterwards.
        }
    }

    func refreshScheduledActions() async {
        do {
            scheduledActions = try await store.scheduledActions()
        } catch {
            report(error)
            return
        }
        await refreshScheduledActionAvailability()
    }

    /// Checks all required local/removable/SMB Volumes referenced by pending/conflict actions off the main thread.
    func refreshScheduledActionAvailability() async {
        guard !isRunningScheduledActionBatch else { return }
        let checker = VolumeAvailabilityChecker(credentialStore: credentialStore, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentialStore, mounter: mounter)
        await cleanupStaleTemporaryPaths(checker: checker, factory: factory)
        let volumesToCheck = relevantScheduledActionVolumes()
        guard !volumesToCheck.isEmpty else {
            await refreshScheduledActionChecks()
            return
        }
        isCheckingScheduledActionSources = true
        for volume in volumesToCheck {
            volumeAvailability[volume.id] = .checking
        }
        let results = await checker.checkAll(volumesToCheck)
        var updated = volumeAvailability
        for (id, availability) in results {
            updated[id] = availability
        }
        volumeAvailability = updated
        isCheckingScheduledActionSources = false
        await refreshScheduledActionChecks()
    }

    private func relevantScheduledActionVolumes() -> [Volume] {
        var ids = Set<Int64>()
        for action in pendingScheduledActions {
            for id in requiredVolumeIDs(for: action) {
                ids.insert(id)
            }
        }
        return volumes.filter { ids.contains($0.id) && Self.supportsScheduledActions($0.kind) }
    }

    func requiredVolumeIDs(for action: ScheduledAction) -> [Int64] {
        var ids = [action.sourceVolumeID]
        if action.kind == .move, let destination = action.destinationVolumeID, destination != action.sourceVolumeID {
            ids.append(destination)
        }
        return ids
    }

    func areRequiredVolumesOnline(for action: ScheduledAction) -> Bool {
        let ids = requiredVolumeIDs(for: action)
        guard !ids.isEmpty else { return false }
        return ids.allSatisfy { volumeAvailability[$0] == .online }
    }

    func isScheduledActionDue(_ action: ScheduledAction, now: Date = Date()) -> Bool {
        guard let notBefore = action.notBefore else { return true }
        return now >= notBefore
    }

    func canApproveScheduledAction(_ action: ScheduledAction, overrideConflict: Bool = false, now: Date = Date()) -> Bool {
        guard isScheduledActionDue(action, now: now) else { return false }
        guard areRequiredVolumesOnline(for: action) else { return false }
        if overrideConflict {
            return action.status == .conflict
                && !missingScheduledActionIDs.contains(action.id)
                && !missingScheduledActionDestinationIDs.contains(action.id)
        }
        return action.status == .pending
    }

    func isScheduledActionDestinationMissing(_ action: ScheduledAction) -> Bool {
        missingScheduledActionDestinationIDs.contains(action.id)
    }

    /// Re-checks pending/conflict actions against live local/removable/SMB Volumes and availability.
    /// Metadata mismatches become Conflict; matching entries return to Pending; offline Volumes stay Pending.
    func refreshScheduledActionChecks() async {
        let checker = VolumeAvailabilityChecker(credentialStore: credentialStore, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentialStore, mounter: mounter)
        var localAvailability: [Int64: VolumeAvailability] = [:]
        var missingSource: Set<Int64> = []
        var missingDestination: Set<Int64> = []
        var changed: [ScheduledAction] = []

        func availability(for volume: Volume) -> VolumeAvailability {
            if let cached = localAvailability[volume.id] { return cached }
            let checked: VolumeAvailability
            if (volume.kind == .smb || Self.isFTPKind(volume.kind)),
               let existing = volumeAvailability[volume.id],
               existing != .checking {
                checked = existing
            } else {
                checked = checker.check(volume)
            }
            localAvailability[volume.id] = checked
            return checked
        }

        for action in scheduledActions where action.status == .pending || action.status == .conflict {
            guard let sourceVolume = volume(id: action.sourceVolumeID),
                  Self.supportsScheduledActions(sourceVolume.kind) else { continue }

            var destinationVolume: Volume?
            if action.kind == .move {
                let destinationID = action.destinationVolumeID ?? action.sourceVolumeID
                if destinationID == sourceVolume.id {
                    destinationVolume = sourceVolume
                } else if let candidate = volume(id: destinationID),
                          Self.supportsScheduledActions(candidate.kind) {
                    destinationVolume = candidate
                } else {
                    // Destination Volume kind support is added by later tickets.
                    continue
                }
            }

            var sourceAvailability = availability(for: sourceVolume)
            var destinationAvailability: VolumeAvailability?
            if action.kind == .move {
                destinationAvailability = destinationVolume.map { availability(for: $0) }
            }

            guard let normalizedSource = try? ScheduledActionRules.validateRelativePath(action.sourceRelativePath) else {
                missingSource.insert(action.id)
                var revised = action
                revised.status = .conflict
                revised.errorMessage = ScheduledActionRules.missingSourceMessage
                revised.completedAt = nil
                if revised != action {
                    do {
                        try await store.updateScheduledAction(revised)
                        changed.append(revised)
                    } catch {
                        report(error)
                    }
                }
                continue
            }

            let destinationPath = action.destinationRelativePath.flatMap { try? ScheduledActionRules.validateRelativePath($0) }
            var liveSource: BackendMetadata?
            var liveDestinationParent: BackendMetadata?

            if sourceAvailability == .online {
                do {
                    let sourceBackend = try factory.makeBackend(for: sourceVolume)
                    defer { sourceBackend.close() }
                    liveSource = try sourceBackend.metadata(at: normalizedSource)
                    if action.kind == .move,
                       let destinationVolume,
                       destinationVolume.id == sourceVolume.id,
                       destinationAvailability == .online,
                       let destinationPath {
                        let parent = ScheduledActionRules.parentFolder(of: destinationPath)
                        liveDestinationParent = try sourceBackend.metadata(at: parent)
                    }
                } catch {
                    sourceAvailability = .offline(reason: error.localizedDescription)
                    localAvailability[sourceVolume.id] = sourceAvailability
                }
            }

            if action.kind == .move,
               sourceAvailability == .online,
               destinationAvailability == .online,
               let destinationVolume,
               destinationVolume.id != sourceVolume.id,
               let destinationPath {
                do {
                    let destinationBackend = try factory.makeBackend(for: destinationVolume)
                    defer { destinationBackend.close() }
                    let parent = ScheduledActionRules.parentFolder(of: destinationPath)
                    liveDestinationParent = try destinationBackend.metadata(at: parent)
                } catch {
                    destinationAvailability = .offline(reason: error.localizedDescription)
                    localAvailability[destinationVolume.id] = destinationAvailability
                }
            }

            let evaluation = ScheduledActionEvaluator.evaluate(
                action: action,
                availability: sourceAvailability,
                live: liveSource,
                volumeKind: sourceVolume.kind,
                destinationAvailability: destinationAvailability,
                destinationParentLive: liveDestinationParent
            )
            if evaluation.isMissingSource {
                missingSource.insert(action.id)
            }
            if evaluation.isMissingDestinationParent {
                missingDestination.insert(action.id)
            }
            if evaluation.action != action {
                do {
                    try await store.updateScheduledAction(evaluation.action)
                    changed.append(evaluation.action)
                } catch {
                    report(error)
                }
            }
        }

        if !localAvailability.isEmpty {
            var merged = volumeAvailability
            for (id, availability) in localAvailability {
                merged[id] = availability
            }
            volumeAvailability = merged
        }
        missingScheduledActionIDs = missingSource
        missingScheduledActionDestinationIDs = missingDestination
        if !changed.isEmpty {
            do {
                scheduledActions = try await store.scheduledActions()
            } catch {
                report(error)
            }
        }
    }

    func showScheduledActions() {
        showingScheduledActions = true
        selectedEntryID = nil
        selectedEntry = nil
        selectedEntryVolumeID = nil
        selectedEntryTags = []
        noteDraft = ""
        Task { await refreshScheduledActions() }
    }

    func presentScheduleDelete(entry: Entry, volumeID: Int64) {
        guard let volume = volume(id: volumeID) else { return }
        guard !entry.relativePath.isEmpty else {
            alertMessage = "The Volume root cannot be scheduled for deletion."
            return
        }
        guard !entry.isTombstone else {
            alertMessage = "This entry was already deleted and cannot be scheduled again."
            return
        }
        guard supportsScheduledActions(volume) else {
            alertMessage = "Scheduled actions for \(volume.kind.displayName) Volumes are not available yet."
            return
        }
        sheet = .scheduleDelete(entry: entry, volumeID: volumeID)
    }

    func presentScheduleMove(entry: Entry, volumeID: Int64) {
        guard let volume = volume(id: volumeID) else { return }
        guard !entry.relativePath.isEmpty else {
            alertMessage = "The Volume root cannot be scheduled for a Move."
            return
        }
        guard !entry.isTombstone else {
            alertMessage = "This entry was already deleted and cannot be scheduled for a Move."
            return
        }
        guard supportsScheduledActions(volume) else {
            alertMessage = "Scheduled actions for \(volume.kind.displayName) Volumes are not available yet."
            return
        }
        sheet = .scheduleMove(entry: entry, volumeID: volumeID)
    }

    func folderOptionsForLatestSnapshot(volumeID: Int64) async -> [String] {
        guard let latest = snapshotsByVolume[volumeID]?.first else { return [] }
        do {
            let all = try await store.entries(snapshotID: latest.id, includeTombstones: false)
            return all
                .filter { $0.entryType == .folder && !$0.relativePath.isEmpty }
                .map(\.relativePath)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
            return []
        }
    }

    func scheduleMove(
        entry: Entry,
        sourceVolume: Volume,
        destinationVolume: Volume,
        destinationFolder: String,
        destinationFilename: String,
        notBefore: Date? = nil
    ) async -> Bool {
        guard !entry.relativePath.isEmpty else {
            alertMessage = "The Volume root cannot be scheduled for a Move."
            return false
        }
        guard !entry.isTombstone else {
            alertMessage = "This entry was already deleted and cannot be scheduled for a Move."
            return false
        }
        guard supportsScheduledActions(sourceVolume), supportsScheduledActions(destinationVolume) else {
            alertMessage = "Scheduled actions for this Volume kind are not available yet."
            return false
        }
        do {
            let destinationRelativePath = try ScheduledActionRules.destinationPath(
                folder: destinationFolder,
                filename: destinationFilename
            )
            if destinationVolume.id == sourceVolume.id {
                _ = try ScheduledActionRules.validateMove(
                    sourceRelativePath: entry.relativePath,
                    destinationRelativePath: destinationRelativePath
                )
            } else {
                _ = try ScheduledActionRules.validateRelativePath(entry.relativePath)
                if Self.supportsLocalRootResolution(sourceVolume.kind),
                   Self.supportsLocalRootResolution(destinationVolume.kind) {
                    try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
                        sourceEndpoint: sourceVolume.endpoint,
                        sourceRelativePath: entry.relativePath,
                        destinationEndpoint: destinationVolume.endpoint,
                        destinationRelativePath: destinationRelativePath
                    )
                } else if Self.isFTPKind(sourceVolume.kind), Self.isFTPKind(destinationVolume.kind) {
                    try ScheduledActionRules.validateFTPVolumeOverlap(
                        sourceEndpoint: sourceVolume.endpoint,
                        sourceRelativePath: entry.relativePath,
                        destinationEndpoint: destinationVolume.endpoint,
                        destinationRelativePath: destinationRelativePath
                    )
                }
            }
            let snapshotDate = findSnapshot(id: entry.snapshotID)?.scannedAt
            let action = ScheduledAction(
                kind: .move,
                sourceVolumeID: sourceVolume.id,
                sourceRelativePath: entry.relativePath,
                destinationVolumeID: destinationVolume.id,
                destinationRelativePath: destinationRelativePath,
                sourceSnapshotID: entry.snapshotID > 0 ? entry.snapshotID : nil,
                sourceSnapshotScannedAt: snapshotDate,
                fingerprint: ActionFingerprint(entry: entry),
                createdAt: Date(),
                notBefore: notBefore,
                status: .pending
            )
            _ = try await store.insertScheduledAction(action)
            await reloadScheduledActions()
            return true
        } catch {
            report(error)
            return false
        }
    }

    func scheduleDelete(entry: Entry, volume: Volume, notBefore: Date? = nil) async -> Bool {
        guard !entry.relativePath.isEmpty else {
            alertMessage = "The Volume root cannot be scheduled for deletion."
            return false
        }
        guard !entry.isTombstone else {
            alertMessage = "This entry was already deleted and cannot be scheduled again."
            return false
        }
        guard supportsScheduledActions(volume) else {
            alertMessage = "Scheduled actions for this Volume kind are not available yet."
            return false
        }
        let snapshotDate = findSnapshot(id: entry.snapshotID)?.scannedAt
        let action = ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: entry.relativePath,
            sourceSnapshotID: entry.snapshotID > 0 ? entry.snapshotID : nil,
            sourceSnapshotScannedAt: snapshotDate,
            fingerprint: ActionFingerprint(entry: entry),
            createdAt: Date(),
            notBefore: notBefore,
            status: .pending
        )
        do {
            _ = try await store.insertScheduledAction(action)
            await reloadScheduledActions()
            return true
        } catch {
            report(error)
            return false
        }
    }

    func cancelScheduledAction(_ action: ScheduledAction) async {
        do {
            _ = try await store.cancelScheduledAction(id: action.id, at: Date())
            if isRunningScheduledActionBatch {
                await reloadScheduledActionsLight()
            } else {
                await reloadScheduledActions()
            }
        } catch {
            report(error)
        }
    }

    func approveScheduledAction(_ action: ScheduledAction, overrideConflict: Bool = false) async {
        guard !scheduledActionInFlightIDs.contains(action.id), !isRunningScheduledActionBatch else { return }
        scheduledActionInFlightIDs.insert(action.id)
        defer { scheduledActionInFlightIDs.remove(action.id) }
        let checker = VolumeAvailabilityChecker(credentialStore: credentialStore, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentialStore, mounter: mounter)
        await cleanupStaleTemporaryPaths(checker: checker, factory: factory)
        do {
            let result = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                overrideConflict: overrideConflict,
                store: store,
                availabilityChecker: checker
            ) { volume in
                try factory.makeBackend(for: volume)
            }
            await reloadScheduledActions()
            if result.action.status == .failed {
                alertMessage = "Action failed: \(result.action.errorMessage ?? "Unknown error")"
            }
            for volumeID in result.affectedVolumeIDs {
                if let volume = volume(id: volumeID) {
                    enqueueScan(volume)
                } else if let fetched = try await store.volume(id: volumeID) {
                    enqueueScan(fetched)
                }
            }
        } catch {
            await reloadScheduledActions()
            report(error)
        }
    }

    func approveAllReadyScheduledActions() async {
        guard !isRunningScheduledActionBatch else { return }
        let checker = VolumeAvailabilityChecker(credentialStore: credentialStore, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentialStore, mounter: mounter)
        await cleanupStaleTemporaryPaths(checker: checker, factory: factory)
        isRunningScheduledActionBatch = true
        let store = self.store
        let pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.reloadScheduledActionsLight()
            }
        }
        let result = await ScheduledActionBatchExecutor.executeReady(
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }
        pollTask.cancel()
        isRunningScheduledActionBatch = false
        await reloadScheduledActions()

        var seen = Set<Int64>()
        for volumeID in result.affectedVolumeIDs where seen.insert(volumeID).inserted {
            if let volume = volume(id: volumeID) {
                enqueueScan(volume)
            } else if let fetched = try? await store.volume(id: volumeID) {
                enqueueScan(fetched)
            }
        }

        let failures = result.results.filter { $0.action.status == .failed }
        if let firstFailure = failures.first {
            if failures.count == 1 {
                alertMessage = "Action failed: \(firstFailure.action.errorMessage ?? "Unknown error")"
            } else {
                alertMessage = "\(failures.count) scheduled actions failed. First error: \(firstFailure.action.errorMessage ?? "Unknown error")"
            }
        } else if result.results.isEmpty, !result.skippedActionIDs.isEmpty {
            alertMessage = "No pending actions were ready to run. Offline, not-due, or conflicted actions were skipped."
        }
    }

    func isScheduledActionInFlight(_ action: ScheduledAction) -> Bool {
        scheduledActionInFlightIDs.contains(action.id)
    }

    func isScheduledActionSourceMissing(_ action: ScheduledAction) -> Bool {
        missingScheduledActionIDs.contains(action.id)
    }

    // MARK: - Export

    func exportCurrent(format: ExportFormat, subtreeOnly: Bool) async {
        guard let snapshot = selectedSnapshot else {
            alertMessage = "Select a Snapshot first."
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let volumeName = volume(id: snapshot.volumeID)?.name ?? "Snapshot"
        let subfileName = subtreeOnly && !currentPath.isEmpty ? "-" + currentPath.replacingOccurrences(of: "/", with: "-") : ""
        let filename = "\(volumeName)\(subfileName)-\(formatter.string(from: snapshot.scannedAt)).\(format.rawValue)"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let rootPath: String? = subtreeOnly && !currentPath.isEmpty ? currentPath : nil
            let allEntries = try await store.entries(snapshotID: snapshot.id, rootPath: rootPath, includeTombstones: true)
            let annotations = try await store.annotations(volumeID: snapshot.volumeID)
            try ExportService.write(entries: allEntries, annotations: annotations, format: format, rootPath: rootPath, to: url)
        } catch {
            report(error)
        }
    }

    // MARK: - Helpers

    func report(_ error: Error) {
        if let dsError = error as? DiskShelfError, dsError == .cancelled { return }
        alertMessage = error.localizedDescription
    }
}

import AppKit
import Foundation
import Observation
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications
import WeightroomCore

/// Main-actor store backing the library window: scan results, filters,
/// selection, and the removal workflow.
@MainActor
@Observable
final class LibraryStore {

    enum Phase: Equatable {
        case idle
        case scanning
        case loaded
    }

    // MARK: Scan state

    private(set) var records: [ModelRecord] = []
    private(set) var phase: Phase = .idle
    private(set) var lastScanDate: Date?
    private(set) var volumeFreeBytes: Int64?
    private(set) var xetOrphans: HFCacheSource.XetOrphanReport?
    private(set) var scanError: String?
    /// True when the visible records came from the on-disk cache, not a fresh scan.
    private(set) var showingCachedScan = false

    // MARK: Filters (bound to UI)

    var searchText = ""
    var sourceFilter: SourceKind?
    /// Filter by asset kind (LLM, LoRA, VAE, …); nil = all kinds.
    var assetKindFilter: AssetKind?
    /// Show only models that need attention: partial, broken, or empty.
    var onlyProblems = false
    /// Show only favorited models.
    var onlyFavorites = false
    /// Filter by a single tag; nil = no tag filter.
    var tagFilter: String?
    /// Show only models untouched for `staleDaysThreshold` or more.
    var onlyStale = false
    static let staleDaysThreshold = 90

    /// How the library list is presented.
    enum DisplayMode: String, CaseIterable, Identifiable {
        case table = "Table"
        case gallery = "Gallery"
        var id: String { rawValue }
    }
    var displayMode: DisplayMode = .table

    /// Active table header sort, shared by the table and gallery views.
    var sortOrder: [KeyPathComparator<ModelRecord>] = [
        KeyPathComparator(\ModelRecord.sizeMB, order: .reverse),
    ]

    /// Filtered + sorted rows — the single source of truth for both views.
    var sortedRecords: [ModelRecord] {
        filteredRecords.sorted(using: sortOrder)
    }

    /// How the library list is grouped.
    enum GroupMode: String, CaseIterable, Identifiable {
        case none = "None"
        case family = "Family"
        case source = "Source"
        var id: String { rawValue }
    }
    var groupBy: GroupMode = .none

    // MARK: User metadata (favorites / tags)

    private(set) var userMetadata = UserMetadata.load()

    func isFavorite(_ recordID: String) -> Bool {
        userMetadata.isFavorite(recordID)
    }

    func toggleFavorite(_ record: ModelRecord) {
        userMetadata.toggleFavorite(record.id)
        userMetadata.save()
    }

    /// Set the favorite state of several records at once (bulk context menu).
    func setFavorite(_ recordID: String, _ favorite: Bool) {
        if userMetadata.isFavorite(recordID) != favorite {
            userMetadata.toggleFavorite(recordID)
        }
    }

    /// Favorite or unfavorite every record in the current selection.
    func setFavoriteForSelection(_ favorite: Bool) {
        for id in selection { setFavorite(id, favorite) }
        userMetadata.save()
    }

    /// Apply a tag to every record in the current selection.
    func addTagToSelection(_ tag: String) {
        let trimmed = tag.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        for id in selection { userMetadata.addTag(trimmed, to: id) }
        userMetadata.save()
    }

    func tags(for recordID: String) -> [String] {
        userMetadata.tags(for: recordID)
    }

    func addTag(_ tag: String, to record: ModelRecord) {
        userMetadata.addTag(tag, to: record.id)
        userMetadata.save()
    }

    func removeTag(_ tag: String, from record: ModelRecord) {
        userMetadata.removeTag(tag, from: record.id)
        userMetadata.save()
    }

    var allTags: [String] { userMetadata.allTags }

    // MARK: Selection

    /// Multi-selection: ⌘-click and ⇧-click in the table build this set,
    /// and ⌘A selects every visible record.
    var selection: Set<ModelRecord.ID> = []

    func selectAll() {
        selection = Set(filteredRecords.map(\.id))
    }

    func clearSelection() {
        selection = []
    }

    // MARK: Removal workflow

    var removalPlan: RemovalPlan?
    var removalRecords: [ModelRecord] = []
    var removeUseTrash = false
    /// Drives the removal confirmation sheet.
    var wantsRemovalSheet = false
    /// Record to run, and whether the run sheet is presented.
    var runRecord: ModelRecord?
    var showRunSheet = false
    /// Record to quantize, and whether the quantize sheet is presented.
    var quantizeRecord: ModelRecord?
    var showQuantizeSheet = false
    /// Record to convert, and whether the convert sheet is presented.
    var convertRecord: ModelRecord?
    var showConvertSheet = false
    /// Record to run a workflow with, and whether the sheet is presented.
    var workflowRecord: ModelRecord?
    var showWorkflowSheet = false
    /// Record to HF-convert, and whether the sheet is presented.
    var hfConvertRecord: ModelRecord?
    var showHFConvertSheet = false
    /// Set while a removal is executing (blocks UI actions).
    private(set) var removing = false
    private(set) var lastReport: RemovalExecutor.Report?
    /// Large removals (> 20 GB) require a second confirmation.
    static let largeRemovalThreshold: Int64 = 20 * 1024 * 1024 * 1024
    var pendingLargeConfirmation = false

    // MARK: Derived

    var selectedRecord: ModelRecord? {
        guard !selection.isEmpty else { return nil }
        // Detail pane shows the first selected record in library order.
        return records.first { selection.contains($0.id) }
    }

    /// All selected records, in library order.
    var selectedRecords: [ModelRecord] {
        records.filter { selection.contains($0.id) }
    }

    /// Combined attributed size of the selection.
    var selectedBytes: Int64 {
        selectedRecords.reduce(0) { $0 + $1.totalBytes }
    }

    /// True when every currently-visible record is selected (⌘A state).
    var allVisibleSelected: Bool {
        let visible = filteredRecords
        return !visible.isEmpty && selection.isSuperset(of: Set(visible.map(\.id)))
    }

    var filteredRecords: [ModelRecord] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return records.filter { record in
            if let sourceFilter, record.source != sourceFilter { return false }
            if let assetKindFilter, record.assetKind != assetKindFilter { return false }
            if onlyProblems, record.status.isComplete { return false }
            if onlyFavorites, !userMetadata.isFavorite(record.id) { return false }
            if let tagFilter, !(userMetadata.tags(for: record.id).contains(tagFilter)) { return false }
            if onlyStale {
                guard let days = usageTracker.daysSinceLastUse(
                    recordID: record.id,
                    accessHint: record.lastAccessHint,
                    modified: record.modifiedAt
                ), days >= Self.staleDaysThreshold else { return false }
            }
            if !query.isEmpty {
                let haystack = [
                    record.displayName,
                    record.publisher ?? "",
                    record.format.label,
                    record.assetKind.label,
                    record.quant?.label ?? "",
                    record.architecture ?? "",
                    record.paramLabel ?? "",
                    userMetadata.tags(for: record.id).joined(separator: " "),
                ].joined(separator: " ").lowercased()
                if !haystack.contains(query) { return false }
            }
            return true
        }
    }

    /// Records grouped for the grouped view: (group title, records).
    var groupedRecords: [(title: String, records: [ModelRecord])] {
        let filtered = filteredRecords
        switch groupBy {
        case .none:
            return [(title: "", records: filtered)]
        case .family:
            let groups = Dictionary(grouping: filtered, by: { $0.familyKey })
            return groups.keys.sorted().map { key in
                (title: key, records: groups[key]!.sorted { $0.totalBytes > $1.totalBytes })
            }
        case .source:
            let groups = Dictionary(grouping: filtered, by: { $0.source })
            return groups.keys.sorted().map { source in
                (title: source.label, records: groups[source]!.sorted { $0.totalBytes > $1.totalBytes })
            }
        }
    }

    var totalAttributedBytes: Int64 { records.reduce(0) { $0 + $1.totalBytes } }
    var totalExclusiveBytes: Int64 { records.reduce(0) { $0 + $1.exclusiveBytes } }

    var problemRecords: [ModelRecord] {
        records.filter { !$0.status.isComplete }
    }

    var problemBytes: Int64 {
        problemRecords.reduce(0) { $0 + $1.exclusiveBytes }
    }

    /// Records sorted largest-first, for the menu bar widget.
    var largestRecords: [ModelRecord] {
        records.sorted { $0.totalBytes > $1.totalBytes }.prefix(5).map { $0 }
    }

    /// Top 10 largest records, for the dashboard.
    var topRecords: [ModelRecord] {
        records.sorted { $0.totalBytes > $1.totalBytes }.prefix(10).map { $0 }
    }

    // MARK: Dashboard analytics

    var showDashboard = true

    struct HealthCounts {
        var complete = 0
        var partial = 0
        var broken = 0
        var empty = 0
    }

    var healthCounts: HealthCounts {
        var counts = HealthCounts()
        for record in records {
            switch record.status {
            case .complete: counts.complete += 1
            case .partial: counts.partial += 1
            case .broken: counts.broken += 1
            case .empty: counts.empty += 1
            }
        }
        return counts
    }

    /// Exclusive bytes per source (what each source really costs on disk).
    var exclusiveBySource: [(source: SourceKind, bytes: Int64)] {
        SourceKind.allCases.map { source in
            (source, records.filter { $0.source == source }.reduce(0) { $0 + $1.exclusiveBytes })
        }
    }

    /// Space the user could immediately reclaim: problem models + Xet orphans.
    var reclaimableBytes: Int64 {
        problemBytes + (xetOrphans?.totalBytes ?? 0)
    }

    // MARK: Analytics

    /// Scan timeline for the dashboard sparkline.
    private(set) var scanHistory = ScanHistory.load()
    /// In-use sightings feeding "last used" and stale detection.
    private(set) var usageTracker = UsageTracker.load()

    /// Smart advice: duplicates within a family and long-unused models.
    var recommendations: [Recommendations.Item] {
        Recommendations.analyze(records: records, usage: usageTracker,
                                staleDays: Self.staleDaysThreshold)
    }

    // MARK: Hardware fitness

    /// Machine memory profile (sampled at launch).
    let hardwareProfile = HardwareProfile.current()

    /// Complete models ranked by whether they fit this Mac's memory.
    var modelFitness: [ModelFitness] {
        HardwareAdvisor.assess(records: records, profile: hardwareProfile)
    }

    func fitness(for recordID: String) -> ModelFitness? {
        modelFitness.first { $0.recordID == recordID }
    }

    func retireRecord(_ id: String) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        beginRemoval(of: record)
    }

    // MARK: Scanning

    func loadCacheIfAvailable() {
        guard records.isEmpty, let payload = ScanCache.load() else { return }
        records = payload.records
        volumeFreeBytes = payload.volumeFreeBytes
        lastScanDate = payload.savedAt
        showingCachedScan = true
        phase = .loaded
    }

    func rescan() async {
        phase = .scanning
        scanError = nil
        DiagnosticsLog.shared.record("scan", "Scan started")

        async let ollamaTask = OllamaSource().scan()
        async let hfTask = HFCacheSource().scan()
        let folders = FolderSourceRegistry.load().entries.map(\.path)

        var fresh: [ModelRecord] = []
        var errors: [String] = []

        do {
            fresh += try await ollamaTask
        } catch {
            errors.append("Ollama: \(error.localizedDescription)")
        }
        do {
            let hfSource = HFCacheSource()
            let hfRecords = try await hfTask
            fresh += hfRecords
            let referenced = Set(hfRecords.flatMap { $0.files.map { $0.path.path } })
            xetOrphans = HFCacheSource.xetOrphans(hubRoot: hfSource.hubRoot, referencedPaths: referenced)
        } catch {
            errors.append("Hugging Face: \(error.localizedDescription)")
        }
        for folder in folders {
            do {
                fresh += try FolderSource.scan(folder: folder)
            } catch {
                errors.append("\(folder.lastPathComponent): \(error.localizedDescription)")
            }
        }

        records = fresh
        userMetadata.prune(validIDs: Set(fresh.map(\.id)))
        usageTracker.prune(validIDs: Set(fresh.map(\.id)))
        volumeFreeBytes = DiskUsage.volumeFreeBytes(for: ModelPaths.home)
        lastScanDate = Date()
        showingCachedScan = false
        phase = .loaded
        scanError = errors.isEmpty ? nil : errors.joined(separator: "\n")

        ScanCache.save(ScanCache.Payload(
            version: 1,
            savedAt: Date(),
            records: fresh,
            volumeFreeBytes: volumeFreeBytes
        ))

        // Timeline point for the storage sparkline.
        scanHistory.append(ScanHistory.Entry(
            date: Date(),
            exclusiveBytes: fresh.reduce(0) { $0 + $1.exclusiveBytes },
            volumeFreeBytes: volumeFreeBytes,
            recordCount: fresh.count
        ))

        DiagnosticsLog.shared.record("scan", "Scan finished: \(fresh.count) models, \(SizeFormat.string(fresh.reduce(0) { $0 + $1.exclusiveBytes })) exclusive, \(errors.count) errors")

        // Quota / free-space notifications.
        checkQuotaAlerts()

        // Kick off an in-use check shortly after the scan lands.
        Task { [weak self] in
            await self?.refreshUsage()
        }
    }

    // MARK: In-use detection

    private(set) var usageReport = UsageReport()

    func refreshUsage() async {
        let report = await InUseDetector.check(records: records)
        usageReport = report
        // Record in-use sightings so "last used" survives across launches.
        let inUseIDs = records.filter { report.isInUse($0.id) }.map(\.id)
        if !inUseIDs.isEmpty {
            usageTracker.markSeen(inUseIDs)
        }
    }

    func isRecordInUse(_ record: ModelRecord) -> Bool {
        usageReport.isInUse(record.id)
    }

    // MARK: Folder sources

    private(set) var folderSources: [URL] = FolderSourceRegistry.load().entries.map(\.path)

    func addFolderSource(url: URL) async {
        var registry = FolderSourceRegistry.load()
        registry.add(path: url)
        folderSources = registry.entries.map(\.path)
        await rescan()
    }

    func removeFolderSource(url: URL) async {
        var registry = FolderSourceRegistry.load()
        registry.remove(path: url)
        folderSources = registry.entries.map(\.path)
        await rescan()
    }

    // MARK: Removal

    func beginRemoval(of record: ModelRecord) {
        removalRecords = [record]
        removalPlan = RemovalPlanner.plan(record: record, allRecords: records)
        pendingLargeConfirmation = false
        wantsRemovalSheet = true
    }

    func beginCleanup(of recordsToRemove: [ModelRecord]) {
        removalRecords = recordsToRemove
        // allRecords is the full library so files shared with records that
        // are NOT being removed are kept (same protection as beginRemoval).
        removalPlan = RemovalPlanner.plan(recordsToRemove: recordsToRemove, allRecords: records)
        pendingLargeConfirmation = false
        wantsRemovalSheet = true
    }

    func cancelRemoval() {
        removalPlan = nil
        removalRecords = []
        pendingLargeConfirmation = false
        wantsRemovalSheet = false
    }

    /// Returns true when a second confirmation is still required.
    func confirmRemoval() -> Bool {
        guard let plan = removalPlan else { return false }
        if plan.bytesFreed > Self.largeRemovalThreshold, !pendingLargeConfirmation {
            pendingLargeConfirmation = true
            return false // caller should show the big-removal alert
        }
        return true
    }

    func executeRemoval() async {
        guard let plan = removalPlan, !removing else { return }
        removing = true
        let useTrash = removeUseTrash
        let removedIDs = Set(removalRecords.map(\.id))
        DiagnosticsLog.shared.record("removal", "Removal started: \(removalRecords.count) models, \(plan.deletePaths.count) paths, \(SizeFormat.string(plan.bytesFreed)), useTrash=\(useTrash)")
        let report = await RemovalExecutor.execute(plan: plan, useTrash: useTrash)
        DiagnosticsLog.shared.record("removal", "Removal finished: \(report.deletedPaths.count) deleted, \(report.failed.count) failed, \(SizeFormat.string(report.bytesFreed)) reclaimed")
        lastReport = report
        removing = false
        cancelRemoval()
        // Reflect the removal immediately, then refresh from disk.
        records.removeAll { removedIDs.contains($0.id) }
        selection.subtract(removedIDs)
        await rescan()
    }

    /// Delete orphaned files in the shared Xet CAS store.
    func cleanXetOrphans() async {
        guard let orphans = xetOrphans, !orphans.paths.isEmpty else { return }
        let plan = RemovalPlan(deletePaths: orphans.paths, bytesFreed: orphans.totalBytes)
        _ = await RemovalExecutor.execute(plan: plan, useTrash: false)
        await rescan()
    }

    // MARK: Downloads

    var downloadTasks: [DownloadTaskState] = []
    var showAddModelSheet = false
    var ollamaDaemonUp = false
    private var downloadPollTask: Task<Void, Never>?

    func refreshDownloadState() async {
        downloadTasks = await DownloadManager.shared.snapshot()
    }

    /// Polls the download manager while anything is queued/running; rescans
    /// the library once the last task finishes.
    func pollDownloads() {
        guard downloadPollTask == nil else { return }
        downloadPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let snapshot = await DownloadManager.shared.snapshot()
                let hadActive = self.downloadTasks.contains { $0.isActive }
                self.downloadTasks = snapshot
                if snapshot.contains(where: { $0.isActive }) {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                } else {
                    if hadActive {
                        await self.rescan() // a download just landed on disk
                    }
                    self.downloadPollTask = nil
                    return
                }
            }
        }
    }

    func addOllamaModel(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        await DownloadManager.shared.enqueueOllamaPull(name: trimmed)
        await refreshDownloadState()
        pollDownloads()
    }

    // MARK: Ferry transfers (SD / external drives)

    /// Volumes currently eligible as transfer targets.
    var externalVolumes: [ExternalVolume] = []
    /// Live ferry task states (polled while active).
    var transferTasks: [TransferTaskState] = []
    private var transferPollTask: Task<Void, Never>?

    /// Rescans mounted volumes; cancels tasks whose volume vanished.
    func refreshVolumes() {
        externalVolumes = ExternalVolumes.scan()
        let present = Set(externalVolumes.map(\.id))
        for task in transferTasks where task.isActive && !present.contains(task.id) {
            TransferEngine.shared.cancel(task.id)
        }
    }

    func refreshTransferState() {
        transferTasks = TransferEngine.shared.snapshot()
    }

    /// Polls the engine while anything is queued/running (mirrors
    /// `pollDownloads`; no rescan needed — ferrying doesn't touch the library).
    func pollTransfers() {
        guard transferPollTask == nil else { return }
        transferPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let snapshot = TransferEngine.shared.snapshot()
                self.transferTasks = snapshot
                if snapshot.contains(where: { $0.isActive }) {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                } else {
                    self.transferPollTask = nil
                    return
                }
            }
        }
    }

    /// Plans + enqueues a ferry for the given records. Returns the plan's
    /// volume id on success, nil when nothing was transferable.
    @discardableResult
    func ferry(_ records: [ModelRecord], to volume: ExternalVolume) -> String? {
        guard let plan = TransferPlanner.plan(records: records, volume: volume) else {
            return nil
        }
        do {
            try TransferEngine.shared.enqueue(plan)
        } catch {
            // Gate failures (space/already-running) surface via the task list
            // on next refresh; nothing to do here.
        }
        refreshTransferState()
        pollTransfers()
        return plan.volume.id
    }

    func cancelTransfer(_ id: String) {
        TransferEngine.shared.cancel(id)
        refreshTransferState()
    }

    func dismissTransfer(_ id: String) {
        TransferEngine.shared.dismiss(id)
        refreshTransferState()
    }

    /// Ferry sheet presentation state.
    var showFerrySheet = false
    /// Model ids queued for the next ferry (set by the context menu, extended
    /// by dropping gallery cards onto the open sheet).
    var ferryRecordIDs: Set<String> = []

    func openFerry(for ids: Set<ModelRecord.ID>) {
        ferryRecordIDs = ids
        showFerrySheet = true
        refreshVolumes()
        refreshTransferState()
    }

    func addFerryRecord(_ id: String) {
        guard records.contains(where: { $0.id == id }) else { return }
        ferryRecordIDs.insert(id)
    }

    func addHFModel(repo: String, files: [String]? = nil) async {
        let trimmed = repo.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        await DownloadManager.shared.enqueueHFDownload(repo: trimmed, files: files)
        await refreshDownloadState()
        pollDownloads()
    }

    func cancelDownload(id: String) async {
        await DownloadManager.shared.cancel(id)
        await refreshDownloadState()
    }

    func clearFinishedDownloads() async {
        // The manager keeps history; simply hide finished entries from the UI
        // by pruning the store copy (manager snapshot still authoritative for
        // active work).
        downloadTasks = downloadTasks.filter { $0.isActive }
    }

    func checkOllamaDaemon() async {
        ollamaDaemonUp = await DownloadManager.ollamaDaemonReachable()
    }

    // MARK: Quota alerts

    private enum QuotaKeys {
        static let enabled = "quota.alertsEnabled"
        static let maxModelsGB = "quota.maxModelsGB"
        static let minFreeGB = "quota.minFreeGB"
    }

    private enum MLXServerKeys {
        static let baseURL = "mlxServer.baseURL"
    }

    /// Base URL of the local OpenAI-compatible MLX server used to run
    /// `.mlx` records. Defaults to 127.0.0.1:8000.
    var mlxServerBaseURL: String {
        get {
            let stored = UserDefaults.standard.string(forKey: MLXServerKeys.baseURL)
            return stored?.isEmpty == false ? stored! : "http://127.0.0.1:8000"
        }
        set { UserDefaults.standard.set(newValue, forKey: MLXServerKeys.baseURL) }
    }

    /// Master switch; turning it on requests notification permission.
    var quotaAlertsEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: QuotaKeys.enabled) }
        set {
            UserDefaults.standard.set(newValue, forKey: QuotaKeys.enabled)
            if newValue {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
            }
        }
    }

    var quotaMaxModelsGB: Double {
        get {
            let value = UserDefaults.standard.double(forKey: QuotaKeys.maxModelsGB)
            return value > 0 ? value : 500
        }
        set { UserDefaults.standard.set(newValue, forKey: QuotaKeys.maxModelsGB) }
    }

    var quotaMinFreeGB: Double {
        get {
            let value = UserDefaults.standard.double(forKey: QuotaKeys.minFreeGB)
            return value > 0 ? value : 100
        }
        set { UserDefaults.standard.set(newValue, forKey: QuotaKeys.minFreeGB) }
    }

    /// Post notifications when the library exceeds the size quota or the
    /// volume free space drops under the floor. Called after every scan.
    private func checkQuotaAlerts() {
        guard quotaAlertsEnabled else { return }
        let center = UNUserNotificationCenter.current()
        var requests: [UNNotificationRequest] = []

        let attributedGB = Double(totalAttributedBytes) / 1_000_000_000
        if attributedGB > quotaMaxModelsGB {
            let content = UNMutableNotificationContent()
            content.title = "Weightroom: storage quota exceeded"
            content.body = "Models use \(String(format: "%.0f", attributedGB)) GB — above your \(String(format: "%.0f", quotaMaxModelsGB)) GB limit."
            requests.append(UNNotificationRequest(identifier: "quota.models", content: content, trigger: nil))
        } else {
            center.removePendingNotificationRequests(withIdentifiers: ["quota.models"])
        }

        if let free = volumeFreeBytes {
            let freeGB = Double(free) / 1_000_000_000
            if freeGB < quotaMinFreeGB {
                let content = UNMutableNotificationContent()
                content.title = "Weightroom: low disk space"
                content.body = "Only \(String(format: "%.0f", freeGB)) GB free — below your \(String(format: "%.0f", quotaMinFreeGB)) GB floor."
                requests.append(UNNotificationRequest(identifier: "quota.free", content: content, trigger: nil))
            } else {
                center.removePendingNotificationRequests(withIdentifiers: ["quota.free"])
            }
        }

        for request in requests {
            center.add(request)
            DiagnosticsLog.shared.record("quota", "Alert fired: \(request.identifier)")
        }
    }

    // MARK: Store discovery

    private(set) var discoveredStores: [ModelStoreDiscovery.Candidate] = []
    private(set) var discoveringStores = false
    var showDiscoverSheet = false

    /// Sweep the home directory and /Users/Shared for weight-file stores.
    func discoverStores() async {
        guard !discoveringStores else { return }
        discoveringStores = true
        let covered = folderSources
        let candidates = await Task.detached(priority: .userInitiated) {
            ModelStoreDiscovery.candidates(
                roots: [ModelPaths.home, URL(fileURLWithPath: "/Users/Shared")],
                excluding: covered
            )
        }.value
        discoveredStores = candidates
        discoveringStores = false
    }

    func dismissDiscoveredStore(_ candidate: ModelStoreDiscovery.Candidate) {
        discoveredStores.removeAll { $0.id == candidate.id }
    }

    // MARK: Duplicates

    private(set) var duplicateGroups: [DuplicatesFinder.Group] = []
    private(set) var findingDuplicates = false
    private(set) var duplicateHashProgress: (done: Int, total: Int)?
    var showDuplicatesSheet = false
    /// Paths of duplicate instances the user marked for removal.
    private(set) var duplicateSelection: Set<String> = []

    /// Hashes same-size candidates across the library. Runs off the main
    /// actor; the sheet shows progress.
    func findDuplicates() async {
        guard !findingDuplicates else { return }
        findingDuplicates = true
        duplicateSelection = []
        duplicateHashProgress = nil
        let library = records
        let groups = await DuplicatesFinder.findDuplicates(in: library) { done, total in
            Task { @MainActor in
                self.duplicateHashProgress = (done, total)
            }
        }
        duplicateGroups = groups
        findingDuplicates = false
    }

    func toggleDuplicateSelection(_ instance: DuplicatesFinder.Instance) {
        if duplicateSelection.contains(instance.path.path) {
            duplicateSelection.remove(instance.path.path)
        } else {
            duplicateSelection.insert(instance.path.path)
        }
    }

    /// A duplicate instance can only be removed directly when its owning
    /// record consists of exactly that one file — deleting a multi-file
    /// record would take more than the user selected.
    func removableRecord(for instance: DuplicatesFinder.Instance) -> ModelRecord? {
        guard let record = records.first(where: { $0.id == instance.recordID }),
              record.files.count == 1,
              record.files.first?.path.path == instance.path.path
        else { return nil }
        return record
    }

    var selectedDuplicateRecords: [ModelRecord] {
        duplicateGroups.flatMap(\.instances)
            .filter { duplicateSelection.contains($0.path.path) }
            .compactMap { removableRecord(for: $0) }
    }

    /// Hands the selected duplicates to the standard removal flow (trash
    /// toggle, in-use warning, large-removal confirmation, rescan).
    func removeSelectedDuplicates() {
        let targets = selectedDuplicateRecords
        guard !targets.isEmpty else { return }
        removalRecords = targets
        removalPlan = RemovalPlanner.plan(recordsToRemove: targets, allRecords: records)
        pendingLargeConfirmation = false
        showDuplicatesSheet = false
        wantsRemovalSheet = true
    }

    // MARK: Doctor

    private(set) var doctorFindings: [DoctorFinding] = []
    private(set) var modelAdvice: [ModelParameters.Advice] = []
    private(set) var runningDoctor = false
    var showDoctorSheet = false

    /// Runs the system health checks and per-model parameter advice. IO
    /// happens here; the checks themselves are pure core functions.
    func runDoctor() async {
        guard !runningDoctor else { return }
        runningDoctor = true
        defer { runningDoctor = false }

        // Refresh free space — a cached scan may be stale. Quota settings
        // use decimal GB, matching the quota alerts.
        let free = DiskUsage.volumeFreeBytes(for: ModelPaths.home)
        volumeFreeBytes = free
        let decimalGB = 1_000_000_000.0

        let daemonUp = await DownloadManager.ollamaDaemonReachable()
        ollamaDaemonUp = daemonUp
        let hfCLI = DownloadManager.findHFCLI()

        doctorFindings = Doctor.runChecks(
            ollamaDaemonUp: daemonUp,
            hfCLIPath: hfCLI,
            volumeFreeBytes: free,
            quotaMinFreeBytes: quotaMinFreeGB > 0 ? Int64(quotaMinFreeGB * decimalGB) : nil,
            quotaMaxModelsBytes: quotaMaxModelsGB > 0 ? Int64(quotaMaxModelsGB * decimalGB) : nil,
            attributedLibraryBytes: totalAttributedBytes,
            records: records,
            xetOrphanFiles: xetOrphans?.fileCount ?? 0,
            xetOrphanBytes: xetOrphans?.totalBytes ?? 0
        )

        let library = records
        let profile = HardwareProfile.current()
        modelAdvice = await Task.detached(priority: .userInitiated) {
            ModelParameters.advise(records: library, profile: profile)
        }.value
    }

    // MARK: Quick switcher (⌘K)

    var showQuickSwitcher = false

    /// Fuzzy(ish) search over the library for the ⌘K switcher.
    func quickSwitcherResults(query: String) -> [ModelRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespaces).lowercased()
        let pool = records.isEmpty ? filteredRecords : records
        guard !trimmed.isEmpty else {
            return Array(pool.sorted { $0.totalBytes > $1.totalBytes }.prefix(12))
        }
        return pool.filter { record in
            (record.displayName + " " + (record.publisher ?? "")).lowercased().contains(trimmed)
        } .prefix(12)
        .map { $0 }
    }

    func jumpTo(_ record: ModelRecord) {
        selection = [record.id]
        showDashboard = false
        showQuickSwitcher = false
    }

    // MARK: Share report

    /// Save a self-contained HTML inventory and open it (share via AirDrop,
    /// Mail, etc. from the browser preview).
    @MainActor
    func shareReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true
        let stamp = DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "Weightroom-Report-\(stamp).html"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let html = LibraryReport.html(records: records)
        try? html.data(using: .utf8)?.write(to: url)
        NSWorkspace.shared.open(url)
    }

    // MARK: Bulk downloads

    /// Queue many models at once. One entry per line; a line containing "/"
    /// is treated as a Hugging Face repo, anything else as an Ollama tag.
    func addBulkDownloads(text: String) async {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines {
            if line.contains("/") {
                await DownloadManager.shared.enqueueHFDownload(repo: line)
            } else {
                await DownloadManager.shared.enqueueOllamaPull(name: line)
            }
        }
        await refreshDownloadState()
        pollDownloads()
    }

    // MARK: Export

    enum ExportFormat { case csv, json }

    /// Save the library to a user-chosen CSV or JSON file.
    @MainActor
    func exportLibrary(format: ExportFormat) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        switch format {
        case .csv:
            panel.allowedContentTypes = [.commaSeparatedText]
            panel.nameFieldStringValue = "Weightroom-Library.csv"
        case .json:
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "Weightroom-Library.json"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        switch format {
        case .csv:
            try? csvData().write(to: url)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(records) {
                try? data.write(to: url)
            }
        }
    }

    private func csvData() -> Data {
        func escape(_ field: String) -> String {
            if field.contains(",") || field.contains("\"") || field.contains("\n") {
                return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return field
        }
        var lines = ["name,source,format,quant,status,total_bytes,exclusive_bytes,files,modified,path"]
        for record in records {
            let modified = record.modifiedAt.map { ISO8601DateFormatter().string(from: $0) } ?? ""
            lines.append([
                escape(record.displayName),
                escape(record.source.label),
                escape(record.format.label),
                escape(record.quant?.label ?? ""),
                escape(statusLabel(record.status)),
                String(record.totalBytes),
                String(record.exclusiveBytes),
                String(record.files.count),
                modified,
                escape(record.rootPath.path),
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n").data(using: .utf8) ?? Data()
    }

    private func statusLabel(_ status: ModelStatus) -> String {
        switch status {
        case .complete: return "complete"
        case .partial: return "partial"
        case .broken: return "broken"
        case .empty: return "empty"
        }
    }

    // MARK: Auto-rescan (FSEvents)

    /// Called when watched source directories change on disk. Skips while a
    /// scan or download is already running to avoid thrash.
    func autoRescan() async {
        guard phase != .scanning else { return }
        guard !downloadTasks.contains(where: { $0.isActive }) else { return }
        await rescan()
    }

    // MARK: Settings

    private(set) var launchAtLoginError: String?

    var launchAtLoginEnabled: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    if SMAppService.mainApp.status != .enabled {
                        try SMAppService.mainApp.register()
                    }
                } else {
                    if SMAppService.mainApp.status == .enabled {
                        try SMAppService.mainApp.unregister()
                    }
                }
                launchAtLoginError = nil
            } catch {
                launchAtLoginError = error.localizedDescription
            }
        }
    }
}

// MARK: - Sort helpers for the Table (app-side, keeps core lean)

extension ModelRecord {
    var statusRank: Int {
        switch status {
        case .complete: return 0
        case .empty: return 1
        case .partial: return 2
        case .broken: return 3
        }
    }

    var modifiedSortDate: Date { modifiedAt ?? .distantPast }
    var quantSortLabel: String { quant?.label ?? "" }
    var sizeMB: Double { Double(totalBytes) / 1_000_000 }
}
import SwiftUI
import AppKit
import WeightroomCore

// MARK: - Formatting helpers

// `SizeFormat` comes from WeightroomCore (shared with LibraryReport).

// MARK: - Simple flow layout for tag chips

struct TagFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Root

struct ContentView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        @Bindable var store = store

        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } content: {
            Group {
                if store.showDashboard {
                    DashboardView()
                } else {
                    LibraryTableView()
                }
            }
            .navigationSplitViewColumnWidth(min: 440, ideal: 600)
        } detail: {
            DetailView()
                .navigationSplitViewColumnWidth(min: 280, ideal: 320)
        }
        .navigationTitle("Weightroom")
        .navigationSubtitle(subtitleText)
        .toolbar {
            if !store.showDashboard {
                ToolbarItem(placement: .navigation) {
                    Picker("Group", selection: $store.groupBy) {
                        ForEach(LibraryStore.GroupMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 130)
                    .help("Group the library by family or source")
                }
                ToolbarItem(placement: .navigation) {
                    Picker("View", selection: $store.displayMode) {
                        ForEach(LibraryStore.DisplayMode.allCases) { mode in
                            Label(mode.rawValue, systemImage: mode == .table ? "tablecells" : "square.grid.2x2")
                                .tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                    .help("Switch between table and card gallery")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    store.showAddModelSheet = true
                    Task {
                        await store.checkOllamaDaemon()
                        await store.refreshDownloadState()
                        store.pollDownloads()
                    }
                } label: {
                    Label("Add Model", systemImage: "plus")
                }
                .help("Download a new model from Ollama or Hugging Face")

                Button {
                    Task { await store.rescan() }
                } label: {
                    if store.phase == .scanning {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(store.phase == .scanning)
                .keyboardShortcut("r", modifiers: .command)
                .help("Rescan all model sources")

                Button {
                    store.showDuplicatesSheet = true
                } label: {
                    Label("Duplicates", systemImage: "doc.on.doc")
                }
                .disabled(store.records.isEmpty)
                .help("Find byte-identical duplicate files across the library")

                Button {
                    store.showDoctorSheet = true
                } label: {
                    Label("Doctor", systemImage: "stethoscope")
                }
                .help("System health checks and model run parameters")

                Menu {
                    Button("Export as CSV…") { store.exportLibrary(format: .csv) }
                    Button("Export as JSON…") { store.exportLibrary(format: .json) }
                    Divider()
                    Button("Share Report (HTML)…") { store.shareReport() }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export the model library or share an HTML report")
                .disabled(store.records.isEmpty)
            }
        }
        .preferredColorScheme(.dark)
        // ⌘K quick switcher (hidden key handler + overlay).
        .background {
            Button("Quick Switcher") { store.showQuickSwitcher = true }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
        }
        .overlay {
            if store.showQuickSwitcher {
                QuickSwitcher()
            }
        }
        .sheet(isPresented: $store.showAddModelSheet) {
            AddModelSheet()
        }
        .sheet(isPresented: $store.showDiscoverSheet) {
            DiscoverStoresSheet()
        }
        .sheet(isPresented: $store.showDuplicatesSheet) {
            DuplicatesSheet()
        }
        .sheet(isPresented: $store.showDoctorSheet) {
            DoctorSheet()
        }
        .sheet(isPresented: $store.showRunSheet) {
            if let record = store.runRecord {
                RunSheet(record: record)
            }
        }
        .sheet(isPresented: $store.showQuantizeSheet) {
            if let record = store.quantizeRecord {
                QuantizeSheet(record: record)
            }
        }
        .sheet(isPresented: $store.showConvertSheet) {
            if let record = store.convertRecord {
                ConvertSheet(record: record)
            }
        }
        .sheet(isPresented: $store.showWorkflowSheet) {
            if let record = store.workflowRecord {
                WorkflowSheet(record: record)
            }
        }
        .sheet(isPresented: $store.showHFConvertSheet) {
            if let record = store.hfConvertRecord {
                HFConvertSheet(record: record)
            }
        }
        .sheet(isPresented: $store.wantsRemovalSheet) {
            RemovalSheet()
        }
        .sheet(isPresented: $store.showFerrySheet) {
            DriveFerryView()
        }
        .task {
            store.loadCacheIfAvailable()
            await store.rescan()
        }
        .onReceive(NotificationCenter.default.publisher(for: .weightroomSourcesChanged)) { _ in
            Task { await store.autoRescan() }
        }
    }

    private var subtitleText: String {
        switch store.phase {
        case .idle: return "Starting…"
        case .scanning: return "Scanning…"
        case .loaded:
            let date = store.lastScanDate.map { $0.formatted(date: .omitted, time: .shortened) } ?? "?"
            let stale = store.showingCachedScan ? " · cached" : ""
            return "\(store.records.count) models · \(SizeFormat.string(store.totalAttributedBytes))\(stale) · scanned \(date)"
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List {
                Section {
                    Button {
                        store.showDashboard = true
                    } label: {
                        HStack {
                            Label("Dashboard", systemImage: "chart.pie.fill")
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(store.showDashboard ? Color.accentColor : .primary)
                }

                Section("Sources") {
                    sourceRow(label: "All Models", symbol: "square.grid.2x2",
                              count: store.records.count,
                              isSelected: !store.showDashboard && store.sourceFilter == nil && !store.onlyProblems && !store.onlyFavorites && store.tagFilter == nil) {
                        store.showDashboard = false
                        store.sourceFilter = nil
                        store.onlyProblems = false
                        store.onlyFavorites = false
                        store.tagFilter = nil
                    }
                    sourceRow(label: "Favorites", symbol: "star",
                              count: store.records.filter { store.isFavorite($0.id) }.count,
                              isSelected: store.onlyFavorites) {
                        store.showDashboard = false
                        store.onlyFavorites.toggle()
                        if store.onlyFavorites {
                            store.sourceFilter = nil
                            store.onlyProblems = false
                            store.tagFilter = nil
                        }
                    }
                    ForEach(SourceKind.allCases, id: \.self) { source in
                        sourceRow(label: source.label, symbol: source.symbolName,
                                  count: store.records.filter { $0.source == source }.count,
                                  isSelected: !store.showDashboard && store.sourceFilter == source && !store.onlyProblems && !store.onlyFavorites && store.tagFilter == nil) {
                            store.showDashboard = false
                            store.sourceFilter = (store.sourceFilter == source) ? nil : source
                            store.onlyProblems = false
                            store.onlyFavorites = false
                            store.tagFilter = nil
                        }
                    }
                }

                Section("Kind") {
                    ForEach(AssetKind.allCases.filter { kind in
                        kind != .unknown && store.records.contains { $0.assetKind == kind }
                    }, id: \.self) { kind in
                        Button {
                            store.showDashboard = false
                            store.assetKindFilter = (store.assetKindFilter == kind) ? nil : kind
                        } label: {
                            HStack {
                                Text(kind.label)
                                Spacer()
                                Text("\(store.records.filter { $0.assetKind == kind }.count)")
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(store.assetKindFilter == kind ? Color.accentColor : .primary)
                    }
                }

                if !store.allTags.isEmpty {
                    Section("Tags") {
                        ForEach(store.allTags, id: \.self) { tag in
                            Button {
                                store.showDashboard = false
                                store.tagFilter = (store.tagFilter == tag) ? nil : tag
                                if store.tagFilter != nil {
                                    store.sourceFilter = nil
                                    store.onlyProblems = false
                                    store.onlyFavorites = false
                                }
                            } label: {
                                HStack {
                                    Label(tag, systemImage: "tag")
                                    Spacer()
                                    Text("\(store.records.filter { record in store.tags(for: record.id).contains(tag) }.count)")
                                        .foregroundStyle(.tertiary)
                                        .monospacedDigit()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(store.tagFilter == tag ? Color.accentColor : .primary)
                        }
                    }
                }

                Section("Health") {
                    Button {
                        store.showDashboard = false
                        store.onlyProblems.toggle()
                        if store.onlyProblems {
                            store.sourceFilter = nil
                            store.onlyFavorites = false
                            store.tagFilter = nil
                        }
                    } label: {
                        HStack {
                            Label("Needs Attention", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Text("\(store.problemRecords.count)")
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(store.problemRecords.isEmpty ? Color.secondary : Color.orange)

                    Button {
                        store.showDashboard = false
                        store.onlyStale.toggle()
                    } label: {
                        HStack {
                            Label("Stale (90+ days)", systemImage: "clock")
                            Spacer()
                            Text("\(staleCount)")
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(store.onlyStale ? Color.accentColor : Color.secondary)

                    if let orphans = store.xetOrphans, orphans.fileCount > 0 {
                        Button {
                            Task { await store.cleanXetOrphans() }
                        } label: {
                            HStack {
                                Label("Clean Xet Orphans", systemImage: "sparkles")
                                Spacer()
                                Text(SizeFormat.string(orphans.totalBytes))
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Delete files in the shared Hugging Face blob store that no model references")
                    }
                }

                Section {
                    ForEach(store.folderSources, id: \.self) { folder in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(folder.lastPathComponent)
                                    .lineLimit(1)
                                Text(folder.deletingLastPathComponent().path)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            Spacer()
                            Button {
                                Task { await store.removeFolderSource(url: folder) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Stop scanning this folder")
                        }
                    }
                    Button {
                        pickFolderToAdd()
                    } label: {
                        Label("Add Folder…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.plain)
                    .help("Scan a local folder for GGUF / safetensors / MLX weights")

                    Button {
                        store.showDiscoverSheet = true
                    } label: {
                        Label("Discover Stores…", systemImage: "radar")
                    }
                    .buttonStyle(.plain)
                    .help("Sweep the disk for model files in unregistered apps' caches")
                } header: {
                    Text("Local Folders")
                }

                Section("Storage") {
                    StorageRow(title: "Attributed", bytes: store.totalAttributedBytes)
                    StorageRow(title: "Exclusive", bytes: store.totalExclusiveBytes)
                    if let free = store.volumeFreeBytes {
                        StorageRow(title: "Volume Free", bytes: free)
                    }
                }

                Section("General") {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { store.launchAtLoginEnabled },
                        set: { store.launchAtLoginEnabled = $0 }
                    ))

                    QuotaSettingsRow()

                    if let error = store.launchAtLoginError {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .listStyle(.sidebar)

            if !store.problemRecords.isEmpty {
                Divider()
                Button {
                    store.beginCleanup(of: store.problemRecords)
                } label: {
                    Label {
                        HStack {
                            Text("Clean up \(store.problemRecords.count) problem models")
                            Spacer()
                            Text(SizeFormat.string(store.problemBytes))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    } icon: {
                        Image(systemName: "broom")
                    }
                }
                .controlSize(.large)
                .padding(10)
                .disabled(store.removing)
                .help("Selects all partial, broken, and empty models for removal")
            }
        }
    }

    /// Records whose last use is older than the stale threshold.
    private var staleCount: Int {
        store.records.filter { record in
            guard let days = store.usageTracker.daysSinceLastUse(
                recordID: record.id,
                accessHint: record.lastAccessHint,
                modified: record.modifiedAt
            ) else { return false }
            return days >= LibraryStore.staleDaysThreshold
        }.count
    }

    private func sourceRow(label: String, symbol: String, count: Int,
                           isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(label, systemImage: symbol)
                Spacer()
                Text("\(count)")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? Color.accentColor : .primary)
    }

    private func pickFolderToAdd() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan Folder"
        panel.message = "Choose a folder containing model weights (GGUF, safetensors, or MLX)."
        if panel.runModal() == .OK, let url = panel.url {
            Task { await store.addFolderSource(url: url) }
        }
    }
}

struct StorageRow: View {
    let title: String
    let bytes: Int64

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(SizeFormat.string(bytes))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

/// Storage quota alert settings (own view to keep the sidebar type-checkable).
struct QuotaSettingsRow: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        @Bindable var store = store

        Toggle("Storage Alerts", isOn: $store.quotaAlertsEnabled)
            .help("Notify when models exceed the size quota or free space drops below the floor")
        if store.quotaAlertsEnabled {
            HStack {
                Text("Models over").font(.caption)
                TextField("", value: $store.quotaMaxModelsGB, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                Text("GB").font(.caption)
                Spacer()
                Text("Free under").font(.caption)
                TextField("", value: $store.quotaMinFreeGB, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                Text("GB").font(.caption)
            }
        }
    }
}

extension SourceKind {
    var symbolName: String {
        switch self {
        case .ollama: return "terminal"
        case .hfCache: return "arrow.down.circle"
        case .folder: return "folder"
        }
    }
}

// MARK: - Table

struct LibraryTableView: View {
    @Environment(LibraryStore.self) private var store
    @State private var selection: Set<ModelRecord.ID> = []

    var body: some View {
        @Bindable var store = store

        Group {
            if store.displayMode == .gallery {
                GalleryView()
            } else if store.groupBy == .none {
                tableView
            } else {
                GroupedListView()
            }
        }
        .controlSize(.small)
        .onChange(of: selection) { _, newValue in
            store.selection = newValue
        }
        .onChange(of: store.selection) { _, newValue in
            selection = newValue
        }
        // ⌘A selects all visible models (hidden key handler).
        .background {
            Button("Select All") { store.selectAll() }
                .keyboardShortcut("a", modifiers: .command)
                .hidden()
        }
        // Delete / ⌘⌫ removes the current selection.
        .onDeleteCommand {
            if store.selection.count == 1, let record = store.selectedRecord {
                store.beginRemoval(of: record)
            } else if store.selection.count > 1 {
                store.beginCleanup(of: store.selectedRecords)
            }
        }
        .searchable(text: $store.searchText, placement: .toolbar, prompt: "Search models")
        .overlay {
            if store.phase == .scanning && store.records.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning model sources…")
                        .foregroundStyle(.secondary)
                }
            } else if store.filteredRecords.isEmpty, store.phase == .loaded {
                ContentUnavailableView(
                    "No Models Found",
                    systemImage: "magnifyingglass",
                    description: Text(store.searchText.isEmpty
                        ? "No models match the current filters."
                        : "Nothing matches “\(store.searchText)”."))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selection.count > 1 {
                selectionBar
            }
        }
        .contextMenu(forSelectionType: ModelRecord.ID.self) { ids in
            BulkContextMenu(ids: ids)
        }
    }

    /// Floating bar shown when multiple rows are selected.
    private var selectionBar: some View {
        HStack(spacing: 10) {
            Text("\(selection.count) selected · \(SizeFormat.string(store.selectedBytes))")
                .font(.callout.weight(.medium))
                .monospacedDigit()
            Button {
                store.setFavoriteForSelection(true)
            } label: {
                Image(systemName: "star")
            }
            .help("Add all to Favorites")
            Button {
                store.setFavoriteForSelection(false)
            } label: {
                Image(systemName: "star.slash")
            }
            .help("Remove all from Favorites")
            Button(role: .destructive) {
                store.beginCleanup(of: store.selectedRecords)
            } label: {
                Label("Remove…", systemImage: "trash")
            }
            .disabled(store.removing)
            Spacer()
            if store.allVisibleSelected {
                Button("Deselect All") { store.clearSelection() }
            } else {
                Button("Select All (⌘A)") { store.selectAll() }
            }
            Button("Clear") { store.clearSelection() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private var tableView: some View {
        Table(store.sortedRecords, selection: $selection,
              sortOrder: Binding(get: { store.sortOrder }, set: { store.sortOrder = $0 })) {
            TableColumn("Name", value: \ModelRecord.displayName) { record in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if store.isRecordInUse(record) {
                            PulsingDot()
                        }
                        if store.isFavorite(record.id) {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                        Text(record.displayName)
                            .lineLimit(1)
                    }
                    if let publisher = record.publisher, publisher != record.displayName {
                        Text(publisher)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .width(min: 160, ideal: 260)

            TableColumn("Source", value: \ModelRecord.source) { record in
                HStack(spacing: 5) {
                    Circle()
                        .fill(Theme.sourceColor(record.source))
                        .frame(width: 7, height: 7)
                    Text(record.source.label)
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 80, ideal: 100)

            TableColumn("Format", value: \ModelRecord.format) { record in
                FormatChip(format: record.format)
            }
            .width(min: 80, ideal: 105)

            TableColumn("Kind", value: \ModelRecord.assetKind) { record in
                KindChip(kind: record.assetKind)
            }
            .width(min: 80, ideal: 130)

            TableColumn("Quant", value: \ModelRecord.quantSortLabel) { record in
                QuantChip(quant: record.quant)
            }
            .width(min: 60, ideal: 90)

            TableColumn("Size", value: \ModelRecord.sizeMB) { record in
                VStack(alignment: .leading, spacing: 3) {
                    Text(SizeFormat.string(record.totalBytes))
                        .monospacedDigit()
                    SizeBar(
                        fraction: maxBytes > 0 ? Double(record.totalBytes) / Double(maxBytes) : 0,
                        color: Theme.sourceColor(record.source),
                        height: 4
                    )
                }
                .padding(.vertical, 2)
            }
            .width(min: 95, ideal: 115)

            TableColumn("Status", value: \ModelRecord.statusRank) { record in
                StatusPill(status: record.status)
            }
            .width(min: 80, ideal: 100)

            TableColumn("Modified", value: \ModelRecord.modifiedSortDate) { record in
                if let modified = record.modifiedAt {
                    Text(modified, format: .dateTime.year().month().day())
                        .foregroundStyle(.secondary)
                } else {
                    Text("—").foregroundStyle(Color.secondary)
                }
            }
            .width(min: 80, ideal: 100)
        }
    }

    /// Largest attributed size, used for proportional size bars.
    private var maxBytes: Int64 {
        store.records.map(\.totalBytes).max() ?? 1
    }
}

/// Right-click actions for the library, aware of multi-selection.
/// Used by both the flat table and the grouped list.
struct BulkContextMenu: View {
    @Environment(LibraryStore.self) private var store
    let ids: Set<ModelRecord.ID>

    var body: some View {
        let chosen = store.records.filter { ids.contains($0.id) }
        if chosen.count == 1, let record = chosen.first {
            Button(store.isFavorite(record.id) ? "Remove from Favorites" : "Add to Favorites") {
                store.toggleFavorite(record)
            }
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([record.rootPath])
            }
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.displayName, forType: .string)
            }
        } else if !chosen.isEmpty {
            Button("Add All to Favorites") {
                store.setFavoriteForSelection(true)
            }
            Button("Remove All from Favorites") {
                store.setFavoriteForSelection(false)
            }
            Divider()
            Menu("Add Tag to All (\(chosen.count))") {
                ForEach(store.allTags, id: \.self) { tag in
                    Button(tag) { store.addTagToSelection(tag) }
                }
                if store.allTags.isEmpty {
                    Text("No tags yet").foregroundStyle(.secondary)
                }
            }
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(chosen.map(\.rootPath))
            }
            Button("Copy All Names") {
                let names = chosen.map(\.displayName).joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(names, forType: .string)
            }
        }
        if !chosen.isEmpty {
            Divider()
            Button("Transfer to Drive…") {
                store.openFerry(for: ids)
            }
            Button("Remove… (\(chosen.count))", role: .destructive) {
                if chosen.count == 1, let record = chosen.first {
                    store.beginRemoval(of: record)
                } else {
                    store.beginCleanup(of: chosen)
                }
            }
            .disabled(store.removing)
        }
    }
}

struct StatusBadge: View {
    let status: ModelStatus

    var body: some View {
        switch status {
        case .complete:
            Text("Complete").foregroundStyle(.green)
        case .partial(let missing):
            Text("Partial (\(missing.count))").foregroundStyle(.orange)
                .help("Missing: " + missing.joined(separator: ", "))
        case .broken(let reason):
            Text("Broken").foregroundStyle(.red).help(reason)
        case .empty:
            Text("Empty").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Grouped list

/// Outline-style grouped presentation used when groupBy != .none.
struct GroupedListView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        @Bindable var store = store

        List(selection: $store.selection) {
            ForEach(store.groupedRecords, id: \.title) { group in
                Section {
                    ForEach(group.records) { record in
                        GroupedRow(record: record, isFavorite: store.isFavorite(record.id))
                            .tag(record.id)
                    }
                } header: {
                    HStack {
                        Text(group.title.isEmpty ? "—" : group.title)
                        Spacer()
                        Text(SizeFormat.string(group.records.reduce(0) { $0 + $1.totalBytes }))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: ModelRecord.ID.self) { ids in
            BulkContextMenu(ids: ids)
        }
    }
}

struct GroupedRow: View {
    let record: ModelRecord
    let isFavorite: Bool

    var body: some View {
        HStack {
            if isFavorite {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(record.displayName)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    FormatChip(format: record.format)
                    QuantChip(quant: record.quant)
                    StatusPill(status: record.status)
                }
                .font(.caption)
            }
            Spacer()
            Text(SizeFormat.string(record.totalBytes))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Detail

struct DetailView: View {
    @Environment(LibraryStore.self) private var store
    @State private var newTag = ""

    var body: some View {
        if let record = store.selectedRecord {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header(record)
                    metadataSection(record)
                    tagsSection(record)
                    sizeSection(record)
                    filesSection(record)
                    Spacer(minLength: 0)
                }
                .padding(16)
            }
            .background(Theme.background)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([record.rootPath])
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    if !RunPlanner.options(for: record).isEmpty {
                        Button {
                            store.runRecord = record
                            store.showRunSheet = true
                        } label: {
                            Label("Run", systemImage: "play")
                        }
                    }
                    if record.format == .gguf, record.assetKind == .llm {
                        Button {
                            store.quantizeRecord = record
                            store.showQuantizeSheet = true
                        } label: {
                            Label("Quantize…", systemImage: "arrow.down.circle")
                        }
                        Button {
                            store.convertRecord = record
                            store.showConvertSheet = true
                        } label: {
                            Label("Convert to Ollama…", systemImage: "arrow.right.circle")
                        }
                    }
                    if record.format == .safetensors, record.assetKind == .llm,
                       HFConvertPlanner.isConvertible(record: record) {
                        Button {
                            store.hfConvertRecord = record
                            store.showHFConvertSheet = true
                        } label: {
                            Label("Convert to GGUF…", systemImage: "arrow.down.doc")
                        }
                    }
                    if record.assetKind == .imageGeneration {
                        Button {
                            store.workflowRecord = record
                            store.showWorkflowSheet = true
                        } label: {
                            Label("Run workflow…", systemImage: "play.rectangle.on.rectangle")
                        }
                        if let comfy = ComfyUIDetector.detect() {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([comfy.modelsRoot])
                            } label: {
                                Label("ComfyUI models", systemImage: "photo")
                            }
                            .help("Reveal this ComfyUI install's models folder")
                        }
                    }
                    Spacer()
                    Button("Remove…", role: .destructive) {
                        store.beginRemoval(of: record)
                    }
                    .disabled(store.removing)
                    .keyboardShortcut(.delete, modifiers: .command)
                }
                .padding(12)
                .background(.bar)
            }
        } else {
            ContentUnavailableView(
                "No Model Selected",
                systemImage: "cursorarrow",
                description: Text("Select a model to see details."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
        }
    }

    private func header(_ record: ModelRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.displayName)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    if let publisher = record.publisher {
                        Text(publisher)
                            .font(.callout)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer()
                Button {
                    store.toggleFavorite(record)
                } label: {
                    Image(systemName: store.isFavorite(record.id) ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(store.isFavorite(record.id) ? Color.yellow : Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .help(store.isFavorite(record.id) ? "Remove from Favorites" : "Add to Favorites")
            }

            HStack(spacing: 6) {
                FormatChip(format: record.format)
                KindChip(kind: record.assetKind)
                QuantChip(quant: record.quant)
                if let label = record.paramLabel {
                    Chip(text: label, color: Theme.textSecondary)
                }
                if store.isRecordInUse(record) {
                    HStack(spacing: 4) {
                        PulsingDot()
                        Text("In use")
                            .font(.caption)
                            .foregroundStyle(Theme.statusPartial)
                    }
                }
                Spacer()
                StatusPill(status: record.status)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Theme.accentStart.opacity(0.20),
                                 Theme.accentEnd.opacity(0.08),
                                 Theme.card],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.cardBorder, lineWidth: 1)
                )
        )
    }

    private func tagsSection(_ record: ModelRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tags").font(.headline)
            TagFlow(spacing: 4) {
                ForEach(store.tags(for: record.id), id: \.self) { tag in
                    Button {
                        store.removeTag(tag, from: record)
                    } label: {
                        HStack(spacing: 2) {
                            Text(tag)
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Remove tag")
                }
            }
            HStack {
                TextField("Add tag…", text: $newTag)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        guard !newTag.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        store.addTag(newTag, to: record)
                        newTag = ""
                    }
                Button("Add") {
                    guard !newTag.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    store.addTag(newTag, to: record)
                    newTag = ""
                }
                .disabled(newTag.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if store.allTags.contains(where: { !store.tags(for: record.id).contains($0) }) {
                // Quick-add suggestions from existing tags.
                HStack {
                    ForEach(store.allTags.filter { !store.tags(for: record.id).contains($0) }.prefix(5), id: \.self) { tag in
                        Button(tag) {
                            store.addTag(tag, to: record)
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func metadataSection(_ record: ModelRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Details")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                metaRow("Source", record.source.label)
                metaRow("Kind", record.assetKind.label)
                metaRow("Format", record.format.label)
                if let quant = record.quant?.label { metaRow("Quantization", quant) }
                if let params = record.paramCount { metaRow("Parameters", "\(params)") }
                if let label = record.paramLabel { metaRow("Size Label", label) }
                if let arch = record.architecture { metaRow("Architecture", arch) }
                if let ctx = record.contextLength { metaRow("Context", "\(ctx)") }
                if let base = record.baseModelID { metaRow("Base Model", base) }
                if let rev = record.revision { metaRow("Revision", String(rev.prefix(12))) }
                if let modified = record.modifiedAt {
                    metaRow("Modified", modified.formatted(date: .abbreviated, time: .shortened))
                }
                if let accessed = record.lastAccessHint {
                    metaRow("Last Access", accessed.formatted(date: .abbreviated, time: .shortened))
                }
                if let days = store.usageTracker.daysSinceLastUse(
                    recordID: record.id,
                    accessHint: record.lastAccessHint,
                    modified: record.modifiedAt
                ) {
                    metaRow("Last Used", days <= 0 ? "today" : "\(days) day\(days == 1 ? "" : "s") ago")
                }
                if let fitness = store.fitness(for: record.id) {
                    metaRow("This Mac", "\(fitness.verdict.label) · ~\(SizeFormat.string(fitness.estimatedMemory)) est.")
                }
            }
            .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func metaRow(_ key: String, _ value: String) -> some View {
        GridRow {
            Text(key).foregroundStyle(Theme.textSecondary)
            Text(value)
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
        }
    }

    private func sizeSection(_ record: ModelRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Storage")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
            LabeledContent("Total", value: SizeFormat.string(record.totalBytes))
            SizeBar(fraction: maxDetailBytes > 0 ? Double(record.totalBytes) / Double(maxDetailBytes) : 0,
                    color: Theme.sourceColor(record.source), height: 6)
            if record.exclusiveBytes != record.totalBytes {
                LabeledContent("Exclusive", value: SizeFormat.string(record.exclusiveBytes))
                Text("The difference is shared with other models and won't be freed by removing this one.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var maxDetailBytes: Int64 {
        store.records.map(\.totalBytes).max() ?? 1
    }

    private func filesSection(_ record: ModelRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Files (\(record.files.count))")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
            ForEach(record.files.prefix(10), id: \.path) { file in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.path.lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !file.sharedWith.isEmpty {
                                Text("shared with \(file.sharedWith.count) other model\(file.sharedWith.count == 1 ? "" : "s")")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.statusPartial)
                            }
                        }
                        Spacer()
                        Text(SizeFormat.string(file.allocatedSize))
                            .foregroundStyle(Theme.textSecondary)
                            .monospacedDigit()
                    }
                    .font(.callout)
                    SizeBar(fraction: maxFileBytes > 0 ? Double(file.allocatedSize) / Double(maxFileBytes) : 0,
                            color: Theme.accentStart, height: 3)
                }
            }
            if record.files.count > 10 {
                Text("…and \(record.files.count - 10) more")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            if case .partial(let missing) = record.status {
                DisclosureGroup("Missing files (\(missing.count))") {
                    ForEach(missing, id: \.self) { name in
                        Text(name)
                            .font(.caption)
                            .foregroundStyle(Theme.statusPartial)
                    }
                }
                .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var maxFileBytes: Int64 {
        store.selectedRecord?.files.map(\.allocatedSize).max() ?? 1
    }
}

// MARK: - Removal sheet

struct RemovalSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = store

        VStack(alignment: .leading, spacing: 14) {
            Text(titleText)
                .font(.title3.bold())

            if let plan = store.removalPlan {
                let inUse = store.removalRecords.filter { store.isRecordInUse($0) }
                if !inUse.isEmpty {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("In use by another process")
                            Text(inUse.map(\.displayName).joined(separator: ", "))
                                .font(.caption)
                            Text("Deleting now may destabilize the process holding these files.")
                                .font(.caption2)
                        }
                    } icon: {
                        Image(systemName: "bolt.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                if plan.isEmpty {
                    Text("Nothing to delete — all files are shared with other models.")
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Will remove", value: "\(plan.deletePaths.count) item\(plan.deletePaths.count == 1 ? "" : "s")")
                    LabeledContent("Space freed", value: SizeFormat.string(plan.bytesFreed))
                    if store.removeUseTrash {
                        Label("Items move to Trash; empty it to reclaim the space.", systemImage: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(plan.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Toggle("Move to Trash instead of deleting permanently", isOn: $store.removeUseTrash)

                HStack {
                    Button("Cancel", role: .cancel) {
                        store.cancelRemoval()
                        dismiss()
                    }
                    Spacer()
                    Button(store.removeUseTrash ? "Move to Trash" : "Delete Permanently",
                           role: .destructive) {
                        if store.confirmRemoval() {
                            Task {
                                await store.executeRemoval()
                                dismiss()
                            }
                        }
                        // confirmRemoval() == false sets pendingLargeConfirmation,
                        // which raises the second-confirmation alert below.
                    }
                    .disabled(plan.isEmpty || store.removing)
                }
            } else {
                Button("Close", role: .cancel) { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 460)
        .confirmationDialog(
            "Remove \(SizeFormat.string(store.removalPlan?.bytesFreed ?? 0)) permanently?",
            isPresented: .constant(store.pendingLargeConfirmation),
            titleVisibility: .visible
        ) {
            Button("Cancel", role: .cancel) {
                store.cancelRemoval()
                dismiss()
            }
            Button("Delete Permanently", role: .destructive) {
                Task {
                    await store.executeRemoval()
                    dismiss()
                }
            }
        } message: {
            Text("This is larger than 20 GB and cannot be undone. Consider moving to Trash if you want a safety net.")
        }
    }

    private var titleText: String {
        if store.removalRecords.count == 1, let record = store.removalRecords.first {
            return "Remove “\(record.displayName)”?"
        }
        return "Remove \(store.removalRecords.count) models?"
    }
}
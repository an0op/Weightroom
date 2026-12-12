import SwiftUI
import AppKit
import WeightroomCore
import Sparkle

extension Notification.Name {
    /// Posted by SourceWatcher when watched model directories change.
    static let weightroomSourcesChanged = Notification.Name("dev.weightroom.sourcesChanged")
}

@main
struct WeightroomApp: App {
    @State private var store = LibraryStore()
    @State private var watcher: SourceWatcher?

    /// Sparkle updater: checks at launch (per user defaults) and provides
    /// the standard update UI via the "Check for Updates…" menu command.
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    init() {
        DiagnosticsLog.shared.record("app", "Weightroom \(AppInfo.shortVersion) launched (build \(AppInfo.build))")
    }

    var body: some Scene {
        WindowGroup("Weightroom") {
            ContentView()
                .environment(store)
                .onAppear { startWatcherIfNeeded() }
                .onChange(of: store.folderSources) { _, _ in
                    // Registered folders changed: re-point the FSEvents stream.
                    watcher?.stop()
                    watcher = nil
                    startWatcherIfNeeded()
                }
        }
        .defaultSize(width: 1240, height: 740)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Weightroom") {
                    AboutWindow.show()
                }
                Button("Check for Updates…") {
                    updaterController.checkForUpdates(nil)
                }
            }
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(store)
        } label: {
            MenuBarLabel()
                .environment(store)
        }
        .menuBarExtraStyle(.window)
    }

    /// Starts (or restarts) the FSEvents watcher over all model sources.
    private func startWatcherIfNeeded() {
        guard watcher == nil else { return }
        var paths = [ModelPaths.ollamaModelsRoot, ModelPaths.hfHubRoot]
        paths.append(contentsOf: store.folderSources)
        let newWatcher = SourceWatcher(paths: paths) {
            NotificationCenter.default.post(name: .weightroomSourcesChanged, object: nil)
        }
        newWatcher.start()
        watcher = newWatcher
    }
}

/// Compact menu-bar label: drive icon + used space.
struct MenuBarLabel: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        let usedGB = Double(store.totalExclusiveBytes) / 1_000_000_000
        Image(systemName: "dumbbell")
        if store.totalExclusiveBytes > 0 {
            Text(String(format: "%.0fG", usedGB))
                .font(.system(size: 11, weight: .medium, design: .rounded))
        }
    }
}

struct MenuBarContent: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            if store.largestRecords.isEmpty {
                Text(store.phase == .scanning ? "Scanning…" : "No models found")
                    .foregroundStyle(Theme.textSecondary)
                    .font(.callout)
            } else {
                HStack(spacing: 12) {
                    DonutRing(
                        segments: menuBarDonutSegments,
                        centerTitle: String(format: "%.0f", Double(store.totalExclusiveBytes) / 1_000_000_000),
                        centerSubtitle: "GB models",
                        lineWidth: 9
                    )
                    .frame(width: 74, height: 74)

                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(store.exclusiveBySource.enumerated()), id: \.offset) { _, entry in
                            if entry.bytes > 0 {
                                LegendRow(color: Theme.sourceColor(entry.source),
                                          label: entry.source.label,
                                          value: SizeFormat.string(entry.bytes))
                            }
                        }
                        if let free = store.volumeFreeBytes, free > 0 {
                            LegendRow(color: Theme.freeSpace,
                                      label: "Free",
                                      value: SizeFormat.string(free))
                        }
                    }
                }

                Text("LARGEST MODELS")
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.top, 2)
                TopModelsBars(
                    items: store.largestRecords.prefix(3).map { record in
                        (name: record.displayName,
                         bytes: record.totalBytes,
                         color: Theme.sourceColor(record.source))
                    },
                    onSelect: { index in
                        let record = Array(store.largestRecords)[index]
                        store.selection = [record.id]
                        store.showDashboard = false
                        NSApp.activate(ignoringOtherApps: true)
                    }
                )
            }
            if let orphans = store.xetOrphans, orphans.fileCount > 0 {
                Divider()
                Button {
                    Task { await store.cleanXetOrphans() }
                } label: {
                    Label("Clean \(orphans.fileCount) orphaned blob\(orphans.fileCount == 1 ? "" : "s") (\(SizeFormat.string(orphans.totalBytes)))",
                          systemImage: "sparkles")
                }
                .font(.callout)
            }
            let active = store.downloadTasks.filter { $0.isActive }
            if !active.isEmpty {
                Divider()
                Text("DOWNLOADING")
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.textSecondary)
                ForEach(active) { task in
                    HStack {
                        Text(task.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if case .running(let fraction, _, _, _) = task.status {
                            Text("\(Int(fraction * 100))%")
                                .foregroundStyle(Theme.textSecondary)
                                .monospacedDigit()
                        } else {
                            Text("…").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .font(.callout)
                }
            }
            Divider()
            HStack {
                Button {
                    store.showDashboard = true
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Image(systemName: "chart.pie")
                }
                .help("Open Dashboard")
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Open Weightroom", systemImage: "window.right.square")
                }
                Spacer()
                Button {
                    Task { await store.rescan() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Rescan")
                .disabled(store.phase == .scanning)
                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .help("Quit Weightroom")
            }
            .font(.callout)
        }
        .padding(12)
        .frame(width: 300)
        .preferredColorScheme(.dark)
        .task {
            store.loadCacheIfAvailable()
            if store.records.isEmpty {
                await store.rescan()
            }
        }
    }

    private var menuBarDonutSegments: [DonutRing.Segment] {
        let free = Double(store.volumeFreeBytes ?? 0)
        let total = Double(store.totalExclusiveBytes) + free
        guard total > 0 else { return [] }
        var result: [DonutRing.Segment] = store.exclusiveBySource
            .filter { $0.bytes > 0 }
            .map { DonutRing.Segment(fraction: Double($0.bytes) / total,
                                     color: Theme.sourceColor($0.source)) }
        if free > 0 {
            result.append(DonutRing.Segment(fraction: free / total, color: Theme.freeSpace))
        }
        return result
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Weightroom")
                    .font(.headline)
                Text("v\(AppInfo.shortVersion)")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if store.phase == .scanning {
                    ProgressView().controlSize(.small)
                }
            }
            if let free = store.volumeFreeBytes {
                Text("\(SizeFormat.string(free)) free · \(SizeFormat.string(store.totalExclusiveBytes)) in models")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}
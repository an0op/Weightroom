import SwiftUI
import WeightroomCore

/// The Overview dashboard: storage donut, health bar, reclaimable space,
/// and top-10 largest models — the app's hero screen.
struct DashboardView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                if store.phase == .scanning && store.records.isEmpty {
                    scanningState
                } else {
                    statCards
                    HStack(alignment: .top, spacing: 16) {
                        storageCard
                        healthCard
                    }
                    reclaimCard
                    HStack(alignment: .top, spacing: 16) {
                        timelineCard
                        recommendationsCard
                    }
                    hardwareCard
                    topModelsCard
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.background)
        .scrollContentBackground(.hidden)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Overview")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var subtitle: String {
        guard let date = store.lastScanDate else { return "Scanning model sources…" }
        return "Last scanned \(date.formatted(date: .omitted, time: .shortened)) · \(store.records.count) models across \(sourceCountString)"
    }

    private var sourceCountString: String {
        let sources = Set(store.records.map(\.source))
        return sources.map(\.label).sorted().joined(separator: ", ")
    }

    private var scanningState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Scanning model sources…")
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(60)
    }

    // MARK: Stat cards

    private var statCards: some View {
        HStack(spacing: 12) {
            StatCard(title: "Models", symbol: "cubes.fill",
                     value: .count(store.records.count), color: Theme.accentStart)
            StatCard(title: "Attributed", symbol: "internaldrive.fill",
                     value: .bytes(store.totalAttributedBytes), color: Theme.hf)
            StatCard(title: "Exclusive", symbol: "arrow.down.circle.fill",
                     value: .bytes(store.totalExclusiveBytes), color: Theme.statusComplete)
            StatCard(title: "Volume Free", symbol: "bolt.heart.fill",
                     value: .bytes(store.volumeFreeBytes ?? 0), color: Theme.folder)
        }
    }

    // MARK: Storage donut

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Disk Usage")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)

            HStack(spacing: 16) {
                DonutRing(
                    segments: donutSegments,
                    centerTitle: SizeFormat.string(store.totalExclusiveBytes),
                    centerSubtitle: "in models",
                    lineWidth: 15
                )
                .frame(width: 150, height: 150)

                VStack(alignment: .leading, spacing: 8) {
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
        }
        .card()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var donutSegments: [DonutRing.Segment] {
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

    // MARK: Health

    private var healthCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Library Health")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)

            let counts = store.healthCounts
            HealthBar(slices: [
                HealthBar.Slice(count: counts.complete, color: Theme.statusComplete, label: "Complete"),
                HealthBar.Slice(count: counts.partial, color: Theme.statusPartial, label: "Partial"),
                HealthBar.Slice(count: counts.broken, color: Theme.statusBroken, label: "Broken"),
                HealthBar.Slice(count: counts.empty, color: Theme.statusEmpty, label: "Empty"),
            ])

            Spacer(minLength: 0)
        }
        .card()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Reclaimable

    private var reclaimCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "broom.fill")
                .font(.title2)
                .foregroundStyle(Theme.statusPartial)
                .frame(width: 40, height: 40)
                .background(Theme.statusPartial.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("Reclaimable Space")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Text(reclaimDetail)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            Text(SizeFormat.string(store.reclaimableBytes))
                .font(.system(.title3, design: .rounded, weight: .bold))
                .foregroundStyle(Theme.statusPartial)
                .monospacedDigit()

            if !store.problemRecords.isEmpty {
                Button {
                    store.beginCleanup(of: store.problemRecords)
                } label: {
                    Label("Clean Up", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accentStart)
                .controlSize(.regular)
                .disabled(store.removing)
            }
        }
        .card()
        .help("Immediately reclaimable: problem models + orphaned Xet blobs. Byte-identical duplicates are counted separately in the Duplicates sheet.")
    }

    private var reclaimDetail: String {
        var parts: [String] = []
        if !store.problemRecords.isEmpty {
            parts.append("\(store.problemRecords.count) problem model\(store.problemRecords.count == 1 ? "" : "s") (\(SizeFormat.string(store.problemBytes)))")
        }
        if let orphans = store.xetOrphans, orphans.fileCount > 0 {
            parts.append("\(orphans.fileCount) orphaned blob\(orphans.fileCount == 1 ? "" : "s") (\(SizeFormat.string(orphans.totalBytes)))")
        }
        let core = parts.isEmpty ? "Nothing to clean — library is healthy." : parts.joined(separator: " · ")
        // Duplicates are valid models with redundant copies — reclaiming them
        // needs a keep/dup decision, so they are never folded into the big
        // number (which Clean Up deletes without questions). Surface them as
        // a separate clause once a duplicate scan has run.
        if !store.duplicateGroups.isEmpty {
            let wasted = store.duplicateGroups.reduce(Int64(0)) { $0 + $1.wastedBytes }
            return core + " · \(store.duplicateGroups.count) duplicate group\(store.duplicateGroups.count == 1 ? "" : "s") (\(SizeFormat.string(wasted))) — see Duplicates"
        }
        return core + " · run Duplicates to count byte-identical copies"
    }

    // MARK: Storage timeline

    private var timelineCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Storage Timeline")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                if timelineDelta != nil {
                    Text(timelineDelta ?? "")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.statusComplete)
                        .monospacedDigit()
                }
            }

            if store.scanHistory.entries.count > 1 {
                Sparkline(values: store.scanHistory.entries.suffix(120).map {
                    Double($0.exclusiveBytes)
                })
                if let first = store.scanHistory.entries.first,
                   let last = store.scanHistory.entries.last {
                    HStack {
                        Text(first.date, format: .dateTime.month().day())
                        Spacer()
                        Text(last.date, format: .dateTime.month().day().hour().minute())
                    }
                    .font(.caption2)
                    .foregroundStyle(Theme.textTertiary)
                }
            } else {
                Text("Collecting data — one point per scan. Check back after a few rescans.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    /// Size change between the first and last timeline points.
    private var timelineDelta: String? {
        guard store.scanHistory.entries.count > 1 else { return nil }
        let first = store.scanHistory.entries.first!.exclusiveBytes
        let last = store.scanHistory.entries.last!.exclusiveBytes
        guard first != last else { return "no change" }
        let diff = last - first
        let sign = diff > 0 ? "+" : "−"
        return "\(sign)\(SizeFormat.string(abs(diff))) since first scan"
    }

    // MARK: Recommendations

    private var recommendationsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Smart Suggestions")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                if !store.recommendations.isEmpty {
                    Text("\(store.recommendations.count)")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.track, in: Capsule())
                }
            }

            if store.recommendations.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.seal")
                        .font(.title2)
                        .foregroundStyle(Theme.statusComplete)
                    Text("Nothing to flag — library looks tidy.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } else {
                ForEach(store.recommendations.prefix(6)) { item in
                    HStack(spacing: 8) {
                        Image(systemName: item.kind == .duplicate ? "square.on.square" : "clock")
                            .font(.caption)
                            .foregroundStyle(item.kind == .duplicate ? Theme.statusPartial : Theme.textSecondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.displayName)
                                .font(.callout)
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(item.reason)
                                .font(.caption2)
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("Retire") {
                            store.retireRecord(item.recordID)
                        }
                        .controlSize(.small)
                        .disabled(store.removing)
                    }
                }
                if store.recommendations.count > 6 {
                    Text("…and \(store.recommendations.count - 6) more")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // MARK: Hardware fitness

    private var hardwareCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Can I Run It?")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("\(SizeFormat.string(store.hardwareProfile.physicalMemory)) RAM · " +
                     "\(SizeFormat.string(store.hardwareProfile.usableMemory)) budget")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }

            let fitness = store.modelFitness
            if fitness.isEmpty {
                Text("No complete models to assess yet.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                let swapCount = fitness.filter { $0.verdict == .willSwap }.count
                let tightCount = fitness.filter { $0.verdict == .tight }.count
                Text(summaryLine(swap: swapCount, tight: tightCount, total: fitness.count))
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)

                // Two columns of compact rows, worst first.
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                          alignment: .leading, spacing: 6) {
                    ForEach(fitness.prefix(8)) { item in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(verdictColor(item.verdict))
                                .frame(width: 7, height: 7)
                            Text(item.displayName)
                                .font(.caption)
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(SizeFormat.string(item.estimatedMemory))
                                .font(.caption2)
                                .foregroundStyle(Theme.textTertiary)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                    }
                }

                if fitness.count > 8 {
                    Text("…plus \(fitness.count - 8) more in the library")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                }

                Text("Estimate = on-disk weights × 1.15 (KV cache + runtime overhead). " +
                     "Long contexts use more.")
                    .font(.caption2)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func summaryLine(swap: Int, tight: Int, total: Int) -> String {
        var parts: [String] = []
        if swap > 0 { parts.append("\(swap) will swap or compress") }
        if tight > 0 { parts.append("\(tight) fit tightly") }
        if parts.isEmpty { return "All \(total) complete models run comfortably on this Mac." }
        return parts.joined(separator: " · ") + " of \(total) assessed."
    }

    private func verdictColor(_ verdict: RunVerdict) -> Color {
        switch verdict {
        case .comfortable: return Theme.statusComplete
        case .tight: return Theme.statusPartial
        case .willSwap: return Theme.statusBroken
        }
    }

    // MARK: Top models

    private var topModelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Largest Models")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("click to open in library")
                    .font(.caption2)
                    .foregroundStyle(Theme.textTertiary)
            }

            TopModelsBars(
                items: store.topRecords.map { record in
                    (name: record.displayName,
                     bytes: record.totalBytes,
                     color: Theme.sourceColor(record.source))
                },
                onSelect: { index in
                    let record = store.topRecords[index]
                    store.selection = [record.id]
                    store.showDashboard = false
                }
            )
        }
        .card()
    }
}

// MARK: - Supporting pieces

struct StatCard: View {
    let title: String
    let symbol: String
    let value: CountUpText.Kind
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
            }
            CountUpText(kind: value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 12)
    }
}

struct LegendRow: View {
    let color: Color
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textPrimary)
                .monospacedDigit()
        }
    }
}
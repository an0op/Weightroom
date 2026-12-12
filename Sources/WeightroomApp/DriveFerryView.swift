import SwiftUI
import UniformTypeIdentifiers
import WeightroomCore

/// "Ferry to Drive" — drag-and-drop transfer of models to SD / external volumes.
///
/// The volume is a first-class visual object: a stylized SD card whose capacity
/// core fills live as bytes land (current usage + in-flight transfer), with a
/// ghost band showing what's still on the way. Drop the model set onto a card
/// to start; drag additional gallery cards onto the open sheet to add them.
struct DriveFerryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var store

    @State private var selectedVolumeID: String?

    private var ferrySet: [ModelRecord] {
        store.records.filter { store.ferryRecordIDs.contains($0.id) }
    }

    private var selectedVolume: ExternalVolume? {
        store.externalVolumes.first { $0.id == selectedVolumeID }
            ?? store.externalVolumes.first
    }

    /// Live plan for the selected volume — drives the capacity warning + button.
    private var selectedPlan: TransferPlan? {
        guard let volume = selectedVolume, !ferrySet.isEmpty else { return nil }
        return TransferPlanner.plan(records: ferrySet, volume: volume)
    }

    /// A transfer already running against the selected volume?
    private var activeTaskForSelected: TransferTaskState? {
        guard let volume = selectedVolume else { return nil }
        return store.transferTasks.first { $0.id == volume.id && $0.isActive }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if store.externalVolumes.isEmpty {
                noVolumes
            } else {
                ferrySetBar
                Divider()
                volumeRow
                if !store.transferTasks.isEmpty {
                    Divider()
                    transferList
                }
            }

            Spacer(minLength: 0)
            footer
        }
        .padding(20)
        .frame(width: 760, height: 600)
        .onAppear {
            store.refreshVolumes()
            store.refreshTransferState()
            if selectedVolumeID == nil {
                selectedVolumeID = store.externalVolumes.first?.id
            }
        }
        // Drag more gallery cards onto the open sheet to add them to the set.
        .onDrop(of: [UTType.text], delegate: AddToFerrySetDrop(store: store))
        // Keep the volume list fresh while the sheet is open (plug/unplug).
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                store.refreshVolumes()
                store.refreshTransferState()
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ferry to Drive")
                    .font(.title3.bold())
                Text("Copy models to an SD card or external drive — originals stay put.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
        }
    }

    // MARK: - Ferry set

    private var ferrySetBar: some View {
        HStack(spacing: 8) {
            if ferrySet.isEmpty {
                Text("No models selected — drag cards from the gallery onto this window.")
                    .font(.callout)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text("Ferrying")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ferrySet) { record in
                            ferryChip(record)
                        }
                    }
                }
                Button {
                    store.ferryRecordIDs.removeAll()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .help("Clear selection")
            }
            Spacer()
            if let plan = selectedPlan {
                Text("\(SizeFormat.string(plan.totalBytes)) total")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .monospacedDigit()
            }
        }
    }

    private func ferryChip(_ record: ModelRecord) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Theme.sourceColor(record.source))
                .frame(width: 6, height: 6)
            Text(record.displayName)
                .font(.caption)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Text(SizeFormat.string(record.totalBytes))
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Theme.card, in: Capsule())
        .overlay(Capsule().stroke(Theme.cardBorder, lineWidth: 1))
    }

    // MARK: - Volumes (the stars)

    private var volumeRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 18) {
                ForEach(store.externalVolumes) { volume in
                    let task = store.transferTasks.first { $0.id == volume.id }
                    SDCardView(
                        volume: volume,
                        isSelected: volume.id == selectedVolume?.id,
                        task: task,
                        planBytes: (volume.id == selectedVolume?.id) ? selectedPlan?.totalBytes : nil,
                        onSelect: { selectedVolumeID = volume.id },
                        onDropModels: { ids in
                            for id in ids { store.addFerryRecord(id) }
                            startFerry(to: volume)
                        }
                    )
                }
            }
            .padding(.vertical, 6)
        }
        .frame(height: 300)
    }

    // MARK: - Active transfers

    private var transferList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(store.transferTasks) { task in
                TransferTaskRow(task: task)
            }
        }
    }

    // MARK: - No volumes

    private var noVolumes: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "sdcard")
                .font(.system(size: 44))
                .foregroundStyle(Theme.textTertiary)
            Text("No drive connected")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
            Text("Plug in an SD card or USB drive, then rescan.")
                .font(.callout)
                .foregroundStyle(Theme.textSecondary)
            Button {
                store.refreshVolumes()
            } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if let plan = selectedPlan, !plan.fitsOnVolume {
                Label {
                    Text("Not enough space — need \(SizeFormat.string(plan.shortfallBytes)) more on \(plan.volume.name).")
                        .font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.statusPartial)
                }
            }

            Spacer()

            if let volume = selectedVolume, activeTaskForSelected == nil {
                Button {
                    eject(volume)
                } label: {
                    Label("Eject", systemImage: "eject.fill")
                }
            }

            Button {
                guard let volume = selectedVolume else { return }
                startFerry(to: volume)
            } label: {
                if let task = activeTaskForSelected {
                    Label("Transferring…", systemImage: "arrow.triangle.2.circlepath")
                } else {
                    let count = ferrySet.count
                    Label("Ferry \(count) model\(count == 1 ? "" : "s")",
                          systemImage: "arrow.down.doc.fill")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accentStart)
            .disabled(ferrySet.isEmpty
                      || selectedVolume == nil
                      || activeTaskForSelected != nil
                      || (selectedPlan.map { !$0.fitsOnVolume } ?? true))
        }
    }

    // MARK: - Actions

    private func startFerry(to volume: ExternalVolume) {
        guard !ferrySet.isEmpty else { return }
        store.ferry(ferrySet, to: volume)
    }

    private func eject(_ volume: ExternalVolume) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["eject", volume.url.path]
        do {
            try process.run()
        } catch {
            return
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            store.refreshVolumes()
        }
    }
}

// MARK: - SD card shape

/// Classic SD-card silhouette: rectangle with the top-right corner clipped.
struct SDCardShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let cut = rect.width * 0.16
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - cut, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + cut))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - SD card view

/// The transfer target: a stylized SD card whose capacity core fills live.
///
/// - Core fill = current volume usage + bytes landed so far (animated).
/// - Ghost band = remaining planned bytes still in flight.
/// - Hover/drag-over: accent glow + scale; active transfer: pulsing glow.
struct SDCardView: View {
    let volume: ExternalVolume
    let isSelected: Bool
    let task: TransferTaskState?
    /// Total bytes of the pending plan for this volume (drives the ghost band).
    let planBytes: Int64?
    let onSelect: () -> Void
    let onDropModels: ([String]) -> Void

    @State private var isTargeted = false
    @State private var pulse = false

    private var baseFill: Double {
        guard volume.totalBytes > 0 else { return 0 }
        return min(1, Double(volume.usedBytes) / Double(volume.totalBytes))
    }

    private var inflightFraction: Double {
        guard let task, volume.totalBytes > 0 else { return 0 }
        return min(1 - baseFill, Double(task.bytesDone) / Double(volume.totalBytes))
    }

    private var fillFraction: Double {
        min(1, baseFill + inflightFraction)
    }

    /// Remaining in-flight bytes as a fraction of capacity (ghost band).
    private var ghostFraction: Double {
        guard let task, task.isActive, volume.totalBytes > 0,
              let planBytes else { return 0 }
        let remaining = Double(planBytes - task.bytesDone) / Double(volume.totalBytes)
        return max(0, min(1 - fillFraction, remaining))
    }

    var body: some View {
        VStack(spacing: 10) {
            card
                .onTapGesture(perform: onSelect)
                .onDrop(of: [UTType.text], isTargeted: $isTargeted) { providers in
                    handleDrop(providers)
                    return true
                }

            VStack(spacing: 2) {
                Text(volume.name)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text("\(SizeFormat.string(volume.freeBytes)) free · \(volume.fileSystem.isEmpty ? "—" : volume.fileSystem)")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                if let task, task.isActive {
                    Text(activeLine(task))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Theme.statusComplete)
                        .monospacedDigit()
                } else if volume.has4GBLimit {
                    Text("FAT32 — files over 4 GB will fail")
                        .font(.caption2)
                        .foregroundStyle(Theme.statusPartial)
                }
            }
        }
        .animation(.easeInOut(duration: 0.35), value: fillFraction)
    }

    private var card: some View {
        ZStack {
            // Body
            SDCardShape()
                .fill(
                    LinearGradient(
                        colors: [Theme.card, Theme.card.opacity(0.7)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .overlay(
                    SDCardShape().stroke(
                        isSelected || isTargeted ? Theme.accentStart : Theme.cardBorder,
                        lineWidth: isSelected || isTargeted ? 2 : 1
                    )
                )

            // Capacity core (clipped to the card silhouette)
            capacityCore
                .clipShape(SDCardShape())

            // Gold contact pins
            HStack(spacing: 5) {
                ForEach(0..<6, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.85, green: 0.68, blue: 0.28))
                        .frame(width: 11, height: 20)
                }
            }
            .offset(y: -72)
            .opacity(0.9)

            // Drop hint
            if isTargeted {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(Theme.accentEnd)
                    Text("Drop to ferry")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                }
            }

            // Completed badge
            if task?.status == .done {
                VStack {
                    Spacer()
                    Label("Ferry complete", systemImage: "checkmark.seal.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.statusComplete)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 12)
                }
            }
        }
        .frame(width: 170, height: 220)
        .scaleEffect(isTargeted ? 1.05 : 1)
        .shadow(
            color: (isTargeted || (task?.isActive ?? false))
                ? Theme.accentStart.opacity(pulse ? 0.75 : 0.35)
                : .clear,
            radius: isTargeted || (task?.isActive ?? false) ? 22 : 0
        )
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    /// The filling core: base usage + landed bytes, ghost band above.
    private var capacityCore: some View {
        GeometryReader { geo in
            let inset: CGFloat = 16
            let coreHeight = geo.size.height - inset * 2
            ZStack(alignment: .bottom) {
                // Track
                RoundedRectangle(cornerRadius: 8)
                    .fill(Theme.track)
                    .frame(height: coreHeight)

                // Ghost band (remaining in flight)
                if ghostFraction > 0.001 {
                    Rectangle()
                        .fill(Theme.accentEnd.opacity(0.22))
                        .frame(height: coreHeight * CGFloat(ghostFraction))
                        .offset(y: -coreHeight * CGFloat(fillFraction))
                }

                // Landed fill
                RoundedRectangle(cornerRadius: 8)
                    .fill(Theme.accentGradient)
                    .frame(height: max(6, coreHeight * CGFloat(fillFraction)))
            }
            .frame(width: geo.size.width - inset * 2)
            .padding(.horizontal, inset)
            .padding(.vertical, inset)
        }
    }

    private func activeLine(_ task: TransferTaskState) -> String {
        var parts: [String] = []
        if task.speedBytesPerSec > 0 {
            parts.append("\(SizeFormat.string(Int64(task.speedBytesPerSec)))/s")
        }
        if let eta = task.etaSeconds, eta > 0 {
            let minutes = Int(eta) / 60
            let seconds = Int(eta) % 60
            parts.append(minutes > 0
                         ? "\(minutes)m \(seconds)s left"
                         : "\(seconds)s left")
        }
        parts.append("\(task.filesDone)/\(task.files.count) files")
        return parts.joined(separator: " · ")
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        var ids: [String] = []
        let group = DispatchGroup()
        let collection = DispatchQueue(label: "weightroom.ferry.drop")
        for provider in providers {
            group.enter()
            provider.loadObject(ofClass: String.self) { object, _ in
                collection.async {
                    if let id = object as? String { ids.append(id) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            onDropModels(ids)
        }
    }
}

// MARK: - Transfer task row

/// Compact live row for one ferry task (speed, ETA, progress, cancel/dismiss).
struct TransferTaskRow: View {
    @Environment(LibraryStore.self) private var store
    let task: TransferTaskState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon)
                .foregroundStyle(statusColor)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.volumeName)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(statusText)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                ProgressView(value: task.progress)
                    .tint(task.status == .failed ? Theme.statusBroken : Theme.accentStart)
                if let message = task.message {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(task.status == .failed ? Theme.statusBroken : Theme.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if task.isActive {
                Button("Cancel") {
                    store.cancelTransfer(task.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if task.status == .done {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [task.volumeURL.appendingPathComponent("Weightroom Ferry")]
                    )
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.plain)
                .help("Reveal on drive")
                Button("Done") {
                    store.dismissTransfer(task.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Dismiss") {
                    store.dismissTransfer(task.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10).stroke(Theme.cardBorder, lineWidth: 1)
        )
    }

    private var statusIcon: String {
        switch task.status {
        case .queued: "clock"
        case .copying: "arrow.down.doc.fill"
        case .done: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .cancelled: "xmark.circle"
        }
    }

    private var statusColor: Color {
        switch task.status {
        case .queued: Theme.textSecondary
        case .copying: Theme.accentEnd
        case .done: Theme.statusComplete
        case .failed: Theme.statusBroken
        case .cancelled: Theme.textTertiary
        }
    }

    private var statusText: String {
        switch task.status {
        case .queued:
            return "Queued"
        case .copying:
            if task.speedBytesPerSec > 0 {
                return "\(SizeFormat.string(Int64(task.speedBytesPerSec)))/s"
            }
            return "Copying…"
        case .done:
            return "Complete"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        }
    }
}

// MARK: - Sheet-level drop delegate

/// Adds dragged gallery cards (payload: record-id String) to the ferry set.
struct AddToFerrySetDrop: DropDelegate {
    let store: LibraryStore

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.text])
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        provider.loadObject(ofClass: String.self) { object, _ in
            DispatchQueue.main.async {
                if let id = object as? String,
                   store.records.contains(where: { $0.id == id }) {
                    store.addFerryRecord(id)
                }
            }
        }
        return true
    }
}

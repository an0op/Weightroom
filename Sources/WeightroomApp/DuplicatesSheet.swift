import SwiftUI
import WeightroomCore

/// "Duplicate Files" sheet: byte-identical copies across the library with
/// per-copy selection. Removal hands off to the standard removal flow
/// (trash toggle, in-use warning, large-removal confirmation, rescan).
struct DuplicatesSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Duplicate Files")
                    .font(.title3.bold())
                Text("Hashes files that share a size across your library. Hard links and shared Hugging Face blobs are never flagged.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if store.findingDuplicates {
                VStack(spacing: 10) {
                    ProgressView()
                    if let progress = store.duplicateHashProgress {
                        Text("Hashing same-size files… \(progress.done)/\(progress.total)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Hashing same-size files… this can take a while on large libraries.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else if store.duplicateGroups.isEmpty {
                ContentUnavailableView(
                    "No Duplicates Found",
                    systemImage: "checkmark.seal",
                    description: Text("No two files in your library share identical content."))
            } else {
                let wasted = store.duplicateGroups.reduce(Int64(0)) { $0 + $1.wastedBytes }
                LabeledContent("Duplicate groups", value: "\(store.duplicateGroups.count)")
                LabeledContent("Reclaimable", value: SizeFormat.string(wasted))
                    .foregroundStyle(.orange)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(store.duplicateGroups) { group in
                            groupRow(group)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }

            Divider()
            HStack {
                Button("Scan Again") {
                    Task { await store.findDuplicates() }
                }
                .disabled(store.findingDuplicates)
                Spacer()
                Button("Remove \(store.selectedDuplicateRecords.count) Selected…", role: .destructive) {
                    store.removeSelectedDuplicates()
                }
                .disabled(store.selectedDuplicateRecords.isEmpty || store.findingDuplicates)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(20)
        .frame(width: 640)
        .task {
            if store.duplicateGroups.isEmpty && !store.findingDuplicates {
                await store.findDuplicates()
            }
        }
    }

    @ViewBuilder
    private func groupRow(_ group: DuplicatesFinder.Group) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(SizeFormat.string(group.logicalBytes))
                    .font(.callout.bold())
                Text("×\(group.instances.count)")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(SizeFormat.string(group.wastedBytes)) wasted")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            ForEach(Array(group.instances.enumerated()), id: \.element.id) { position, instance in
                instanceRow(instance, isKeeper: position == 0)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func instanceRow(_ instance: DuplicatesFinder.Instance, isKeeper: Bool) -> some View {
        HStack(spacing: 8) {
            if isKeeper {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(.green)
                    .help("Recommended keeper")
            } else if store.removableRecord(for: instance) != nil {
                Button {
                    store.toggleDuplicateSelection(instance)
                } label: {
                    Image(systemName: store.duplicateSelection.contains(instance.path.path)
                          ? "checkmark.circle.fill" : "circle")
                }
                .buttonStyle(.plain)
                .help("Select for removal")
            } else {
                Image(systemName: "lock")
                    .foregroundStyle(.tertiary)
                    .help("Part of a multi-file record — remove it from the Library instead")
            }
            Text(instance.source.label)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.tertiary, in: Capsule())
            Text(instance.path.path)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }
}

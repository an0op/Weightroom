import SwiftUI
import WeightroomCore

/// "Discover Model Stores" sheet: sweep the disk for weight files by
/// extension and offer to register what it finds as folder sources.
struct DiscoverStoresSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Discover Model Stores")
                        .font(.title3.bold())
                    Text("Sweeps for .gguf / .safetensors / .npz / .onnx / .pt / big .bin files above 50 MB, outside Ollama, Hugging Face, and registered folders.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if store.discoveringStores {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Sweeping the disk… this can take a minute on large volumes.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else if store.discoveredStores.isEmpty {
                ContentUnavailableView(
                    "No Stores Found",
                    systemImage: "magnifyingglass",
                    description: Text("No unregistered weight files above the size threshold."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(store.discoveredStores) { candidate in
                            candidateRow(candidate)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }

            Divider()
            HStack {
                Button("Discover Again") {
                    Task { await store.discoverStores() }
                }
                .disabled(store.discoveringStores)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            if store.discoveredStores.isEmpty && !store.discoveringStores {
                await store.discoverStores()
            }
        }
    }

    private func candidateRow(_ candidate: ModelStoreDiscovery.Candidate) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.path.path)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 4) {
                    Text("\(candidate.weightFileCount) weight file\(candidate.weightFileCount == 1 ? "" : "s")")
                    Text("·")
                    ForEach(candidate.extensions, id: \.self) { ext in
                        Chip(text: ext, color: Theme.textSecondary)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(SizeFormat.string(candidate.totalBytes))
                .font(.callout.weight(.medium))
                .monospacedDigit()
            Button("Add") {
                let url = candidate.path
                store.dismissDiscoveredStore(candidate)
                Task { await store.addFolderSource(url: url) }
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accentStart)
            .controlSize(.small)
        }
        .padding(10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Theme.cardBorder, lineWidth: 1)
        )
    }
}
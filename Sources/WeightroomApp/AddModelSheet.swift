import SwiftUI
import WeightroomCore

/// "Add Model" sheet: pull from Ollama or download from Hugging Face,
/// plus a live list of download tasks.
struct AddModelSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var ollamaName = ""
    @State private var hfRepo = ""
    @State private var bulkList = ""
    @State private var showVariantBrowser = false

    var body: some View {
        @Bindable var store = store

        VStack(alignment: .leading, spacing: 16) {
            Text("Add a Model")
                .font(.title3.bold())

            // MARK: Ollama
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Ollama", systemImage: "terminal")
                        .font(.headline)
                    Spacer()
                    Circle()
                        .fill(store.ollamaDaemonUp ? Color.green : Color.red)
                        .frame(width: 7, height: 7)
                    Text(store.ollamaDaemonUp ? "daemon running" : "daemon not reachable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    TextField("model name, e.g. qwen3:8b", text: $ollamaName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submitOllama() }
                    Button("Pull") { submitOllama() }
                        .disabled(ollamaName.trimmingCharacters(in: .whitespaces).isEmpty)
                        .keyboardShortcut(.return, modifiers: [])
                }
            }

            // MARK: Hugging Face
            VStack(alignment: .leading, spacing: 6) {
                Label("Hugging Face", systemImage: "arrow.down.circle")
                    .font(.headline)
                HStack {
                    TextField("repo id, e.g. unsloth/Qwen4-35B-A3B-MLX-4bit", text: $hfRepo)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submitHF() }
                    Button("Download") { submitHF() }
                        .disabled(hfRepo.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                HStack {
                    Button("Browse all variants…") { showVariantBrowser = true }
                        .font(.caption)
                    Spacer()
                }
                Text("Downloads use the hf CLI into the standard HF cache.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // MARK: Local folder
            VStack(alignment: .leading, spacing: 6) {
                Label("Local Folder", systemImage: "folder")
                    .font(.headline)
                Button("Add Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    panel.prompt = "Scan Folder"
                    panel.message = "Choose a folder containing model weights (GGUF, safetensors, or MLX)."
                    if panel.runModal() == .OK, let url = panel.url {
                        dismiss()
                        Task { await store.addFolderSource(url: url) }
                    }
                }
                Text("Scans for GGUF files and safetensors/MLX weight folders.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // MARK: Bulk add
            VStack(alignment: .leading, spacing: 6) {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        TextEditor(text: $bulkList)
                            .font(.system(.caption, design: .monospaced))
                            .frame(height: 72)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(Theme.cardBorder, lineWidth: 1)
                            )
                        HStack {
                            Text("One per line — “org/repo” = Hugging Face, anything else = Ollama tag.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Queue All") {
                                let text = bulkList
                                bulkList = ""
                                Task { await store.addBulkDownloads(text: text) }
                            }
                            .disabled(bulkList.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Label("Bulk Add (paste a list)", systemImage: "list.bullet")
                        .font(.headline)
                }
            }

            Divider()

            // MARK: Task list
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Downloads").font(.headline)
                    Spacer()
                    if store.downloadTasks.contains(where: { !$0.isActive }) {
                        Button("Clear Finished") {
                            Task { await store.clearFinishedDownloads() }
                        }
                        .font(.caption)
                    }
                }
                if store.downloadTasks.isEmpty {
                    Text("No downloads yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.downloadTasks) { task in
                        DownloadRow(task: task) {
                            Task { await store.cancelDownload(id: task.id) }
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(20)
        .frame(width: 520)
        .sheet(isPresented: $showVariantBrowser) {
            VariantBrowserSheet()
        }
        .task {
            await store.checkOllamaDaemon()
            await store.refreshDownloadState()
            store.pollDownloads()
        }
    }

    private func submitOllama() {
        let name = ollamaName
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        ollamaName = ""
        Task { await store.addOllamaModel(name: name) }
    }

    private func submitHF() {
        let repo = hfRepo
        guard !repo.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        hfRepo = ""
        Task { await store.addHFModel(repo: repo) }
    }
}

struct DownloadRow: View {
    let task: DownloadTaskState
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: task.kind == .ollama ? "terminal" : "arrow.down.circle")
                    .foregroundStyle(.secondary)
                Text(task.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                statusText
                if task.isActive {
                    Button {
                        onCancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel")
                }
            }
            .font(.callout)

            switch task.status {
            case .queued:
                ProgressView(value: 0, total: 1).opacity(0.4)
                    .accessibilityLabel("Queued")
            case .running(let fraction, let done, let total, let speed):
                ProgressView(value: total != nil ? fraction : 0)
                    .overlay {
                        if total == nil {
                            ProgressView().controlSize(.small) // indeterminate
                        }
                    }
                HStack {
                    if let total, total > 0 {
                        Text("\(SizeFormat.string(done)) / \(SizeFormat.string(total))")
                    } else {
                        Text(SizeFormat.string(done))
                    }
                    if let speed, speed > 0 {
                        Text("· \(SizeFormat.string(Int64(speed)))/s")
                    }
                    Spacer()
                    Text("\(Int(fraction * 100))%")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            case .completed:
                EmptyView()
            case .failed(let reason):
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            case .cancelled:
                EmptyView()
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
    }

    @ViewBuilder
    private var statusText: some View {
        switch task.status {
        case .queued:
            Text("Queued").font(.caption).foregroundStyle(.secondary)
        case .running:
            Text("Downloading").font(.caption).foregroundStyle(.secondary)
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }
}
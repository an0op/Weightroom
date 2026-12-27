import SwiftUI
import WeightroomCore

/// Run a record through Ollama or a local llama.cpp server.
/// For llama.cpp, the server is started on demand and stopped when the
/// sheet closes. For Ollama, calls go straight to the daemon.
struct RunSheet: View {
    let record: ModelRecord
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var store

    @State private var options: [RunOption]
    @State private var selectedIndex = 0
    @State private var prompt = ""
    @State private var response = ""
    @State private var isRunning = false
    @State private var errorMessage: String?
    @State private var serverManager: LlamaCppServerManager?
    @State private var serverState: ServerState = .idle

    enum ServerState: Equatable {
        case idle
        case starting
        case running
    }

    init(record: ModelRecord) {
        self.record = record
        _options = State(initialValue: RunPlanner.options(for: record))
    }

    private var selectedOption: RunOption? {
        options.indices.contains(selectedIndex) ? options[selectedIndex] : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Run “\(record.displayName)”")
                .font(.title3.bold())

            if options.isEmpty {
                Text(RunPlanner.unavailabilityReason(for: record) ?? "Not runnable.")
                    .foregroundStyle(.secondary)
            } else {
                if options.count > 1 {
                    Picker("Engine", selection: $selectedIndex) {
                        ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                            Text("\(option.engine.label) · \(option.mode.label)").tag(index)
                        }
                    }
                    .pickerStyle(.segmented)
                } else if let option = selectedOption {
                    Text("\(option.engine.label) · \(option.mode.label)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if selectedOption?.engine == .mlxServer {
                    HStack {
                        Text("MLX server:").font(.caption).foregroundStyle(.secondary)
                        TextField("Base URL", text: Binding(
                            get: { store.mlxServerBaseURL },
                            set: { store.mlxServerBaseURL = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                    }
                }

                TextEditor(text: $prompt)
                    .frame(minHeight: 60)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
                    .overlay(alignment: .topLeading) {
                        if prompt.isEmpty {
                            Text("Prompt…").foregroundStyle(.tertiary).padding(6).allowsHitTesting(false)
                        }
                    }

                HStack {
                    Button("Run") {
                        Task { await runPrompt() }
                    }
                    .disabled(isRunning || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let option = selectedOption, option.engine == .llamaCpp {
                        Button(serverState == .running ? "Stop Server" : "Start Server") {
                            Task { await toggleServer() }
                        }
                        .disabled(serverState == .starting)
                    }
                    Spacer()
                    Button("Close") { dismiss() }
                }

                if serverState == .running, let manager = serverManager {
                    Label("Serving at \(manager.endpoint)", systemImage: "network")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if isRunning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Running…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !response.isEmpty {
                    ScrollView {
                        Text(response)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear {
            serverManager?.stop()
            serverManager = nil
        }
    }

    private func toggleServer() async {
        if serverState == .running {
            serverManager?.stop()
            serverManager = nil
            serverState = .idle
            return
        }
        guard let option = selectedOption, let gguf = option.ggufFile,
              let executable = EngineLocator.locate("llama-server") else {
            errorMessage = "llama-server executable not found."
            return
        }
        serverState = .starting
        errorMessage = nil
        let manager = LlamaCppServerManager(
            executable: executable,
            model: gguf,
            port: 8081,
            ctxSize: record.contextLength
        )
        serverManager = manager
        do {
            try await manager.start()
            serverState = .running
        } catch {
            errorMessage = error.localizedDescription
            serverState = .idle
            serverManager = nil
        }
    }

    private func runPrompt() async {
        guard let option = selectedOption else { return }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isRunning = true
        errorMessage = nil
        defer { isRunning = false }
        do {
            switch (option.engine, option.mode) {
            case (.ollama, .chat):
                guard let model = option.ollamaModel else { throw OllamaError.badResponse("no Ollama model") }
                response = try await OllamaClient().chat(
                    model: model,
                    messages: [["role": "user", "content": trimmed]]
                )
            case (.ollama, .embeddings):
                guard let model = option.ollamaModel else { throw OllamaError.badResponse("no Ollama model") }
                let vectors = try await OllamaClient().embed(model: model, inputs: [trimmed])
                guard let first = vectors.first else {
                    response = "No embedding returned."
                    return
                }
                let preview = first.prefix(8).map { String(format: "%.4f", $0) }.joined(separator: ", ")
                response = "Embedding: \(first.count) dimensions.\nFirst 8 values: \(preview)"
            case (.llamaCpp, .chat):
                var manager = serverManager
                if manager == nil || !manager!.isRunning {
                    guard let gguf = option.ggufFile,
                          let executable = EngineLocator.locate("llama-server") else {
                        throw LlamaCppError.executableNotFound("llama-server")
                    }
                    manager = LlamaCppServerManager(
                        executable: executable,
                        model: gguf,
                        port: 8081,
                        ctxSize: record.contextLength
                    )
                    serverManager = manager
                    try await manager!.start()
                    serverState = .running
                }
                response = try await manager!.chat(messages: [["role": "user", "content": trimmed]])
            case (.llamaCpp, .embeddings):
                response = "llama.cpp embeddings are not supported in this build."
            case (.mlxServer, .chat):
                guard let model = option.serverModel else {
                    throw OpenAICompatibleError.badResponse("no MLX server model id")
                }
                let baseURL = URL(string: store.mlxServerBaseURL) ?? OpenAICompatibleClient.defaultBaseURL
                response = try await OpenAICompatibleClient(baseURL: baseURL).chat(
                    model: model,
                    messages: [["role": "user", "content": trimmed]]
                )
            case (.mlxServer, .embeddings):
                response = "MLX server embeddings are not supported in this build."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

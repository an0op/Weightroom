import SwiftUI
import WeightroomCore

/// Convert a GGUF file into an Ollama model via `ollama create`.
struct ConvertSheet: View {
    let record: ModelRecord
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var store

    @State private var modelName: String
    @State private var isRunning = false
    @State private var errorMessage: String?
    @State private var resultMessage: String?

    init(record: ModelRecord) {
        self.record = record
        let input = ConvertPlanner.primaryGGUFFile(in: record)
        _modelName = State(initialValue: input.map { ConvertPlanner.modelName(for: $0) } ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Convert “\(record.displayName)” to Ollama")
                .font(.title3.bold())

            if let input = ConvertPlanner.primaryGGUFFile(in: record) {
                Text("Input: \(input.lastPathComponent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Ollama model name:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Model name", text: $modelName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 320)
            } else {
                Text("No GGUF file to convert.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Convert", role: .destructive) {
                    Task { await convert() }
                }
                .disabled(isRunning || modelName.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Creating Ollama model…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let resultMessage {
                Label(resultMessage, systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func convert() async {
        guard let input = ConvertPlanner.primaryGGUFFile(in: record),
              let executable = EngineLocator.locate("ollama") else {
            errorMessage = "ollama executable not found."
            return
        }
        isRunning = true
        errorMessage = nil
        resultMessage = nil
        defer { isRunning = false }
        do {
            let plan = ConvertPlanner.makePlan(gguf: input, modelName: modelName.trimmingCharacters(in: .whitespaces))
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("weightroom-convert-\(UUID().uuidString)", isDirectory: true)
            try ConvertRunner.run(executable: executable, plan: plan, workDirectory: workDir)
            resultMessage = "Created Ollama model “\(plan.modelName)”. Source untouched."
            await store.rescan()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

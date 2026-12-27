import SwiftUI
import WeightroomCore

/// Quantize a single GGUF file to a smaller quantization type.
/// The source file is never modified; the output is a sibling
/// `<base>-<TYPE>.gguf`, and an existing output refuses the job.
struct QuantizeSheet: View {
    let record: ModelRecord
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var store

    @State private var selectedType: QuantType = .q4KM
    @State private var isRunning = false
    @State private var errorMessage: String?
    @State private var resultMessage: String?

    /// First non-mmproj GGUF file of the record, sorted by name.
    private var inputFile: URL? {
        record.files
            .filter { $0.path.pathExtension.lowercased() == "gguf" }
            .filter { !$0.path.lastPathComponent.lowercased().hasPrefix("mmproj") }
            .sorted { $0.path.lastPathComponent < $1.path.lastPathComponent }
            .first?.path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Quantize “\(record.displayName)”")
                .font(.title3.bold())

            if let input = inputFile {
                Text("Input: \(input.lastPathComponent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Target quantization", selection: $selectedType) {
                    ForEach(QuantType.allCases, id: \.self) { type in
                        Text(type.label).tag(type)
                    }
                }
                .pickerStyle(.menu)
                Text("Output: \(QuantizePlanner.outputURL(for: input, type: selectedType).lastPathComponent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No GGUF file to quantize.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Quantize", role: .destructive) {
                    Task { await quantize() }
                }
                .disabled(isRunning || inputFile == nil)
            }

            if isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Quantizing…").font(.caption).foregroundStyle(.secondary)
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

    private func quantize() async {
        guard let input = inputFile, let executable = EngineLocator.locate("llama-quantize") else {
            errorMessage = "llama-quantize executable not found."
            return
        }
        isRunning = true
        errorMessage = nil
        resultMessage = nil
        defer { isRunning = false }
        do {
            let plan = try QuantizePlanner.plan(input: input, type: selectedType)
            let output = try QuantizeRunner.run(executable: executable, plan: plan)
            resultMessage = "Wrote \(output.lastPathComponent). Source untouched."
            await store.rescan()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

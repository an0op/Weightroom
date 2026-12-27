import SwiftUI
import AppKit
import WeightroomCore

/// Convert an HF safetensors record to GGUF with llama.cpp's
/// `convert_hf_to_gguf.py`, using a prepared Python toolchain.
struct HFConvertSheet: View {
    let record: ModelRecord
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var store

    @State private var outtype: HFOutType = .f16
    @State private var outputDirectory: URL?
    @State private var phase: Phase = .idle
    @State private var errorMessage: String?
    @State private var resultMessage: String?

    enum Phase: Equatable {
        case idle
        case preparing
        case converting
        case done
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Convert “\(record.displayName)” to GGUF")
                .font(.title3.bold())
            Text("Input: \(record.rootPath.lastPathComponent)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Output precision", selection: $outtype) {
                ForEach(HFOutType.allCases, id: \.self) { type in
                    Text(type.label).tag(type)
                }
            }
            .pickerStyle(.segmented)
            HStack {
                Button("Choose output folder…") { pickOutputDirectory() }
                Text(outputDirectory?.path ?? "Default: Application Support/Weightroom/converted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button(phase == .preparing ? "Preparing tools…" : phase == .converting ? "Converting…" : "Convert") {
                    Task { await convert() }
                }
                .disabled(phase == .preparing || phase == .converting)
            }
            if phase == .preparing || phase == .converting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(phase == .preparing ? "Preparing Python toolchain (first run downloads ~1 GB)…" : "Converting…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
        .frame(width: 520)
    }

    private func pickOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose Output Folder"
        if panel.runModal() == .OK, let url = panel.url {
            outputDirectory = url
        }
    }

    private func convert() async {
        guard let uv = EngineLocator.locate("uv") else {
            errorMessage = "uv executable not found (required for the Python toolchain)."
            return
        }
        let toolsRoot = ModelPaths.appSupport.appendingPathComponent("tools", isDirectory: true)
        let outputDir = outputDirectory ?? ModelPaths.appSupport.appendingPathComponent("converted", isDirectory: true)
        let plan = HFConvertPlanner.makePlan(record: record, outtype: outtype, outputDirectory: outputDir)
        errorMessage = nil
        resultMessage = nil
        phase = .preparing
        do {
            let tools = try await Task.detached {
                try ConverterToolchain.prepare(toolsRoot: toolsRoot, uv: uv)
            }.value
            phase = .converting
            let output = try await Task.detached {
                try ConverterToolchain.convert(tools: tools, plan: plan)
            }.value
            resultMessage = "Wrote \(output.lastPathComponent). Source untouched."
            phase = .done
            await store.rescan()
        } catch {
            errorMessage = error.localizedDescription
            phase = .idle
        }
    }
}

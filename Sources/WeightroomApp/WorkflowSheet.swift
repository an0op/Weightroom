import SwiftUI
import AppKit
import WeightroomCore

/// Run a user-supplied ComfyUI workflow (API-format JSON) with this
/// record's checkpoint substituted in, then save the produced images
/// under ~/Pictures/Weightroom.
struct WorkflowSheet: View {
    let record: ModelRecord
    @Environment(\.dismiss) private var dismiss

    @State private var workflowURL: URL?
    @State private var checkpointName: String
    @State private var isRunning = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var savedPaths: [String] = []

    init(record: ModelRecord) {
        self.record = record
        _checkpointName = State(initialValue: record.files.first?.path.lastPathComponent ?? record.displayName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Run workflow with “\(record.displayName)”")
                .font(.title3.bold())

            HStack {
                Button("Choose workflow JSON…") { pickWorkflow() }
                if let workflowURL {
                    Text(workflowURL.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Checkpoint:")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("ckpt_name", text: $checkpointName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Run workflow", role: .destructive) {
                    Task { await runWorkflow() }
                }
                .disabled(isRunning || workflowURL == nil)
            }

            if isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(statusMessage ?? "Running…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !savedPaths.isEmpty {
                ForEach(savedPaths, id: \.self) { path in
                    Label("Saved \(path)", systemImage: "photo")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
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

    private func pickWorkflow() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Choose Workflow"
        panel.message = "Choose a ComfyUI workflow in API format (node id → class_type/inputs)."
        if panel.runModal() == .OK, let url = panel.url {
            workflowURL = url
            errorMessage = nil
        }
    }

    private func runWorkflow() async {
        guard let workflowURL,
              let data = try? Data(contentsOf: workflowURL),
              let workflow = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            errorMessage = "Could not read the workflow JSON."
            return
        }
        guard ComfyUIDetector.detect() != nil else {
            errorMessage = "No ComfyUI install detected. Install ComfyUI and start its server first."
            return
        }
        isRunning = true
        statusMessage = "Queued…"
        errorMessage = nil
        savedPaths = []
        defer { isRunning = false }
        do {
            let client = ComfyUIClient()
            let substituted = ComfyUIClient.substituteCheckpoint(workflow: workflow, checkpointName: checkpointName)
            let promptID = try await client.queuePrompt(workflow: substituted)
            statusMessage = "Running (prompt \(promptID))…"
            let images = try await client.waitForOutputs(promptID: promptID)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let outDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/Weightroom/\(stamp)", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            for image in images {
                let bytes = try await client.downloadImage(image)
                let target = outDir.appendingPathComponent(image.filename)
                try bytes.write(to: target)
                savedPaths.append(target.path)
            }
            statusMessage = "Done."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

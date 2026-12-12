import SwiftUI
import AppKit
import UniformTypeIdentifiers
import WeightroomCore

/// "Doctor" sheet: system health checks plus per-model run-parameter advice
/// (memory verdict, KV-cache cost, largest context that fits, copyable
/// runner snippet). Checks and math live in WeightroomCore; this view only
/// renders store state.
struct DoctorSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Doctor")
                    .font(.title3.bold())
                Text("System health checks and per-model run parameters for this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if store.runningDoctor {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Running checks…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        healthSection
                        Divider()
                        parametersSection
                        disclaimer
                    }
                }
                .frame(maxHeight: 460)
            }

            Divider()
            HStack {
                Button("Run Again") {
                    Task { await store.runDoctor() }
                }
                .disabled(store.runningDoctor)
                Button("Export diagnostics…") {
                    exportDiagnostics()
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(20)
        .frame(width: 680)
        .task {
            if store.doctorFindings.isEmpty && !store.runningDoctor {
                await store.runDoctor()
            }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var healthSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("System health")
                .font(.headline)
            if store.doctorFindings.isEmpty {
                Text("Run the doctor to check daemon, CLI, and disk health.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.doctorFindings) { finding in
                    findingRow(finding)
                }
            }
        }
    }

    @ViewBuilder
    private var parametersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Model parameters")
                .font(.headline)
            if store.modelAdvice.isEmpty {
                Text("No complete models to assess yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.modelAdvice) { advice in
                    adviceRow(advice)
                }
            }
        }
    }

    private var disclaimer: some View {
        Text("KV estimates assume an F16 cache and a 70%-of-RAM budget. Other apps share that memory, compute buffers grow with context, and Ollama multiplies KV usage by OLLAMA_NUM_PARALLEL (an int8 KV cache halves it). Hybrid-attention architectures cache less than shown — their numbers are upper bounds.")
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    // MARK: Rows

    @ViewBuilder
    private func findingRow(_ finding: DoctorFinding) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: severityIcon(finding))
                .foregroundStyle(severityColor(finding))
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.title)
                    .font(.callout.bold())
                Text(finding.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let fix = finding.fix {
                    Text(fix)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    @ViewBuilder
    private func adviceRow(_ advice: ModelParameters.Advice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(advice.displayName)
                    .font(.callout.bold())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(advice.source.label)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.tertiary, in: Capsule())
                Spacer()
                verdictPill(advice.verdict)
            }
            HStack(alignment: .top, spacing: 16) {
                metric("Loads", "~" + SizeFormat.string(advice.estimatedLoadMemory))
                if let kv = advice.kv {
                    metric("KV cache", kvMetric(kv))
                }
                if let recommended = advice.recommendedContext {
                    metric("Context", "\(recommended.formatted()) tokens")
                    if let snippet = advice.configSnippet {
                        Button {
                            copy(snippet.command)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.plain)
                        .help("Copy \(snippet.label): \(snippet.command)")
                    }
                } else if let exclusion = advice.exclusion {
                    Text(exclusion)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let reason = advice.contextUnavailableReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(.caption)
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Helpers

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.bold())
        }
    }

    private func kvMetric(_ kv: KVDimensions) -> String {
        let base = String(format: "%.0f KB/token", Double(kv.bytesPerToken) / 1024)
        return kv.isUpperBound ? base + " (upper bound)" : base
    }

    private func verdictPill(_ verdict: RunVerdict) -> some View {
        let color = verdictColor(verdict)
        return Text(verdict.label)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private func verdictColor(_ verdict: RunVerdict) -> Color {
        switch verdict {
        case .comfortable: return .green
        case .tight: return .orange
        case .willSwap: return .red
        }
    }

    private func severityIcon(_ finding: DoctorFinding) -> String {
        switch finding.severity {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return finding.id == "all-clear" ? "checkmark.circle.fill" : "info.circle.fill"
        }
    }

    private func severityColor(_ finding: DoctorFinding) -> Color {
        switch finding.severity {
        case .error: return .red
        case .warning: return .orange
        case .info: return finding.id == "all-clear" ? .green : .secondary
        }
    }

    private func copy(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    /// Save the in-memory diagnostics ring buffer to a text file for support.
    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let day = Date().formatted(.iso8601.year().month().day())
        panel.nameFieldStringValue = "Weightroom-diagnostics-\(day).txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try DiagnosticsLog.shared.exportText(appVersion: AppInfo.shortVersion)
                    .write(to: url, atomically: true, encoding: .utf8)
                DiagnosticsLog.shared.record("doctor", "Diagnostics exported to \(url.path)")
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not write diagnostics"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}

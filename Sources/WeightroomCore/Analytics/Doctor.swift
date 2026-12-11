import Foundation

/// One diagnostic result from `Doctor.runChecks`.
public struct DoctorFinding: Sendable, Identifiable, Hashable {
    public enum Severity: Int, Comparable, Sendable, Hashable {
        case info = 0
        case warning = 1
        case error = 2

        public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }

        public var label: String {
            switch self {
            case .info: return "Info"
            case .warning: return "Warning"
            case .error: return "Error"
            }
        }
    }

    public let id: String
    public let severity: Severity
    public let title: String
    public let detail: String
    /// Suggested remedy, shown as tertiary text.
    public let fix: String?

    public init(id: String, severity: Severity, title: String, detail: String, fix: String? = nil) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.fix = fix
    }
}

/// System-health checks behind the Doctor sheet. All IO (daemon pings, CLI
/// lookup, disk stats) happens in the app layer; results are passed in as
/// plain values so the whole check suite is pure and testable.
public enum Doctor {

    /// Free space below this makes any model load risky, quota or no quota.
    public static let criticalFreeBytes: Int64 = 5 * 1024 * 1024 * 1024

    public static func runChecks(
        ollamaDaemonUp: Bool,
        hfCLIPath: String?,
        volumeFreeBytes: Int64?,
        quotaMinFreeBytes: Int64?,
        quotaMaxModelsBytes: Int64?,
        attributedLibraryBytes: Int64,
        records: [ModelRecord],
        xetOrphanFiles: Int,
        xetOrphanBytes: Int64
    ) -> [DoctorFinding] {
        var findings: [DoctorFinding] = []

        if !ollamaDaemonUp {
            findings.append(DoctorFinding(
                id: "ollama-daemon", severity: .warning,
                title: "Ollama daemon unreachable",
                detail: "Ollama downloads and in-use detection need the daemon running.",
                fix: "Open Ollama or run `ollama serve`."))
        }

        if hfCLIPath == nil {
            findings.append(DoctorFinding(
                id: "hf-cli", severity: .warning,
                title: "Hugging Face CLI not found in common locations",
                detail: "HF downloads shell out to `hf` and will fail without it.",
                fix: "Install: pip install -U 'huggingface_hub[cli]'"))
        }

        if let free = volumeFreeBytes {
            if free < criticalFreeBytes {
                findings.append(DoctorFinding(
                    id: "disk-critical", severity: .error,
                    title: "Critically low disk space",
                    detail: "Only \(SizeFormat.string(free)) free — model downloads and swap may fail.",
                    fix: "Free space or remove models you no longer need."))
            } else if let floor = quotaMinFreeBytes, free < floor {
                findings.append(DoctorFinding(
                    id: "disk-quota", severity: .warning,
                    title: "Volume free space below your quota floor",
                    detail: "\(SizeFormat.string(free)) free is under the \(SizeFormat.string(floor)) floor.",
                    fix: "Raise the floor in settings or clean up the library."))
            }
        }

        if let maxModels = quotaMaxModelsBytes, attributedLibraryBytes > maxModels {
            findings.append(DoctorFinding(
                id: "library-quota", severity: .warning,
                title: "Library exceeds size quota",
                detail: "\(SizeFormat.string(attributedLibraryBytes)) attributed vs \(SizeFormat.string(maxModels)) quota.",
                fix: "Remove models or raise the quota."))
        }

        let incomplete = records.filter { record in
            switch record.status {
            case .partial, .broken: return true
            default: return false
            }
        }
        if !incomplete.isEmpty {
            let bytes = incomplete.reduce(Int64(0)) { $0 + $1.totalBytes }
            let names = incomplete.prefix(3).map(\.displayName).joined(separator: ", ")
            let more = incomplete.count > 3 ? " +\(incomplete.count - 3) more" : ""
            findings.append(DoctorFinding(
                id: "incomplete-models", severity: .info,
                title: "\(incomplete.count) incomplete or broken download\(incomplete.count == 1 ? "" : "s") — \(SizeFormat.string(bytes)) reclaimable",
                detail: names + more,
                fix: "Delete or resume them from the Library."))
        }

        if xetOrphanFiles > 0 {
            findings.append(DoctorFinding(
                id: "xet-orphans", severity: .info,
                title: "\(xetOrphanFiles) orphaned Xet blob\(xetOrphanFiles == 1 ? "" : "s") (\(SizeFormat.string(xetOrphanBytes)))",
                detail: "Shared Hugging Face CAS-store files no cached model references.",
                fix: "Clean from the Overview reclaimable card."))
        }

        if findings.isEmpty {
            findings.append(DoctorFinding(
                id: "all-clear", severity: .info,
                title: "All checks passed",
                detail: "Daemon, CLI, disk headroom, downloads, and the CAS store all look healthy."))
        }
        return findings
    }
}

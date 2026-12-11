import Foundation

/// Machine memory profile used to judge whether a model fits on this Mac.
public struct HardwareProfile: Sendable {
    /// Total physical RAM in bytes.
    public let physicalMemory: Int64
    /// RAM realistically available to user processes. macOS plus other
    /// apps want headroom, so we budget 70% of physical.
    public let usableMemory: Int64

    public init(physicalMemory: Int64, usableMemory: Int64? = nil) {
        self.physicalMemory = physicalMemory
        self.usableMemory = usableMemory ?? Int64(Double(physicalMemory) * 0.70)
    }

    /// Profile of the machine this process runs on.
    public static func current() -> HardwareProfile {
        HardwareProfile(physicalMemory: Int64(ProcessInfo.processInfo.physicalMemory))
    }
}

/// How a model is expected to behave on a given profile.
public enum RunVerdict: String, Sendable, Comparable, CaseIterable {
    /// Weights + overhead fit with room for context and the OS.
    case comfortable
    /// Fits, but long contexts or other apps will push memory pressure.
    case tight
    /// Larger than usable memory — will compress/swap heavily.
    case willSwap

    private var rank: Int {
        switch self {
        case .comfortable: return 0
        case .tight: return 1
        case .willSwap: return 2
        }
    }

    public static func < (lhs: RunVerdict, rhs: RunVerdict) -> Bool {
        lhs.rank < rhs.rank
    }

    public var label: String {
        switch self {
        case .comfortable: return "Runs well"
        case .tight: return "Tight fit"
        case .willSwap: return "Will swap"
        }
    }
}

/// Fitness of one model against one profile.
public struct ModelFitness: Sendable, Identifiable {
    public let recordID: String
    public let displayName: String
    /// Weights + runtime overhead estimate.
    public let estimatedMemory: Int64
    public let verdict: RunVerdict

    public init(recordID: String, displayName: String,
                estimatedMemory: Int64, verdict: RunVerdict) {
        self.recordID = recordID
        self.displayName = displayName
        self.estimatedMemory = estimatedMemory
        self.verdict = verdict
    }

    public var id: String { recordID }
}

/// Heuristic "can I run it?" analysis. Not a benchmark — a memory-budget
/// estimate: weights dominate, and inference adds KV cache plus runtime
/// overhead on top.
public enum HardwareAdvisor {

    /// Runtime overhead factor applied to on-disk size (weights + buffers).
    /// KV-cache memory is accounted separately by ModelParameters advice.
    public static let overheadFactor = 1.15

    /// Estimated peak memory for loading a model of `totalBytes` on disk.
    public static func estimateMemory(totalBytes: Int64) -> Int64 {
        Int64(Double(totalBytes) * Double(overheadFactor))
    }

    /// Classify an estimated footprint against usable memory.
    public static func verdict(estimatedMemory: Int64, usableMemory: Int64) -> RunVerdict {
        guard usableMemory > 0 else { return .willSwap }
        let ratio = Double(estimatedMemory) / Double(usableMemory)
        if ratio > 0.85 { return .willSwap }
        if ratio > 0.50 { return .tight }
        return .comfortable
    }

    /// Assess every complete, non-empty model. Worst verdicts first, then
    /// largest models first.
    public static func assess(records: [ModelRecord],
                              profile: HardwareProfile = .current()) -> [ModelFitness] {
        let results = records.compactMap { record -> ModelFitness? in
            guard record.status.isComplete, record.totalBytes > 0 else { return nil }
            let estimated = estimateMemory(totalBytes: record.totalBytes)
            return ModelFitness(
                recordID: record.id,
                displayName: record.displayName,
                estimatedMemory: estimated,
                verdict: verdict(estimatedMemory: estimated, usableMemory: profile.usableMemory)
            )
        }
        return results.sorted { lhs, rhs in
            if lhs.verdict != rhs.verdict { return lhs.verdict > rhs.verdict }
            return lhs.estimatedMemory > rhs.estimatedMemory
        }
    }
}
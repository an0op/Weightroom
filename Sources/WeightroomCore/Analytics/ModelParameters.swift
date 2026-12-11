import Foundation

/// Architecture dimensions needed to estimate KV-cache memory per token.
///
/// Extraction looks up exact architecture-prefixed keys first (llama.cpp
/// convention: `\(general.architecture).block_count`) with a suffix-matching
/// fallback, and never invents values — when a model's metadata does not
/// publish the dimensions, `extract` returns nil and the UI says so.
public struct KVDimensions: Sendable, Hashable {
    /// Total transformer blocks.
    public let layerCount: Int
    /// Blocks that actually hold a KV cache. Equals layerCount for standard
    /// attention models; for hybrid (linear + full attention) architectures
    /// it is the subset implied by `full_attention_interval`.
    public let attentionLayers: Int
    public let headCountKV: Int
    /// Per-head key dimension (a.k.a. head_dim).
    public let headDim: Int
    /// True when the architecture is known to cache less than the naive
    /// per-token formula (hybrid attention, MLA, sliding window, SSM state).
    /// The computed number is then an upper bound — the error always leans
    /// toward "less context than actually fits", which is the safe direction.
    public let isUpperBound: Bool

    /// KV cache is stored as F16 by default in Ollama/llama.cpp/MLX unless
    /// configured otherwise; 2 bytes per element.
    public static let kvBytesPerElement: Int = 2

    /// K + V, every attention layer, every KV head, F16.
    /// Overflow-safe: `extract` bounds every dimension.
    public var bytesPerToken: Int {
        2 * attentionLayers * headCountKV * headDim * KVDimensions.kvBytesPerElement
    }
}

/// Turns model metadata (GGUF KVs or config.json scalars) into run-parameter
/// advice: expected load, KV-cache cost, and the largest context that fits
/// this machine's memory budget.
public enum ModelParameters {

    /// Advice for one model. `maxSafeContext == nil` means no context
    /// guidance — `contextUnavailableReason` says why.
    public struct Advice: Sendable, Identifiable {
        public let recordID: String
        public let displayName: String
        public let source: SourceKind
        public let format: ModelFormat
        public let onDiskBytes: Int64
        /// Weights + runtime overhead (HardwareAdvisor estimate).
        public let estimatedLoadMemory: Int64
        public let verdict: RunVerdict
        public let kv: KVDimensions?
        /// Memory headroom left for KV cache after loading the weights
        /// (negative means the weights alone do not fit the budget).
        public let kvBudget: Int64
        /// Largest context that fits the KV budget, rounded down to a
        /// multiple of 1024. nil when dims are unknown, the weights do not
        /// fit, or the remaining headroom is below `minimumContext`.
        public let maxSafeContext: Int?
        /// Why context advice is unavailable (nil when available).
        public let contextUnavailableReason: String?
        /// The model's trained/native context limit, when known.
        public let nativeContext: Int?
        /// Verdict-only display: vision towers, embedding models, draft
        /// layers — context advice does not apply to them.
        public let exclusion: String?
        /// min(maxSafeContext, nativeContext), or nil.
        public var recommendedContext: Int? {
            guard let maxSafeContext else { return nil }
            guard let nativeContext else { return maxSafeContext }
            return ModelParameters.roundedContext(min(maxSafeContext, nativeContext))
        }
        /// Runner-appropriate configuration line for the recommended
        /// context. nil when there is no advice or the format has no single
        /// canonical runner (transformers/safetensors repos run under many
        /// engines; no universal flag).
        public var configSnippet: (label: String, command: String)? {
            guard let recommendedContext, recommendedContext >= ModelParameters.minimumContext else { return nil }
            let n = recommendedContext
            if source == .ollama {
                return ("Ollama", "PARAMETER num_ctx \(n)")
            }
            switch format {
            case .mlx: return ("mlx_lm", "mlx_lm.server --max-kv-size \(n)")
            case .gguf, .ollamaGGUF: return ("llama.cpp", "-c \(n)")
            default: return nil
            }
        }
        public var id: String { recordID }
        public var isAuxiliary: Bool { exclusion != nil }
    }

    /// Below this, a context suggestion is not worth configuring.
    public static let minimumContext = 2048
    /// Contexts are offered as multiples of 1024.
    static let contextRounding = 1024

    /// Assesses every complete model. Worst verdicts first, then heaviest.
    public static func advise(
        records: [ModelRecord],
        profile: HardwareProfile = .current()
    ) -> [Advice] {
        let advices = records.compactMap { record -> Advice? in
            guard record.status.isComplete, record.totalBytes > 0 else { return nil }
            let estimated = HardwareAdvisor.estimateMemory(totalBytes: record.totalBytes)
            let verdict = HardwareAdvisor.verdict(estimatedMemory: estimated, usableMemory: profile.usableMemory)
            let kvBudget = profile.usableMemory - estimated

            let exclusion = Self.exclusionReason(for: record)
            let kv = exclusion == nil ? KVDimensions.extract(from: record.rawMetadata) : nil

            var maxSafeContext: Int?
            var reason: String?
            if exclusion == nil {
                if verdict == .willSwap {
                    // The weights alone do not fit the budget; a context
                    // number would contradict the verdict.
                    reason = "no headroom — weights alone exceed the memory budget"
                } else if let kv, kv.bytesPerToken > 0, kvBudget > 0 {
                    maxSafeContext = Self.roundedContext(Int(kvBudget / Int64(kv.bytesPerToken)))
                    if maxSafeContext == nil {
                        reason = "not enough headroom for a minimal context"
                    }
                } else {
                    reason = "architecture dimensions not published"
                }
            }

            return Advice(
                recordID: record.id,
                displayName: record.displayName,
                source: record.source,
                format: record.format,
                onDiskBytes: record.totalBytes,
                estimatedLoadMemory: estimated,
                verdict: verdict,
                kv: kv,
                kvBudget: kvBudget,
                maxSafeContext: maxSafeContext,
                contextUnavailableReason: reason,
                nativeContext: record.contextLength,
                exclusion: exclusion
            )
        }
        return advices.sorted { lhs, rhs in
            if lhs.verdict != rhs.verdict { return lhs.verdict > rhs.verdict }
            if lhs.estimatedLoadMemory != rhs.estimatedLoadMemory {
                return lhs.estimatedLoadMemory > rhs.estimatedLoadMemory
            }
            return lhs.displayName < rhs.displayName
        }
    }

    /// Rounds a token count down to a multiple of `contextRounding`; nil
    /// below `minimumContext` — never offer a context of 0 or a token or two.
    static func roundedContext(_ tokens: Int) -> Int? {
        guard tokens >= minimumContext else { return nil }
        return tokens / contextRounding * contextRounding
    }

    /// Vision towers, embedding models, and draft layers get verdict-only
    /// display. Signals in priority order: GGUF `general.type` KV, the
    /// Ollama capabilities list, CLIP architecture, then name heuristics
    /// (HF mmproj records may not carry a parseable header).
    static func exclusionReason(for record: ModelRecord) -> String? {
        if let type = record.rawMetadata["general.type"]?.lowercased(), type != "model" {
            return "not a chat model (general.type = \(type))"
        }
        if let capabilities = record.rawMetadata["capabilities"]?.lowercased(),
           capabilities.contains("embedding") {
            return "embedding model"
        }
        let architecture = (record.rawMetadata["general.architecture"] ?? record.architecture)?.lowercased()
        if architecture == "clip" {
            return "vision tower (CLIP)"
        }
        let name = record.displayName.lowercased()
        for hint in ["mmproj", "embed", "dflash", "drafter", "mtp"] where name.contains(hint) {
            return "auxiliary model (\(hint) in name)"
        }
        return nil
    }
}

// MARK: - Dimension extraction

extension KVDimensions {

    /// Bounds on parsed values: they come from downloaded files, and garbage
    /// must not overflow the arithmetic or produce absurd advice.
    static let maxLayers = 2048
    static let maxKVHeads = 4096
    static let maxHeadDim = 8192

    /// Sub-attention module fragments that must never be mistaken for the
    /// main attention's counters (suffix-fallback path only).
    static let excludedKeyFragments = ["indexer"]

    /// Extracts dimensions from a flat metadata dictionary (GGUF KVs or
    /// config.json scalars, including `text_config.`/`llm_config.` prefixed
    /// keys from multimodal configs). Returns nil when any dimension is
    /// missing or out of bounds — callers must not guess.
    public static func extract(from metadata: [String: String]) -> KVDimensions? {
        func parsed(_ raw: String?) -> Int? {
            guard let raw else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard let value = Int(trimmed), value > 0 else { return nil }
            return value
        }

        let arch = metadata["general.architecture"]?.trimmingCharacters(in: .whitespaces)

        /// Exact architecture-prefixed keys first (llama.cpp convention),
        /// then flat config.json names.
        func lookup(archSuffixes: [String], flatKeys: [String]) -> Int? {
            if let arch, !arch.isEmpty {
                for suffix in archSuffixes {
                    if let value = parsed(metadata["\(arch).\(suffix)"]) { return value }
                }
            }
            for key in flatKeys {
                if let value = parsed(metadata[key]) { return value }
            }
            return nil
        }

        let layers = lookup(
            archSuffixes: ["block_count", "layer_count"],
            flatKeys: ["num_hidden_layers", "n_layer",
                       "text_config.num_hidden_layers", "llm_config.num_hidden_layers"]
        ) ?? suffixFallback(metadata, suffixes: [".block_count", ".layer_count"])

        let headCount = lookup(
            archSuffixes: ["attention.head_count"],
            flatKeys: ["num_attention_heads",
                       "text_config.num_attention_heads", "llm_config.num_attention_heads"]
        ) ?? suffixFallback(metadata, suffixes: [".attention.head_count"])

        // llama.cpp default: no explicit KV head count means full attention.
        let kvHeads = lookup(
            archSuffixes: ["attention.head_count_kv"],
            flatKeys: ["num_key_value_heads",
                       "text_config.num_key_value_heads", "llm_config.num_key_value_heads"]
        ) ?? headCount

        var headDim = lookup(
            archSuffixes: ["attention.key_length"],
            flatKeys: ["head_dim", "text_config.head_dim", "llm_config.head_dim"]
        )
        if headDim == nil,
           let embedding = lookup(
            archSuffixes: ["embedding_length"],
            flatKeys: ["hidden_size", "text_config.hidden_size", "llm_config.hidden_size"]
           ),
           let heads = headCount, heads > 0, embedding % heads == 0 {
            headDim = embedding / heads
        }

        guard let layers, let kvHeads, let headDim,
              layers <= maxLayers, kvHeads <= maxKVHeads, headDim <= maxHeadDim
        else { return nil }

        // Hybrid architectures keep a KV cache in only a subset of blocks.
        var attentionLayers = layers
        var isUpperBound = false
        if let interval = lookup(
            archSuffixes: ["full_attention_interval"],
            flatKeys: ["full_attention_interval",
                       "text_config.full_attention_interval", "llm_config.full_attention_interval"]
        ), interval > 1 {
            attentionLayers = Int(ceil(Double(layers) / Double(interval)))
            isUpperBound = true
        }
        // Architectures known to cache less than the per-token formula
        // suggests (MLA, sliding window, SSM/recurrent state). The naive
        // number stays an upper bound — never presented as exact.
        if metadata.keys.contains(where: { key in
            key.contains("kv_lora_rank") || key.contains("sliding_window")
                || key.contains(".ssm") || key.contains("recurrent")
        }) {
            isUpperBound = true
        }

        return KVDimensions(
            layerCount: layers,
            attentionLayers: attentionLayers,
            headCountKV: kvHeads,
            headDim: headDim,
            isUpperBound: isUpperBound
        )
    }

    /// Suffix-match fallback for metadata without a usable `general.architecture`.
    /// Excludes sub-attention decoys (e.g. sparse-attention indexer counters
    /// that would otherwise sort ahead of the real keys).
    static func suffixFallback(_ metadata: [String: String], suffixes: [String]) -> Int? {
        let keys = metadata.keys.filter { key in
            guard !excludedKeyFragments.contains(where: { key.contains($0) }) else { return false }
            return suffixes.contains { key.hasSuffix($0) }
        }.sorted()
        for key in keys {
            if let value = Int(metadata[key]?.trimmingCharacters(in: .whitespaces) ?? ""), value > 0 {
                return value
            }
        }
        return nil
    }
}

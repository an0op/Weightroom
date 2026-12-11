import Foundation

/// Where a model record came from.
public enum SourceKind: String, Codable, Sendable, Hashable, Comparable, CaseIterable {
    case ollama
    case hfCache
    case folder

    public static func < (lhs: SourceKind, rhs: SourceKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .ollama: return "Ollama"
        case .hfCache: return "Hugging Face"
        case .folder: return "Local folder"
        }
    }
}

/// On-disk weight format.
public enum ModelFormat: String, Codable, Sendable, Hashable, Comparable, CaseIterable {
    case gguf
    case mlx
    case safetensors          // transformers (HF) layout
    case ollamaGGUF
    case ollamaSafetensors    // ollama split safetensors / MLX payloads
    case unknown

    public static func < (lhs: ModelFormat, rhs: ModelFormat) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .gguf: return "GGUF"
        case .mlx: return "MLX"
        case .safetensors: return "Transformers"
        case .ollamaGGUF: return "Ollama GGUF"
        case .ollamaSafetensors: return "Ollama ST/MLX"
        case .unknown: return "Unknown"
        }
    }
}

/// Health of a model on disk.
public enum ModelStatus: Codable, Sendable, Hashable {
    case complete
    case partial(missing: [String])
    case broken(reason: String)
    case empty

    public var label: String {
        switch self {
        case .complete: return "Complete"
        case .partial: return "Partial"
        case .broken: return "Broken"
        case .empty: return "Empty"
        }
    }

    public var isComplete: Bool {
        if case .complete = self { return true }
        return false
    }
}

/// Quantization label, e.g. "Q4_K_M", "4-bit (g64)", "BF16", "nvfp4".
public struct Quant: Codable, Sendable, Hashable {
    public var label: String
    public var bits: Double?

    public init(label: String, bits: Double? = nil) {
        self.label = label
        self.bits = bits
    }
}
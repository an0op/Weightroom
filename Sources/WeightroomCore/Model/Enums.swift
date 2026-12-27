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

/// What kind of AI asset a record is. Classification is heuristic
/// (tensor keys, architecture, file name, parent folders) and is
/// deliberately conservative: when nothing matches, `.unknown`.
public enum AssetKind: String, Codable, Sendable, Hashable, CaseIterable, Comparable {
    case llm
    case embedding
    case speechRecognition
    case imageGeneration
    case lora
    case vae
    case textEncoder
    case controlNet
    case upscaler
    case audio
    case vision
    case unknown

    public static func < (lhs: AssetKind, rhs: AssetKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .llm: return "LLM"
        case .embedding: return "Embedding"
        case .speechRecognition: return "Speech recognition"
        case .imageGeneration: return "Image generation"
        case .lora: return "LoRA"
        case .vae: return "VAE"
        case .textEncoder: return "Text encoder"
        case .controlNet: return "ControlNet"
        case .upscaler: return "Upscaler"
        case .audio: return "Audio"
        case .vision: return "Vision"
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
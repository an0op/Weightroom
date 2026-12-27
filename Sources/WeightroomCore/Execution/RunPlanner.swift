import Foundation

/// An engine that can run a record, plus what kind of run it supports.
public enum RunEngine: String, Codable, Sendable, Hashable, CaseIterable {
    case ollama
    case llamaCpp
    /// A local OpenAI-compatible MLX server (default 127.0.0.1:8000).
    case mlxServer

    public var label: String {
        switch self {
        case .ollama: return "Ollama"
        case .llamaCpp: return "llama.cpp"
        case .mlxServer: return "MLX server"
        }
    }
}

public struct RunOption: Sendable, Hashable {
    public let engine: RunEngine
    /// How this engine will be used: chat (LLM) or embeddings.
    public let mode: RunMode
    /// The GGUF file llama.cpp should load (nil for Ollama records).
    public let ggufFile: URL?
    /// The Ollama model name (nil for non-Ollama records).
    public let ollamaModel: String?
    /// The OpenAI-compatible model id (for the MLX server).
    public let serverModel: String?

    public init(engine: RunEngine, mode: RunMode, ggufFile: URL? = nil, ollamaModel: String? = nil, serverModel: String? = nil) {
        self.engine = engine
        self.mode = mode
        self.ggufFile = ggufFile
        self.ollamaModel = ollamaModel
        self.serverModel = serverModel
    }
}

public enum RunMode: String, Sendable, Hashable {
    case chat
    case embeddings

    public var label: String {
        switch self {
        case .chat: return "Chat"
        case .embeddings: return "Embeddings"
        }
    }
}

/// Decides, purely from a record, which engines can run it and why not
/// when none can. No process or network access — that lives in the
/// clients, so this is fully unit-testable.
public enum RunPlanner {

    /// Run options for a record, in preference order (Ollama first for
    /// Ollama records, llama.cpp for GGUF files on disk).
    public static func options(for record: ModelRecord) -> [RunOption] {
        var result: [RunOption] = []

        if record.source == .ollama {
            switch record.assetKind {
            case .embedding:
                result.append(RunOption(engine: .ollama, mode: .embeddings, ollamaModel: record.displayName))
            case .llm:
                result.append(RunOption(engine: .ollama, mode: .chat, ollamaModel: record.displayName))
            default:
                break
            }
        }

        // llama.cpp serves a single GGUF file. Skip mmproj projector
        // files — they assist a host model, they are not runnable.
        if record.assetKind == .llm, record.format == .gguf {
            let candidates = record.files
                .filter { $0.path.pathExtension.lowercased() == "gguf" }
                .filter { !$0.path.lastPathComponent.lowercased().hasPrefix("mmproj") }
                .sorted { $0.path.lastPathComponent < $1.path.lastPathComponent }
            if let first = candidates.first {
                result.append(RunOption(engine: .llamaCpp, mode: .chat, ggufFile: first.path))
            }
        }

        // MLX records run through a local OpenAI-compatible MLX server
        // when the record's display name is a repo-style id the server
        // can address (e.g. "mlx-community/Muse-Glimmer-1.5-30B-MLX-4bit").
        if record.assetKind == .llm, record.format == .mlx, record.displayName.contains("/") {
            result.append(RunOption(engine: .mlxServer, mode: .chat, serverModel: record.displayName))
        }

        return result
    }

    /// Human-readable reason a record cannot be run, for the UI.
    public static func unavailabilityReason(for record: ModelRecord) -> String? {
        if !options(for: record).isEmpty { return nil }
        switch record.assetKind {
        case .lora, .vae, .textEncoder, .controlNet, .upscaler, .imageGeneration, .vision:
            return "This asset is used by a host model — it isn't run directly."
        case .speechRecognition:
            return "Speech-recognition models aren't runnable yet."
        case .audio:
            return "Audio models aren't runnable yet."
        case .llm, .embedding:
            if record.format == .mlx {
                return "Needs a local MLX server serving this model by its repo id."
            }
            return "This format needs conversion to GGUF before it can run."
        case .unknown:
            return "This asset's kind couldn't be determined."
        }
    }
}

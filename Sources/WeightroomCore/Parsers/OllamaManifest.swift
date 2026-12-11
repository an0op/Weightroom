import Foundation

/// One layer/config descriptor inside an Ollama manifest.
public struct OllamaBlobDescriptor: Codable, Sendable, Hashable {
    public let mediaType: String?
    public let digest: String
    public let size: Int64
}

/// A tensor/asset layer in an Ollama manifest.
public struct OllamaLayer: Codable, Sendable, Hashable {
    public let mediaType: String?
    public let digest: String
    public let size: Int64
    /// Tensor name for split safetensors/MLX payloads (e.g. "model.layers.0.weight").
    public let name: String?
}

/// Parsed Ollama manifest (models/manifests/<host>/<ns>/<name>/<tag>).
public struct OllamaManifest: Codable, Sendable, Hashable {
    public let config: OllamaBlobDescriptor
    public let layers: [OllamaLayer]
}

/// Selected fields from an Ollama model config blob.
public struct OllamaModelConfig: Sendable {
    public var modelFormat: String?    // "safetensors" | "gguf"
    public var fileType: String?       // "nvfp4", "Q4_K_M", …
    public var modelType: String?
    public var renderer: String?
    public var parser: String?
    public var requires: String?
    public var architecture: String?
    public var families: [String]
    public var capabilities: [String]
    public var raw: [String: String]

    public init() {
        self.raw = [:]
        self.families = []
        self.capabilities = []
    }
}

public enum OllamaManifestParser {

    public static let modelLayerType = "application/vnd.ollama.image.model"
    public static let tensorLayerType = "application/vnd.ollama.image.tensor"

    public static func parseManifest(at url: URL) -> OllamaManifest? {
        guard let data = FileManager.default.contents(atPath: url.path),
              let manifest = try? JSONDecoder().decode(OllamaManifest.self, from: data)
        else { return nil }
        return manifest
    }

    /// "sha256:abc…" -> "sha256-abc…" (the on-disk blob filename).
    public static func blobFileName(forDigest digest: String) -> String {
        digest.replacingOccurrences(of: ":", with: "-")
    }

    /// Resolve a digest to its blob path inside an ollama models root.
    /// Tries the modern `sha256-<hex>` name and the legacy `sha256:<hex>` name.
    public static func blobURL(modelsRoot: URL, digest: String) -> URL? {
        let blobsDir = modelsRoot.appendingPathComponent("blobs", isDirectory: true)
        let modern = blobsDir.appendingPathComponent(blobFileName(forDigest: digest))
        if FileManager.default.fileExists(atPath: modern.path) { return modern }
        let legacy = blobsDir.appendingPathComponent(digest)
        if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        return nil
    }

    /// Parse an ollama config blob (JSON).
    public static func parseConfig(data: Data) -> OllamaModelConfig {
        var config = OllamaModelConfig()
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return config
        }
        config.modelFormat = object["model_format"] as? String
        config.fileType = object["file_type"] as? String
        config.modelType = object["model_type"] as? String
        config.renderer = object["renderer"] as? String
        config.parser = object["parser"] as? String
        config.requires = object["requires"] as? String
        config.architecture = object["architecture"] as? String

        if let families = object["model_families"] as? [String] {
            config.families = families
        } else if let family = object["model_family"] as? String, !family.isEmpty {
            config.families = [family]
        }
        if let caps = object["capabilities"] as? [String] {
            config.capabilities = caps
        }
        for (key, value) in object {
            switch value {
            case let s as String where !s.isEmpty: config.raw[key] = s
            case let n as NSNumber: config.raw[key] = n.stringValue
            case let arr as [String]: config.raw[key] = arr.joined(separator: ", ")
            default: break
            }
        }
        return config
    }

    /// Decide the on-disk format from layer media types + config model_format.
    public static func detectFormat(layers: [OllamaLayer], configFormat: String?) -> ModelFormat {
        if layers.contains(where: { $0.mediaType == modelLayerType }) { return .ollamaGGUF }
        if configFormat?.lowercased() == "gguf" { return .ollamaGGUF }
        if layers.contains(where: { $0.mediaType == tensorLayerType }) { return .ollamaSafetensors }
        if configFormat?.lowercased() == "safetensors" { return .ollamaSafetensors }
        return .unknown
    }
}
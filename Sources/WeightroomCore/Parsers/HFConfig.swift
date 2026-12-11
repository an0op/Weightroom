import Foundation

/// Selected fields from a Hugging Face `config.json`.
public struct HFModelConfig: Sendable {
    public var modelType: String?
    public var architectures: [String]
    public var torchDtype: String?
    public var quantBits: Double?
    public var quantGroupSize: Int?
    public var quantMethod: String?
    /// MLX quantization mode, e.g. "nvfp4", "affine".
    public var quantMode: String?
    public var hiddenSize: Int?
    public var numLayers: Int?
    public var maxPositionEmbeddings: Int?
    /// True when the config carries MLX-style quantization metadata.
    public var looksLikeMLX: Bool
    public var raw: [String: String]

    public init(
        modelType: String? = nil,
        architectures: [String] = [],
        torchDtype: String? = nil,
        quantBits: Double? = nil,
        quantGroupSize: Int? = nil,
        quantMethod: String? = nil,
        quantMode: String? = nil,
        hiddenSize: Int? = nil,
        numLayers: Int? = nil,
        maxPositionEmbeddings: Int? = nil,
        looksLikeMLX: Bool = false,
        raw: [String: String] = [:]
    ) {
        self.modelType = modelType
        self.architectures = architectures
        self.torchDtype = torchDtype
        self.quantBits = quantBits
        self.quantGroupSize = quantGroupSize
        self.quantMethod = quantMethod
        self.quantMode = quantMode
        self.hiddenSize = hiddenSize
        self.numLayers = numLayers
        self.maxPositionEmbeddings = maxPositionEmbeddings
        self.looksLikeMLX = looksLikeMLX
        self.raw = raw
    }
}

public enum HFConfigParser {

    /// Parse a `config.json` URL. Returns nil when the file is missing or unparsable.
    public static func parse(configURL: URL) -> HFModelConfig? {
        guard let data = FileManager.default.contents(atPath: configURL.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        var config = HFModelConfig()
        config.modelType = object["model_type"] as? String
        if let archs = object["architectures"] as? [String] {
            config.architectures = archs
        }
        config.torchDtype = (object["torch_dtype"] as? String)
            ?? ((object["dtype"] as? String))
        config.hiddenSize = (object["hidden_size"] as? NSNumber)?.intValue
        config.numLayers = (object["num_hidden_layers"] as? NSNumber)?.intValue
        config.maxPositionEmbeddings = (object["max_position_embeddings"] as? NSNumber)?.intValue

        // MLX puts quantization at the top level: {"quantization": {"bits": 4, "group_size": 64, "mode": "nvfp4"}}
        if let q = object["quantization"] as? [String: Any] {
            config.quantBits = (q["bits"] as? NSNumber)?.doubleValue
            config.quantGroupSize = (q["group_size"] as? NSNumber)?.intValue
            config.quantMode = q["mode"] as? String
            config.looksLikeMLX = true
        }

        // Transformers-style quantization_config (GPTQ/AWQ/bitsandbytes …),
        // also used by MLX converters with quant_method containing "mlx".
        if let q = object["quantization_config"] as? [String: Any] {
            config.quantBits = (q["bits"] as? NSNumber)?.doubleValue ?? config.quantBits
            config.quantGroupSize = (q["group_size"] as? NSNumber)?.intValue ?? config.quantGroupSize
            if let method = q["quant_method"] as? String {
                config.quantMethod = method
                if method.lowercased().contains("mlx") { config.looksLikeMLX = true }
            }
            if config.quantBits != nil && config.quantGroupSize != nil && config.quantMethod == nil {
                // bits + group_size without a method: classic MLX quantization signature.
                config.looksLikeMLX = true
            }
        }

        // Flattened raw view for the detail panel.
        for (key, value) in object {
            switch value {
            case let s as String: config.raw[key] = s
            case let n as NSNumber: config.raw[key] = n.stringValue
            case let b as Bool: config.raw[key] = b ? "true" : "false"
            default: break // skip arrays/dicts in the flat view
            }
        }
        return config
    }

    /// Parse YAML frontmatter from a README (first ~16 KB). Simple `key: value` lines only.
    public static func parseFrontmatter(readmeURL: URL) -> [String: String] {
        guard let handle = FileHandle(forReadingAtPath: readmeURL.path) else { return [:] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384),
              let text = String(data: data, encoding: .utf8)
        else { return [:] }

        var lines = text.components(separatedBy: .newlines)
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" else {
            return [:]
        }
        lines.removeFirst()

        var result: [String: String] = [:]
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty else { continue }
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            if value.hasPrefix("["), value.hasSuffix("]") {
                value = String(value.dropFirst().dropLast())
                    .components(separatedBy: ",")
                    .first?
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) ?? ""
            }
            if !value.isEmpty { result[key] = value }
        }
        return result
    }
}
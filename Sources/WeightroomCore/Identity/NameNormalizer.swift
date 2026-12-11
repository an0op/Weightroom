import Foundation

/// Normalizes model names into family keys so duplicates across formats
/// ("Qwen4-35B-A3B" as MLX-4bit, GGUF, Ollama tag, …) can be grouped.
public enum NameNormalizer {

    /// Tokens removed before grouping: format markers, quantization fragments,
    /// finetune/variant words. Deliberately conservative — grouping is a suggestion.
    static let noiseTokens: Set<String> = [
        // format / runtime markers
        "mlx", "gguf", "safetensors", "mlxml",
        // precision & quantization fragments
        "bf16", "fp16", "f16", "f32", "nvfp4", "fp8",
        "k", "m", "s", "l", "xs", "xxs",
        // finetune / variant / merge markers
        "turbo", "abliterated", "uncensored", "heretic", "instruct", "chat", "it",
        "dflash2", "dflash", "mtp", "optimized", "quality", "cowork", "fusion", "cold",
        "gsq", "rco", "oq6e", "looped", "adaptive",
    ]

    /// Normalized family key, e.g.
    /// "Qwen4-35B-A3B-MLX-4bit" -> "qwen4-35b-a3b"
    /// "qwen3.8:27b-mlx" (pre-joined as "qwen3.8-27b-mlx") -> "qwen3.8-27b"
    public static func familyKey(fromName name: String) -> String {
        let tokens = tokenize(name).filter { !isNoiseToken($0) }
        return tokens.joined(separator: "-")
    }

    static func tokenize(_ name: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in name.lowercased() {
            if ch.isLetter || ch.isNumber || ch == "." {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }
    }

    static func isNoiseToken(_ token: String) -> Bool {
        if noiseTokens.contains(token) { return true }
        // Quantization tokens: q4, q4_k_m splits into q4/k/m; iq2_m similar.
        if token.hasPrefix("iq"), token.count > 2 { return true }
        if token.count >= 2, token.hasPrefix("q"), token.dropFirst().first?.isNumber == true { return true }
        // Bit counts: 4bit, 6bit, 8bit.
        if token.hasSuffix("bit") { return true }
        return false
    }

    /// Human parameter label like "27B", "35B-A3B", "4.3-33B" parsed from a name.
    public static func paramLabel(fromName name: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"\d+(?:\.\d+)?[bBmM](?:-[aA]\d+[bBmM])?"#
        ) else { return nil }
        let range = NSRange(name.startIndex..., in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let captured = Range(match.range, in: name)
        else { return nil }
        return String(name[captured]).uppercased()
    }
}
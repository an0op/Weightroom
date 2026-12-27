import Foundation

/// Heuristic classification of a weight file / record into an `AssetKind`.
///
/// Signals, most specific first: safetensors tensor keys, ComfyUI-style
/// parent folder names, file name tokens, GGUF/Ollama architecture and
/// capabilities, then format fallback. Conservative: anything unmatched
/// is `.unknown` rather than guessed.
public enum AssetClassifier {

    public struct Input: Sendable {
        public var tensorKeys: [String]
        public var architecture: String?
        /// Base file name or display name (no path).
        public var fileName: String?
        /// Lowercased parent folder names, e.g. ["models", "loras"].
        public var pathComponents: [String]
        public var ollamaCapabilities: [String]
        public var ollamaFamilies: [String]
        public var format: ModelFormat

        public init(
            tensorKeys: [String] = [],
            architecture: String? = nil,
            fileName: String? = nil,
            pathComponents: [String] = [],
            ollamaCapabilities: [String] = [],
            ollamaFamilies: [String] = [],
            format: ModelFormat = .unknown
        ) {
            self.tensorKeys = tensorKeys
            self.architecture = architecture
            self.fileName = fileName
            self.pathComponents = pathComponents
            self.ollamaCapabilities = ollamaCapabilities
            self.ollamaFamilies = ollamaFamilies
            self.format = format
        }
    }

    /// Parent-folder names that name an asset kind in ComfyUI / diffusers
    /// layouts (models/{checkpoints,loras,VAE,text_encoders,controlnet,
    /// upscale_models,diffusion_models,embeddings}).
    static let folderKinds: [String: AssetKind] = [
        "loras": .lora,
        "lora": .lora,
        "vae": .vae,
        "vaes": .vae,
        "text_encoders": .textEncoder,
        "text_encoder": .textEncoder,
        "controlnet": .controlNet,
        "controlnets": .controlNet,
        "upscale_models": .upscaler,
        "upscalers": .upscaler,
        "upscale": .upscaler,
        "checkpoints": .imageGeneration,
        "diffusion_models": .imageGeneration,
        "diffusion": .imageGeneration,
        "embeddings": .embedding,
    ]

    public static func classify(_ input: Input) -> AssetKind {
        let keys = input.tensorKeys.map { $0.lowercased() }
        let hasKey: (String) -> Bool = { needle in keys.contains { $0.contains(needle) } }
        let name = (input.fileName ?? "").lowercased()
        let nameTokens = Set(name.split(whereSeparator: { "-_./ ".contains($0) }).map(String.init))
        let arch = (input.architecture ?? "").lowercased()
        let folders = input.pathComponents.map { $0.lowercased() }

        // --- Tensor-key signals (safetensors) ---
        if hasKey("lora_down") || hasKey("lora_up") || hasKey(".lora.") || hasKey("lora.") {
            return .lora
        }
        if hasKey("controlnet") || hasKey("control_net") {
            return .controlNet
        }
        if hasKey("vae.") || hasKey("first_stage_model.") || hasKey("first_stage_model") {
            return .vae
        }
        if hasKey("clip.") || hasKey("text_encoder.") || hasKey("t5.") {
            return .textEncoder
        }
        if hasKey("model.upscale") || hasKey(".upscale") || hasKey("upscale.weight") {
            return .upscaler
        }
        if hasKey("model.diffusion_model.") || hasKey("diffusion_model.") {
            return .imageGeneration
        }

        // --- Folder signals (ComfyUI / diffusers layouts) ---
        for folder in folders {
            if let kind = folderKinds[folder] { return kind }
        }

        // --- File-name signals ---
        if nameTokens.contains("lora") { return .lora }
        if name.contains("controlnet") { return .controlNet }
        if nameTokens.contains("vae") { return .vae }
        if name.contains("text_encoder") || name.contains("text-encoder") { return .textEncoder }
        if name.contains("upscale") || name.contains("esrgan") || name.contains("realesrgan") {
            return .upscaler
        }
        if name.hasPrefix("mmproj") || name.contains("mmproj") { return .vision }
        if name.contains("whisper") { return .speechRecognition }
        if name.contains("embed") && (name.contains("nomic") || arch.contains("bert")) {
            return .embedding
        }

        // --- Architecture / capability signals ---
        if input.ollamaCapabilities.contains(where: { $0.lowercased() == "embedding" }) {
            return .embedding
        }
        if arch.contains("whisper") || input.ollamaFamilies.contains(where: { $0.lowercased().contains("whisper") }) {
            return .speechRecognition
        }
        if arch.contains("nomic-bert") || arch.contains("bert") {
            return .embedding
        }
        if arch.contains("clip") { return .textEncoder }
        let diffusionArchitectures = ["stable-diffusion", "sdxl", "flux", "hunyuan", "wan", "stableaudio", "audioldm"]
        for candidate in diffusionArchitectures where arch.contains(candidate) {
            return candidate.contains("audio") ? .audio : .imageGeneration
        }
        if arch.contains("audio") { return .audio }

        // --- Format fallback ---
        switch input.format {
        case .gguf, .ollamaGGUF, .mlx, .ollamaSafetensors, .safetensors:
            // Opaque classic checkpoints are image-generation weights in
            // the ComfyUI ecosystem; other opaque containers stay unknown.
            return .llm
        case .unknown:
            // .ckpt / .pth / .pt / .onnx single files in a checkpoints
            // folder were already caught above; here only the extension
            // signal remains.
            if name.hasSuffix(".ckpt") || name.hasSuffix(".pth") || name.hasSuffix(".pt") {
                return .imageGeneration
            }
            return .unknown
        }
    }

    /// Convenience: build an Input from a URL's path components.
    public static func pathComponents(for url: URL) -> [String] {
        url.pathComponents.dropLast().map { $0.lowercased() }
    }
}

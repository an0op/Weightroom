import Testing
import Foundation
@testable import WeightroomCore

@Test func classifierTensorKeys() {
    // LoRA via tensor keys.
    #expect(AssetClassifier.classify(.init(tensorKeys: ["lora_down.weight", "lora_up.weight"], format: .safetensors)) == .lora)
    // VAE via first_stage_model keys.
    #expect(AssetClassifier.classify(.init(tensorKeys: ["first_stage_model.encoder.conv_in.weight"], format: .safetensors)) == .vae)
    // Diffusion checkpoint via model.diffusion_model keys.
    #expect(AssetClassifier.classify(.init(tensorKeys: ["model.diffusion_model.input_blocks.0.0.weight"], format: .safetensors)) == .imageGeneration)
    // Text encoder via clip keys.
    #expect(AssetClassifier.classify(.init(tensorKeys: ["clip.text_model.embeddings.token_embedding.weight"], format: .safetensors)) == .textEncoder)
    // ControlNet via controlnet keys.
    #expect(AssetClassifier.classify(.init(tensorKeys: ["controlnet_cond_in.weight"], format: .safetensors)) == .controlNet)
}

@Test func classifierFoldersAndNames() {
    // ComfyUI folder layout wins regardless of format.
    #expect(AssetClassifier.classify(.init(fileName: "my-lora.safetensors", pathComponents: ["comfyui", "models", "loras"], format: .safetensors)) == .lora)
    #expect(AssetClassifier.classify(.init(fileName: "vae-ft-mse.safetensors", pathComponents: ["comfyui", "models", "vae"], format: .safetensors)) == .vae)
    #expect(AssetClassifier.classify(.init(fileName: "clip_l.safetensors", pathComponents: ["comfyui", "models", "text_encoders"], format: .safetensors)) == .textEncoder)
    #expect(AssetClassifier.classify(.init(fileName: "x.safetensors", pathComponents: ["comfyui", "models", "upscale_models"], format: .safetensors)) == .upscaler)
    // Opaque checkpoint in a checkpoints folder is image generation.
    #expect(AssetClassifier.classify(.init(fileName: "model.ckpt", pathComponents: ["comfyui", "models", "checkpoints"], format: .unknown)) == .imageGeneration)
    // Opaque .pth with no folder signal is still a checkpoint.
    #expect(AssetClassifier.classify(.init(fileName: "dreamshaper.pth", format: .unknown)) == .imageGeneration)
    // mmproj is a vision projector.
    #expect(AssetClassifier.classify(.init(fileName: "mmproj-Qwen3.8-Flash-BF16.gguf", format: .gguf)) == .vision)
}

@Test func classifierArchitectureAndCapabilities() {
    // Whisper architecture -> speech recognition.
    #expect(AssetClassifier.classify(.init(architecture: "whisper", fileName: "ggml-base.bin", format: .gguf)) == .speechRecognition)
    // Ollama embedding capability wins.
    #expect(AssetClassifier.classify(.init(architecture: "nomic-bert", ollamaCapabilities: ["embedding"], format: .ollamaGGUF)) == .embedding)
    // Plain GGUF LLM architecture falls back to llm.
    #expect(AssetClassifier.classify(.init(architecture: "qwen3", fileName: "model-Q4_K_M.gguf", format: .gguf)) == .llm)
    // No signal at all stays unknown.
    #expect(AssetClassifier.classify(.init(format: .unknown)) == .unknown)
    #expect(AssetClassifier.classify(.init(fileName: "weights.bin", format: .unknown)) == .unknown)
}

@Test func classifierLoRANameToken() {
    #expect(AssetClassifier.classify(.init(fileName: "my-style-lora_v2.safetensors", format: .safetensors)) == .lora)
    // "alora" must not trigger the LoRA rule via substring alone.
    #expect(AssetClassifier.classify(.init(fileName: "alora-test.safetensors", format: .safetensors)) == .llm)
}

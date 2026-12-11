import Foundation

/// Resolves the default locations of model stores, honoring environment overrides.
public enum ModelPaths {

    public static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// Ollama models root (the folder containing `manifests/` and `blobs/`),
    /// honoring `$OLLAMA_MODELS`.
    public static var ollamaModelsRoot: URL {
        if let env = ProcessInfo.processInfo.environment["OLLAMA_MODELS"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return home.appendingPathComponent(".ollama/models", isDirectory: true)
    }

    /// Hugging Face hub cache directory, honoring `$HF_HUB_CACHE` then `$HF_HOME`.
    public static var hfHubRoot: URL {
        let env = ProcessInfo.processInfo.environment
        if let cache = env["HF_HUB_CACHE"], !cache.isEmpty {
            return URL(fileURLWithPath: cache, isDirectory: true)
        }
        if let hfHome = env["HF_HOME"], !hfHome.isEmpty {
            return URL(fileURLWithPath: hfHome, isDirectory: true)
                .appendingPathComponent("hub", isDirectory: true)
        }
        return home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    /// Where Weightroom keeps its own state (user metadata, scan cache, settings).
    public static var appSupport: URL {
        home.appendingPathComponent("Library/Application Support/Weightroom", isDirectory: true)
    }
}
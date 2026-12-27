import Foundation

/// A ComfyUI installation: a directory containing `main.py` and a
/// `models/` folder (the canonical layout).
public struct ComfyUIInstall: Sendable, Hashable {
    public let root: URL
    public var modelsRoot: URL { root.appendingPathComponent("models", isDirectory: true) }
}

/// Finds ComfyUI installs in the usual locations. Detection only —
/// Weightroom does not run ComfyUI workflows.
public enum ComfyUIDetector {

    /// Candidate install roots, in preference order.
    public static func candidateRoots(home: URL) -> [URL] {
        [
            home.appendingPathComponent("ComfyUI", isDirectory: true),
            home.appendingPathComponent("Documents/ComfyUI", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/ComfyUI", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/Comfy Desktop/ComfyUI", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/ComfyUI/ComfyUI", isDirectory: true),
        ]
    }

    /// True when `root` looks like a ComfyUI install.
    public static func isInstall(_ root: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: root.appendingPathComponent("main.py").path)
            && fileManager.fileExists(atPath: root.appendingPathComponent("models", isDirectory: true).path)
    }

    /// First candidate that is an install, or nil.
    public static func detect(home: URL? = nil, fileManager: FileManager = .default) -> ComfyUIInstall? {
        let roots = candidateRoots(home: home ?? FileManager.default.homeDirectoryForCurrentUser)
        for root in roots where isInstall(root, fileManager: fileManager) {
            return ComfyUIInstall(root: root)
        }
        return nil
    }
}

import Foundation

/// Locates external engine binaries (ollama, llama-server, …) without
/// spawning a shell. Searches Homebrew and /usr/local first, then the
/// directories on `$PATH`, in order.
public enum EngineLocator {

    public static var defaultSearchPaths: [URL] {
        var paths: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/sbin", isDirectory: true),
        ]
        if let path = ProcessInfo.processInfo.environment["PATH"], !path.isEmpty {
            for entry in path.split(separator: ":") {
                let url = URL(fileURLWithPath: String(entry), isDirectory: true)
                if !paths.contains(url) { paths.append(url) }
            }
        }
        return paths
    }

    /// First executable named `name` in `searchPaths`, or nil.
    public static func locate(
        _ name: String,
        searchPaths: [URL] = defaultSearchPaths,
        fileManager: FileManager = .default
    ) -> URL? {
        for directory in searchPaths {
            let candidate = directory.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  fileManager.isExecutableFile(atPath: candidate.path) else { continue }
            return candidate
        }
        return nil
    }
}

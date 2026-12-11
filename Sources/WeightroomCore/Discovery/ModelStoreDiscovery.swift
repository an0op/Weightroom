import Foundation

/// Finds model-weight stores anywhere on disk by sweeping for weight-file
/// extensions — the sure-shot signal every format must leave behind.
///
/// Used by the "Discover Stores…" feature: candidates are grouped by their
/// containing directory and offered for registration as folder sources.
public enum ModelStoreDiscovery {

    public struct Candidate: Sendable, Identifiable, Hashable {
        /// Directory holding the weight files.
        public let path: URL
        public let weightFileCount: Int
        public let totalBytes: Int64
        /// Distinct weight extensions found (for the UI label).
        public let extensions: [String]
        public var id: String { path.path }
    }

    /// Minimum file size to consider (bytes) — ignores thumbnails and junk.
    public static let minFileSizeBytes: Int64 = 50 * 1024 * 1024

    /// Weight extensions that mark a file as model data. "incomplete" covers
    /// interrupted HF-style downloads (`*.safetensors.incomplete`); bare
    /// "*.part" is deliberately excluded as too often non-model junk.
    public static let weightExtensions: Set<String> = [
        "gguf", "safetensors", "npz", "onnx", "pt", "pth",
        "ckpt", "h5", "tflite", "mlmodel", "litertlm", "bin",
        "strata", "incomplete",
    ]

    /// Directories whose contents are app noise, never user models.
    static let excludedDirNames: Set<String> = [
        ".git", "node_modules", ".build", "DerivedData",
    ]

    /// Paths that are already covered by dedicated sources or registries.
    /// Caller passes registered folder paths; Ollama/HF roots are always
    /// excluded.
    public static func candidates(
        roots: [URL],
        excluding coveredRoots: [URL]
    ) -> [Candidate] {
        var covered = coveredRoots.map { normalized($0) }
        covered.append(normalized(ModelPaths.ollamaModelsRoot))
        covered.append(normalized(ModelPaths.hfHubRoot))

        let hits = runFind(roots: roots, covered: covered)
        let grouped = groupByDirectory(hits)
        return collapseNested(grouped)
    }

    /// When one candidate directory contains another (e.g. `strata/models`
    /// and `strata/models/IQ3_S`), merge the nested store into its ancestor
    /// so the user registers the parent once.
    static func collapseNested(_ candidates: [Candidate]) -> [Candidate] {
        // Process parents before children so a single pass suffices.
        var kept: [Candidate] = []
        for candidate in candidates.sorted(by: { $0.path.path.count < $1.path.path.count }) {
            let path = candidate.path.path
            if let index = kept.lastIndex(where: { path.hasPrefix($0.path.path + "/") }) {
                let parent = kept[index]
                kept[index] = Candidate(
                    path: parent.path,
                    weightFileCount: parent.weightFileCount + candidate.weightFileCount,
                    totalBytes: parent.totalBytes + candidate.totalBytes,
                    extensions: Array(Set(parent.extensions + candidate.extensions))
                )
            } else {
                kept.append(candidate)
            }
        }
        return kept.sorted { $0.totalBytes > $1.totalBytes }
    }

    // MARK: Implementation

    static func normalized(_ url: URL) -> String {
        URL(fileURLWithPath: PathResolution.fullyResolved(url).path).path
    }

    /// Runs `find` for weight files above the size threshold, minus excluded
    /// directories and covered roots. Returns (fileURL, bytes).
    static func runFind(roots: [URL], covered: [String]) -> [(url: URL, bytes: Int64)] {
        var arguments: [String] = []
        for root in roots { arguments.append(normalized(root)) }

        // Prune noise directories.
        for name in excludedDirNames.sorted() {
            arguments += ["-name", name, "-prune", "-o"]
        }
        // Skip bundle internals.
        arguments += ["-name", "*.app", "-prune", "-o"]
        // The actual predicate: regular files with a weight extension, big.
        var extensionClauses: [String] = []
        for ext in weightExtensions.sorted() {
            extensionClauses += ["-name", "*.\(ext)", "-o"]
        }
        if extensionClauses.last == "-o" { extensionClauses.removeLast() }
        arguments += ["-type", "f", "(", ]
        arguments += extensionClauses
        arguments += [")", "-size", "+\(minFileSizeBytes / 1024 / 1024 - 1)M", "-print"]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/find")
        process.arguments = arguments
        // Suppress permission-denied noise.
        process.standardError = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let output = String(data: data, encoding: .utf8) else { return [] }
        var results: [(URL, Int64)] = []
        for line in output.split(separator: "\n") {
            let path = String(line)
            guard !path.isEmpty else { continue }
            let url = URL(fileURLWithPath: path)
            if covered.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { continue }
            let size = (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize.map { Int64($0) } ?? 0
            results.append((url, size))
        }
        return results
    }

    /// Group file hits by containing directory; a store = one directory.
    static func groupByDirectory(_ hits: [(url: URL, bytes: Int64)]) -> [Candidate] {
        var grouped: [String: (count: Int, bytes: Int64, exts: Set<String>)] = [:]
        for hit in hits {
            let dir = normalized(hit.url.deletingLastPathComponent())
            var entry = grouped[dir] ?? (count: 0, bytes: 0, exts: [])
            entry.count += 1
            entry.bytes += hit.bytes
            entry.exts.insert(hit.url.pathExtension.lowercased())
            grouped[dir] = entry
        }
        return grouped.map { dir, entry in
            Candidate(
                path: URL(fileURLWithPath: dir),
                weightFileCount: entry.count,
                totalBytes: entry.bytes,
                extensions: entry.exts.sorted()
            )
        }
        .sorted { $0.totalBytes > $1.totalBytes }
    }
}
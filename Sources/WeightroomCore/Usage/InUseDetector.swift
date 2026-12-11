import Foundation

/// Result of an in-use check across all records.
public struct UsageReport: Sendable {
    /// Record ids that appear to be loaded or have open file handles.
    public var inUseRecordIDs: Set<String> = []
    /// Model names the Ollama daemon reports as loaded (/api/ps).
    public var ollamaLoadedNames: [String] = []
    /// How many open-file paths lsof saw (sanity signal).
    public var openFileCount = 0
    public var checkedAt = Date()
    public var error: String?

    public init(
        inUseRecordIDs: Set<String> = [],
        ollamaLoadedNames: [String] = [],
        openFileCount: Int = 0,
        checkedAt: Date = Date(),
        error: String? = nil
    ) {
        self.inUseRecordIDs = inUseRecordIDs
        self.ollamaLoadedNames = ollamaLoadedNames
        self.openFileCount = openFileCount
        self.checkedAt = checkedAt
        self.error = error
    }

    public func isInUse(_ recordID: String) -> Bool {
        inUseRecordIDs.contains(recordID)
    }
}

/// Detects whether model files are currently loaded into memory or held open
/// by another process, so Weightroom can warn before removing them.
///
/// Three signals, combined:
/// 1. Ollama `/api/ps` — models the daemon has loaded.
/// 2. `lsof -n -F pn` — open file handles (covers mmap'd weights too).
/// 3. Exact path matching against each record's attributed files.
public enum InUseDetector {

    public static func check(records: [ModelRecord]) async -> UsageReport {
        var report = UsageReport()

        async let loadedTask = ollamaLoadedModels()
        async let openTask = openFilePaths()

        let loaded = await loadedTask
        let openPaths = await openTask

        report.ollamaLoadedNames = loaded
        report.openFileCount = openPaths.count

        for name in loaded {
            report.inUseRecordIDs.insert("ollama:\(name)")
        }

        if !openPaths.isEmpty {
            var pathToIDs: [String: [String]] = [:]
            for record in records {
                for file in record.files {
                    let key = URL(fileURLWithPath: file.path.path).standardized.path
                    pathToIDs[key, default: []].append(record.id)
                }
            }
            for path in openPaths {
                let key = URL(fileURLWithPath: path).standardized.path
                if let ids = pathToIDs[key] {
                    report.inUseRecordIDs.formUnion(ids)
                }
            }
        }

        return report
    }

    /// Models currently loaded by the Ollama daemon. Empty when the daemon
    /// is not running.
    public static func ollamaLoadedModels() async -> [String] {
        guard let url = URL(string: "\(DownloadManager.ollamaAPIBase)/api/ps") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = object["models"] as? [[String: Any]]
            else { return [] }
            return models.compactMap { $0["name"] as? String }
        } catch {
            return []
        }
    }

    /// All file paths any process currently holds open (via lsof).
    /// Returns an empty set when lsof is unavailable or fails.
    public static func openFilePaths() async -> [String] {
        await Task.detached(priority: .utility) {
            let lsofPath = "/usr/sbin/lsof"
            guard FileManager.default.isExecutableFile(atPath: lsofPath) else { return [] }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: lsofPath)
            process.arguments = ["-n", "-F", "pn"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            do {
                try process.run()
            } catch {
                return []
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return [] }
            var paths: [String] = []
            paths.reserveCapacity(256)
            text.enumerateLines { line, _ in
                if line.hasPrefix("n"), line.count > 1 {
                    paths.append(String(line.dropFirst()))
                }
            }
            return paths
        }.value
    }
}

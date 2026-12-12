import Foundation

/// State of one download, as shown in the UI.
public struct DownloadTaskState: Sendable, Identifiable, Equatable {
    public enum Kind: Sendable, Equatable {
        case ollama
        case huggingFace
    }

    public enum Status: Sendable, Equatable {
        case queued
        case running(fraction: Double, doneBytes: Int64, totalBytes: Int64?, speedBps: Double?)
        case completed
        case failed(reason: String)
        case cancelled
    }

    public let id: String
    public let title: String
    public let kind: Kind
    public var status: Status
    public var updatedAt: Date

    public init(id: String, title: String, kind: Kind, status: Status, updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.kind = kind
        self.status = status
        self.updatedAt = updatedAt
    }

    public var isActive: Bool {
        switch status {
        case .queued, .running: return true
        case .completed, .failed, .cancelled: return false
        }
    }
}

/// Runs and tracks model downloads.
///
/// - Ollama: `POST /api/pull` with streaming NDJSON progress.
/// - Hugging Face: shells out to the `hf` CLI; progress is computed by
///   polling allocated bytes under the repo folder and the shared Xet CAS
///   store against the repo's total size from the HF API.
///
/// At most `maxConcurrent` downloads run at once; the rest queue.
public actor DownloadManager {

    public static let shared = DownloadManager()
    public static let maxConcurrent = 2

    // MARK: State

    private var states: [String: DownloadTaskState] = [:]
    private var workers: [String: Task<Void, Never>] = [:]
    private var queue: [(id: String, run: @Sendable () async -> Void)] = []

    public init() {}

    /// All tasks, most recently updated first.
    public func snapshot() -> [DownloadTaskState] {
        states.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func hasActiveTasks() -> Bool {
        states.values.contains { $0.isActive }
    }

    // MARK: Enqueue

    public func enqueueOllamaPull(name: String) {
        let id = "ollama:\(name)"
        guard states[id]?.isActive != true else { return }
        states[id] = DownloadTaskState(id: id, title: name, kind: .ollama, status: .queued)
        queue.append((id: id, run: { [self] in await runOllamaPull(name: name, taskID: id) }))
        pump()
    }

    public func enqueueHFDownload(repo: String, files: [String]? = nil) {
        let selected = (files ?? [])
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let id: String
        let title: String
        if selected.isEmpty {
            id = "hf:\(repo)"
            title = repo
        } else {
            // Deterministic id: the same selection dedupes, a different
            // selection of the same repo is a distinct task.
            id = "hf:\(repo)#\(selected.sorted().joined(separator: "+"))"
            title = selected.count == 1
                ? "\(repo) — \((selected[0] as NSString).lastPathComponent)"
                : "\(repo) — \(selected.count) files"
        }
        guard states[id]?.isActive != true else { return }
        states[id] = DownloadTaskState(id: id, title: title, kind: .huggingFace, status: .queued)
        queue.append((id: id, run: { [self] in
            await runHFDownload(repo: repo, files: selected.isEmpty ? nil : selected, taskID: id)
        }))
        pump()
    }

    public func cancel(_ id: String) {
        if let worker = workers[id] {
            worker.cancel()
            workers[id] = nil
        }
        queue.removeAll { $0.id == id }
        if let state = states[id], state.isActive {
            states[id] = DownloadTaskState(
                id: state.id, title: state.title, kind: state.kind,
                status: .cancelled, updatedAt: Date()
            )
        }
        pump()
    }

    private func pump() {
        while workers.count < Self.maxConcurrent, !queue.isEmpty {
            let next = queue.removeFirst()
            let task = Task { [self] in
                await next.run()
                workerFinished(next.id)
            }
            workers[next.id] = task
        }
    }

    private func workerFinished(_ id: String) {
        workers[id] = nil
        // If cancel() marked it cancelled while the worker was wrapping up,
        // keep the cancelled state; otherwise the worker already set the
        // final state. Just advance the queue.
        pump()
    }

    private func setStatus(_ id: String, _ status: DownloadTaskState.Status) {
        guard let existing = states[id] else { return }
        switch status {
        case .completed:
            DiagnosticsLog.shared.record("download", "Completed: \(existing.title)")
        case .failed(let reason):
            DiagnosticsLog.shared.record("download", "Failed: \(existing.title) — \(reason)")
        case .cancelled:
            DiagnosticsLog.shared.record("download", "Cancelled: \(existing.title)")
        case .queued, .running:
            break
        }
        states[id] = DownloadTaskState(
            id: existing.id, title: existing.title, kind: existing.kind,
            status: status, updatedAt: Date()
        )
    }

    // MARK: Progress sampling

    /// Rolling speed estimate: (bytes, sampleDate) pairs.
    private var speedSamples: [String: (bytes: Int64, date: Date)] = [:]

    private func progressStatus(
        taskID: String,
        doneBytes: Int64,
        totalBytes: Int64?
    ) -> DownloadTaskState.Status {
        let now = Date()
        var speed: Double?
        if let last = speedSamples[taskID] {
            let dt = now.timeIntervalSince(last.date)
            if dt > 0.2 {
                speed = Double(doneBytes - last.bytes) / dt
                speedSamples[taskID] = (doneBytes, now)
            }
        } else {
            speedSamples[taskID] = (doneBytes, now)
        }
        let fraction: Double
        if let total = totalBytes, total > 0 {
            fraction = min(1.0, Double(doneBytes) / Double(total))
        } else {
            fraction = 0
        }
        return .running(fraction: fraction, doneBytes: doneBytes, totalBytes: totalBytes, speedBps: speed)
    }

    // MARK: Ollama

    public static var ollamaAPIBase: String {
        if let override = ProcessInfo.processInfo.environment["OLLAMA_HOST"],
           !override.isEmpty {
            let host = override.hasPrefix("http") ? override : "http://\(override)"
            return host.hasSuffix("/") ? String(host.dropLast()) : host
        }
        return "http://127.0.0.1:11434"
    }

    /// True when the Ollama daemon answers /api/version.
    public static func ollamaDaemonReachable(timeout: TimeInterval = 2.0) async -> Bool {
        guard let url = URL(string: "\(ollamaAPIBase)/api/version") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private func runOllamaPull(name: String, taskID: String) async {
        guard await Self.ollamaDaemonReachable() else {
            setStatus(taskID, .failed(reason: "Ollama daemon not reachable at \(Self.ollamaAPIBase). Start Ollama and try again."))
            return
        }

        guard let url = URL(string: "\(Self.ollamaAPIBase)/api/pull") else {
            setStatus(taskID, .failed(reason: "Invalid Ollama API URL"))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30 // per-read; streaming continues after each chunk
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name, "stream": true])

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                setStatus(taskID, .failed(reason: "Ollama returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"))
                return
            }

            var completedByDigest: [String: Int64] = [:]
            var totalByDigest: [String: Int64] = [:]
            var currentDigest: String?
            var sawSuccess = false
            var failureReason: String?

            for try await line in bytes.lines {
                if Task.isCancelled { break }
                guard let data = line.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }

                if let error = object["error"] as? String {
                    failureReason = error
                    break
                }
                if let statusText = object["status"] as? String {
                    if statusText == "success" {
                        sawSuccess = true
                        break
                    }
                }
                if let digest = object["digest"] as? String {
                    currentDigest = digest
                    if let total = object["total"] as? Int, total > 0 {
                        totalByDigest[digest] = Int64(total)
                    }
                }
                if let completed = object["completed"] as? Int {
                    let digest = (object["digest"] as? String) ?? currentDigest
                    if let digest {
                        completedByDigest[digest] = Int64(completed)
                    }
                }

                let done = completedByDigest.values.reduce(0, +)
                let total = totalByDigest.values.reduce(0, +)
                let status = progressStatus(taskID: taskID, doneBytes: done, totalBytes: total > 0 ? total : nil)
                setStatus(taskID, status)
            }

            if Task.isCancelled {
                setStatus(taskID, .cancelled)
            } else if let failureReason {
                setStatus(taskID, .failed(reason: failureReason))
            } else if sawSuccess {
                setStatus(taskID, .completed)
            } else {
                setStatus(taskID, .failed(reason: "Pull ended without a success signal"))
            }
        } catch {
            if Task.isCancelled {
                setStatus(taskID, .cancelled)
            } else {
                setStatus(taskID, .failed(reason: error.localizedDescription))
            }
        }
        speedSamples[taskID] = nil
    }

    // MARK: Hugging Face

    /// Locate the `hf` CLI in common install locations.
    public static func findHFCLI() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let localBin = (NSHomeDirectory() as NSString?)?.appendingPathComponent(".local/bin/hf") {
            candidates.append(localBin)
        }
        candidates += [
            "/opt/homebrew/bin/hf",
            "/usr/local/bin/hf",
        ]
        // PATH search as fallback.
        if let pathVar = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathVar.split(separator: ":") {
                candidates.append("\(dir)/hf")
            }
        }
        for candidate in candidates {
            if fm.isReadableFile(atPath: candidate), fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Total size of a repo's files from the HF tree API, or nil on failure.
    /// When `files` is given, only those paths are summed (variant-level downloads).
    public static func fetchRepoTotalSize(repo: String, files: [String]? = nil) async -> Int64? {
        let urlString = "https://huggingface.co/api/models/\(repo)/tree/main?recursive=1"
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { return nil }
            let wanted = files.map { Set($0) }
            var total: Int64 = 0
            for entry in entries {
                guard (entry["type"] as? String) == "file" else { continue }
                if let wanted, let path = entry["path"] as? String, !wanted.contains(path) { continue }
                if let size = entry["size"] as? Int {
                    total += Int64(size)
                }
            }
            return total > 0 ? total : nil
        } catch {
            return nil
        }
    }

    /// Bytes downloaded so far: regular files under the repo's blobs/
    /// (including *.incomplete) plus CAS files created since `startTime`.
    public static func downloadedBytes(hubRoot: URL, repoID: String, startTime: Date) -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default

        // Repo-local blobs.
        let folderName = "models--" + repoID.replacingOccurrences(of: "/", with: "--")
        let repoBlobs = hubRoot.appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("blobs", isDirectory: true)
        if let enumerator = fm.enumerator(
            at: repoBlobs,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey])
                if values?.isRegularFile == true {
                    total += Int64(values?.totalFileAllocatedSize ?? 0)
                }
            }
        }

        // Shared Xet CAS: files created/modified since the download started.
        let casRoot = hubRoot.appendingPathComponent("blobs", isDirectory: true)
        if let enumerator = fm.enumerator(
            at: casRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey])
                guard values?.isRegularFile == true else { continue }
                let name = url.lastPathComponent
                if name.hasSuffix(".lock") || name.hasSuffix(".refs") { continue }
                guard let modified = values?.contentModificationDate, modified >= startTime else { continue }
                total += Int64(values?.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }

    private func runHFDownload(repo: String, files: [String]?, taskID: String) async {
        guard let hfBin = Self.findHFCLI() else {
            setStatus(taskID, .failed(reason: "The `hf` CLI was not found. Install it with: pip install -U 'huggingface_hub[cli]'"))
            return
        }

        let hubRoot = ModelPaths.hfHubRoot
        let totalBytes = await Self.fetchRepoTotalSize(repo: repo, files: files)
        let startTime = Date()

        // Merge stdout/stderr into a temp file (avoids pipe deadlocks).
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wr-hf-log-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)

        var arguments = ["download", repo]
        if let files, !files.isEmpty {
            arguments.append(contentsOf: files)
        }
        arguments += ["--cache-dir", hubRoot.path]

        var environment = ProcessInfo.processInfo.environment.merging([
            "HF_HUB_DISABLE_PROGRESS_BARS": "1",
            "HF_XET_HIGH_PERFORMANCE": "1",
        ]) { _, new in new }
        // Gated repos need auth; the token lives only in the Keychain.
        if let token = HFTokenStore.read(), !token.isEmpty {
            environment["HF_TOKEN"] = token
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: hfBin)
        process.arguments = arguments
        process.environment = environment
        do {
            let handle = try FileHandle(forWritingTo: logURL)
            process.standardOutput = handle
            process.standardError = handle
            try process.run()
        } catch {
            setStatus(taskID, .failed(reason: "Could not start hf: \(error.localizedDescription)"))
            return
        }

        // Poll progress while the process runs.
        while process.isRunning {
            if Task.isCancelled {
                process.interrupt() // SIGINT — hf shuts down gracefully
                let deadline = Date().addingTimeInterval(5)
                while process.isRunning, Date() < deadline {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if process.isRunning {
                    process.terminate() // SIGTERM
                }
                break
            }
            let done = Self.downloadedBytes(hubRoot: hubRoot, repoID: repo, startTime: startTime)
            setStatus(taskID, progressStatus(taskID: taskID, doneBytes: done, totalBytes: totalBytes))
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        process.waitUntilExit()

        // Read the log tail for error reporting.
        var logTail = ""
        if let data = FileManager.default.contents(atPath: logURL.path),
           let text = String(data: data, encoding: .utf8) {
            logTail = String(text.suffix(2000))
        }
        try? FileManager.default.removeItem(at: logURL)

        if Task.isCancelled {
            setStatus(taskID, .cancelled)
        } else if process.terminationStatus == 0 {
            setStatus(taskID, .completed)
        } else {
            let reason = logTail.isEmpty
                ? "hf exited with status \(process.terminationStatus)"
                : logTail.components(separatedBy: "\n").suffix(3).joined(separator: " — ")
            setStatus(taskID, .failed(reason: reason))
        }
        speedSamples[taskID] = nil
    }
}
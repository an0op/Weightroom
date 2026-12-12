import Foundation
import CryptoKit

// MARK: - State types

/// Per-file progress within a ferry task.
public struct TransferFileState: Sendable, Identifiable, Equatable, Codable {
    public enum Status: String, Codable, Sendable {
        case queued, copying, done, skipped, failed, cancelled
    }

    /// Stable identity: destination path.
    public let id: String
    public let name: String
    public let bytes: Int64
    public var bytesDone: Int64 = 0
    public var status: Status = .queued
    public var error: String?
}

/// Task-level progress for one destination volume.
///
/// Mirrors `DownloadTaskState`'s contract (singleton + polled snapshot) so
/// LibraryStore's existing polling loop drives both. Lock-based (not actor)
/// because progress updates arrive per-chunk, far hotter than downloads.
public struct TransferTaskState: Sendable, Identifiable, Equatable, Codable {
    public enum Status: String, Codable, Sendable {
        case queued, copying, done, failed, cancelled
    }

    /// Stable identity: the destination volume's mount path.
    public let id: String
    public let volumeName: String
    public let volumeURL: URL
    public var files: [TransferFileState]
    public var status: Status = .queued
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0
    /// Smoothed copy speed (EMA over ~0.5 s samples), bytes/sec.
    public var speedBytesPerSec: Double = 0
    public var etaSeconds: Double?
    public var message: String?
    public var updatedAt: Date = Date()

    public var progress: Double {
        bytesTotal > 0 ? Swift.min(1, Double(bytesDone) / Double(bytesTotal)) : 0
    }

    public var isActive: Bool { status == .queued || status == .copying }

    public var filesDone: Int {
        files.filter { $0.status == .done || $0.status == .skipped }.count
    }
}

/// Ferry failures.
public enum TransferError: LocalizedError, Equatable {
    case insufficientSpace(shortfall: Int64)
    case alreadyRunning
    case cancelled
    case sizeMismatch(file: String, expected: Int64, actual: Int64)
    case shaMismatch(file: String, expected: String, actual: String)
    case sourceMissing(String)

    public var errorDescription: String? {
        switch self {
        case .insufficientSpace(let shortfall):
            "Not enough free space — need \(TransferPlanner.humanBytes(shortfall)) more."
        case .alreadyRunning:
            "A transfer to this drive is already running."
        case .cancelled:
            "Transfer cancelled."
        case .sizeMismatch(let file, let expected, let actual):
            "Size mismatch for \(file): expected \(expected), copied \(actual)."
        case .shaMismatch(let file, let expected, let actual):
            "Checksum mismatch for \(file): expected \(expected), got \(actual)."
        case .sourceMissing(let path):
            "Source file missing: \(path)"
        }
    }
}

// MARK: - Engine

/// Copies planned files to external volumes in the background.
///
/// Guarantees per file:
/// - chunked streaming copy (progress + cancel granularity)
/// - SHA-256 verified for ollama blobs (filename is the digest)
/// - written to `<dest>.weightroom-part` then atomically replaced
/// - size verified against source before the rename commits
/// - identical files already at the destination are skipped (size/name trust)
public final class TransferEngine: @unchecked Sendable {

    public static let shared = TransferEngine()

    private let lock = NSLock()
    private var tasks: [String: TransferTaskState] = [:]
    private var running: Set<String> = []
    private var cancelled: Set<String> = []
    private let fileManager: FileManager
    private let chunkSize: Int

    public init(fileManager: FileManager = .default, chunkSize: Int = 8 * 1024 * 1024) {
        self.fileManager = fileManager
        self.chunkSize = chunkSize
    }

    // MARK: State (polled by LibraryStore)

    public func snapshot() -> [TransferTaskState] {
        lock.lock(); defer { lock.unlock() }
        return tasks.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func task(id: String) -> TransferTaskState? {
        lock.lock(); defer { lock.unlock() }
        return tasks[id]
    }

    public func hasActiveTasks() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tasks.values.contains { $0.isActive }
    }

    /// Removes a finished task from the snapshot (UI dismiss).
    public func dismiss(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        guard let task = tasks[id], !task.isActive else { return }
        tasks.removeValue(forKey: id)
    }

    // MARK: Enqueue / cancel

    @discardableResult
    public func enqueue(_ plan: TransferPlan) throws -> TransferTaskState {
        guard plan.fitsOnVolume else {
            throw TransferError.insufficientSpace(shortfall: plan.shortfallBytes)
        }
        let id = plan.volume.id
        lock.lock()
        guard !running.contains(id) else {
            lock.unlock()
            throw TransferError.alreadyRunning
        }
        var state = TransferTaskState(
            id: id,
            volumeName: plan.volume.name,
            volumeURL: plan.volume.url,
            files: plan.uniqueFiles.map {
                TransferFileState(id: $0.id,
                                  name: $0.destination.lastPathComponent,
                                  bytes: $0.bytes)
            },
            bytesTotal: plan.totalBytes
        )
        state.updatedAt = Date()
        tasks[id] = state
        running.insert(id)
        cancelled.remove(id)
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runTask(plan)
        }
        return state
    }

    public func cancel(_ id: String) {
        lock.lock()
        cancelled.insert(id)
        lock.unlock()
    }

    // MARK: Run loop (background)

    private func runTask(_ plan: TransferPlan) {
        let id = plan.volume.id

        // Drive preparation: root folder + README.
        do {
            try fileManager.createDirectory(at: plan.volumeRoot, withIntermediateDirectories: true)
            let readme = plan.volumeRoot.appendingPathComponent("README.txt")
            try plan.readmeText.write(to: readme, atomically: true, encoding: .utf8)
        } catch {
            failTask(id, message: "Could not prepare the drive: \(error.localizedDescription)")
            return
        }

        var failureCount = 0
        for item in plan.uniqueFiles {
            if isCancelled(id) { finishCancelled(id); return }

            if skipIfAlreadyThere(id: id, item: item) { continue }

            updateFile(id: id, fileID: item.id) {
                $0.status = .copying
            }
            markTaskCopying(id)

            let partURL = item.destination.appendingPathExtension("weightroom-part")
            do {
                guard let srcAttrs = try? fileManager.attributesOfItem(atPath: item.source.path),
                      let srcSize = srcAttrs[.size] as? Int64 else {
                    throw TransferError.sourceMissing(item.source.path)
                }
                try fileManager.createDirectory(
                    at: item.destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                var sampleTime = Date()
                var sampleBytes = currentBytesDone(id)

                let (copied, digest) = try copyChunked(
                    source: item.source,
                    to: partURL,
                    isCancelled: { [weak self] in self?.isCancelled(id) ?? false },
                    onProgress: { [weak self] delta in
                        guard let self else { return }
                        self.addBytes(id, delta)
                        let now = Date()
                        let elapsed = now.timeIntervalSince(sampleTime)
                        if elapsed >= 0.5 {
                            let done = self.currentBytesDone(id)
                            let speed = Double(done - sampleBytes) / elapsed
                            sampleTime = now
                            sampleBytes = done
                            self.setSpeed(id, speed)
                        }
                    }
                )
                if isCancelled(id) {
                    try? fileManager.removeItem(at: partURL)
                    finishCancelled(id)
                    return
                }

                guard copied == srcSize else {
                    throw TransferError.sizeMismatch(
                        file: item.destination.lastPathComponent,
                        expected: srcSize, actual: copied)
                }
                if let expected = item.expectedSHA256, digest != expected {
                    throw TransferError.shaMismatch(
                        file: item.destination.lastPathComponent,
                        expected: expected, actual: digest)
                }

                // Atomic commit: replace if present, else move into place.
                if fileManager.fileExists(atPath: item.destination.path) {
                    _ = try fileManager.replaceItemAt(item.destination, withItemAt: partURL)
                } else {
                    try fileManager.moveItem(at: partURL, to: item.destination)
                }
                completeFile(id: id, fileID: item.id, bytes: item.bytes, skipped: false)
            } catch let error as TransferError {
                try? fileManager.removeItem(at: partURL)
                failFile(id, fileID: item.id, message: error.errorDescription ?? "Copy failed")
                failureCount += 1
            } catch {
                try? fileManager.removeItem(at: partURL)
                failFile(id, fileID: item.id, message: error.localizedDescription)
                failureCount += 1
            }
        }
        finishTask(id, failureCount: failureCount, recordCount: plan.records.count)
    }

    /// Chunked streaming copy with SHA-256 accumulated on the fly.
    private func copyChunked(source: URL,
                             to dest: URL,
                             isCancelled: @escaping () -> Bool,
                             onProgress: @escaping (Int64) -> Void) throws -> (copied: Int64, sha256: String) {
        var hasher = SHA256()
        let src = try FileHandle(forReadingFrom: source)
        defer { try? src.close() }
        fileManager.createFile(atPath: dest.path, contents: nil)
        let dst = try FileHandle(forWritingTo: dest)
        defer { try? dst.close() }

        var copied: Int64 = 0
        while true {
            if isCancelled() { throw TransferError.cancelled }
            guard let chunk = try src.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            try dst.write(contentsOf: chunk)
            hasher.update(data: chunk)
            copied += Int64(chunk.count)
            onProgress(Int64(chunk.count))
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (copied, hex)
    }

    /// Skips files already at the destination with matching size (ollama blob
    /// names are their own digest, so name+size is a sound trust level).
    private func skipIfAlreadyThere(id: String, item: TransferFileItem) -> Bool {
        guard let attrs = try? fileManager.attributesOfItem(atPath: item.destination.path),
              let destSize = attrs[.size] as? Int64,
              destSize == item.bytes else { return false }
        completeFile(id: id, fileID: item.id, bytes: item.bytes, skipped: true)
        addBytes(id, item.bytes)
        return true
    }

    // MARK: State helpers (lock-guarded)

    private func updateFile(id: String, fileID: String,
                            _ transform: (inout TransferFileState) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id],
              let idx = task.files.firstIndex(where: { $0.id == fileID }) else { return }
        transform(&task.files[idx])
        task.updatedAt = Date()
        tasks[id] = task
    }

    private func addBytes(_ id: String, _ delta: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id] else { return }
        task.bytesDone = Swift.min(task.bytesTotal, task.bytesDone + delta)
        task.updatedAt = Date()
        tasks[id] = task
    }

    private func currentBytesDone(_ id: String) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return tasks[id]?.bytesDone ?? 0
    }

    private func markTaskCopying(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id], task.status == .queued else { return }
        task.status = .copying
        task.updatedAt = Date()
        tasks[id] = task
    }

    private func setSpeed(_ id: String, _ speed: Double) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id] else { return }
        task.speedBytesPerSec = speed
        task.etaSeconds = speed > 0
            ? Double(task.bytesTotal - task.bytesDone) / speed
            : nil
        tasks[id] = task
    }

    private func completeFile(id: String, fileID: String, bytes: Int64, skipped: Bool) {
        updateFile(id: id, fileID: fileID) {
            $0.status = skipped ? .skipped : .done
            $0.bytesDone = bytes
            $0.error = nil
        }
    }

    private func failFile(_ id: String, fileID: String, message: String) {
        updateFile(id: id, fileID: fileID) {
            $0.status = .failed
            $0.error = message
        }
    }

    private func isCancelled(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled.contains(id)
    }

    private func finishCancelled(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id] else { return }
        task.status = .cancelled
        task.message = "Cancelled."
        task.speedBytesPerSec = 0
        task.etaSeconds = nil
        task.updatedAt = Date()
        for i in task.files.indices
        where task.files[i].status == .copying || task.files[i].status == .queued {
            task.files[i].status = .cancelled
        }
        tasks[id] = task
        running.remove(id)
        cancelled.remove(id)
    }

    private func failTask(_ id: String, message: String) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id] else { return }
        task.status = .failed
        task.message = message
        task.speedBytesPerSec = 0
        task.etaSeconds = nil
        task.updatedAt = Date()
        tasks[id] = task
        running.remove(id)
        cancelled.remove(id)
    }

    private func finishTask(_ id: String, failureCount: Int, recordCount: Int) {
        lock.lock(); defer { lock.unlock() }
        guard var task = tasks[id] else { return }
        if failureCount > 0 {
            task.status = .failed
            task.message = "\(failureCount) of \(task.files.count) file(s) failed."
        } else {
            task.status = .done
            task.bytesDone = task.bytesTotal
            task.message = "\(recordCount) model\(recordCount == 1 ? "" : "s") ferried to \(task.volumeName)."
        }
        task.speedBytesPerSec = 0
        task.etaSeconds = nil
        task.updatedAt = Date()
        tasks[id] = task
        running.remove(id)
        cancelled.remove(id)
    }
}
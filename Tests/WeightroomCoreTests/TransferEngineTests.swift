import Testing
import Foundation
import CryptoKit
@testable import WeightroomCore

/// End-to-end engine tests on real tmpdir filesystems: happy path, cancel,
/// dedupe-skip, sha verification, capacity + concurrency gates.
struct TransferEngineTests {

    // MARK: - Sandbox helpers

    private struct Sandbox {
        let root: URL
        let volumeURL: URL
        let sourceDir: URL

        init(testName: String) {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("wr-engine-\(testName)-\(UUID().uuidString)", isDirectory: true)
            volumeURL = root.appendingPathComponent("vol", isDirectory: true)
            sourceDir = root.appendingPathComponent("src", isDirectory: true)
            try! FileManager.default.createDirectory(at: volumeURL, withIntermediateDirectories: true)
            try! FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func writeSource(_ sandbox: Sandbox, _ name: String, bytes: Int, fill: UInt8 = 0x5A) -> URL {
        let url = sandbox.sourceDir.appendingPathComponent(name)
        let data = Data(repeating: fill, count: bytes)
        try! data.write(to: url)
        return url
    }

    private func volume(_ sandbox: Sandbox, free: Int64 = 2 << 30) -> ExternalVolume {
        ExternalVolume(url: sandbox.volumeURL, name: "TESTVOL",
                       totalBytes: 4 << 30, freeBytes: free,
                       fileSystem: "exfat", isRemovable: true, isReadOnly: false)
    }

    private func record(_ name: String, files: [FileRef]) -> ModelRecord {
        ModelRecord(id: name, source: .folder, displayName: name,
                    format: .gguf, quant: nil, familyKey: "test",
                    status: .complete, files: files,
                    exclusiveBytes: files.map(\.logicalSize).reduce(0, +),
                    totalBytes: files.map(\.logicalSize).reduce(0, +),
                    rootPath: URL(fileURLWithPath: "/tmp"), modifiedAt: Date())
    }

    private func fileRef(_ url: URL) -> FileRef {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)) ?? 0
        return FileRef(path: url, logicalSize: Int64(size), allocatedSize: Int64(size))
    }

    private func engine(chunkSize: Int = 4 * 1024 * 1024) -> TransferEngine {
        TransferEngine(chunkSize: chunkSize)
    }

    /// Polls until the task leaves the active states (or times out).
    private func waitUntilSettled(_ eng: TransferEngine, id: String,
                                  timeout: TimeInterval = 20) async -> TransferTaskState? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let t = eng.task(id: id), !t.isActive { return t }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return eng.task(id: id)
    }

    // MARK: - Happy path

    @Test func copiesVerifiesAndWritesReadme() async throws {
        let box = Sandbox(testName: "happy")
        defer { box.cleanup() }

        let big = writeSource(box, "model.bin", bytes: 3 * 1024 * 1024)
        let small = writeSource(box, "config.json", bytes: 512, fill: 0x11)
        let plan = TransferPlanner.plan(
            records: [record("M1", files: [fileRef(big), fileRef(small)])],
            volume: volume(box))!

        let eng = engine()
        try eng.enqueue(plan)
        let final = await waitUntilSettled(eng, id: plan.volume.id)

        #expect(final?.status == .done)
        #expect(final?.bytesDone == plan.totalBytes)
        #expect(final?.message?.contains("TESTVOL") == true)

        // README landed at the volume root.
        let readme = plan.volumeRoot.appendingPathComponent("README.txt")
        #expect(FileManager.default.fileExists(atPath: readme.path))

        // Files landed with byte-identical content.
        for item in plan.uniqueFiles {
            #expect(FileManager.default.fileExists(atPath: item.destination.path))
            let srcData = try Data(contentsOf: item.source)
            let dstData = try Data(contentsOf: item.destination)
            #expect(srcData == dstData)
        }
        // No part files left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: plan.volumeRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".weightroom-part") }
        #expect(leftovers.isEmpty)
    }

    // MARK: - Ollama blob sha verification

    @Test func blobWithMatchingDigestPasses() async throws {
        let box = Sandbox(testName: "sha-ok")
        defer { box.cleanup() }

        let content = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let ollamaRoot = box.root.appendingPathComponent("ollama", isDirectory: true)
        let blobsDir = ollamaRoot.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        // Real-world ollama naming: sha256-<hex>
        let blobURL = blobsDir.appendingPathComponent("sha256-\(digest)")
        try content.write(to: blobURL)

        let rec = ModelRecord(id: "o1", source: .ollama, displayName: "llama3",
                              format: .ollamaGGUF, quant: nil, familyKey: "llama",
                              status: .complete, files: [fileRef(blobURL)],
                              exclusiveBytes: Int64(content.count),
                              totalBytes: Int64(content.count),
                              rootPath: ollamaRoot, modifiedAt: Date())
        let vol = volume(box)
        let plan = TransferPlanner.plan(records: [rec], volume: vol,
                                        ollamaRoot: ollamaRoot, hfRoot: box.root)!

        let eng = engine()
        try eng.enqueue(plan)
        let final = await waitUntilSettled(eng, id: plan.volume.id)
        #expect(final?.status == .done)
        #expect(plan.uniqueFiles.first?.isOllamaBlob == true)
    }

    @Test func blobWithWrongDigestFailsTheFile() async throws {
        let box = Sandbox(testName: "sha-bad")
        defer { box.cleanup() }

        let wrongDigest = "sha256-" + String(repeating: "de", count: 32) // won't match
        let ollamaRoot = box.root.appendingPathComponent("ollama", isDirectory: true)
        let blobsDir = ollamaRoot.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        let blobURL = blobsDir.appendingPathComponent(wrongDigest)
        try Data(repeating: 0x77, count: 2048).write(to: blobURL)

        let rec = ModelRecord(id: "o2", source: .ollama, displayName: "llama3",
                              format: .ollamaGGUF, quant: nil, familyKey: "llama",
                              status: .complete, files: [fileRef(blobURL)],
                              exclusiveBytes: 2048, totalBytes: 2048,
                              rootPath: ollamaRoot, modifiedAt: Date())
        let plan = TransferPlanner.plan(records: [rec], volume: volume(box),
                                        ollamaRoot: ollamaRoot, hfRoot: box.root)!

        let eng = engine()
        try eng.enqueue(plan)
        let final = await waitUntilSettled(eng, id: plan.volume.id)
        #expect(final?.status == .failed)
        #expect(final?.files.first?.status == .failed)
        #expect(final?.files.first?.error?.contains("Checksum mismatch") == true)
    }

    // MARK: - Skip identical

    @Test func skipsFileAlreadyAtDestination() async throws {
        let box = Sandbox(testName: "skip")
        defer { box.cleanup() }

        let src = writeSource(box, "same.bin", bytes: 64 * 1024)
        let plan = TransferPlanner.plan(
            records: [record("M2", files: [fileRef(src)])], volume: volume(box))!

        // Pre-place an identical-size file at the destination.
        let dest = plan.uniqueFiles.first!.destination
        try FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x00, count: 64 * 1024).write(to: dest)

        let eng = engine()
        try eng.enqueue(plan)
        let final = await waitUntilSettled(eng, id: plan.volume.id)
        #expect(final?.status == .done)
        #expect(final?.files.first?.status == .skipped)
        #expect(final?.bytesDone == plan.totalBytes)
    }

    // MARK: - Gates

    @Test func insufficientSpaceThrowsAtEnqueue() throws {
        let box = Sandbox(testName: "space")
        defer { box.cleanup() }

        let src = writeSource(box, "big.bin", bytes: 1024)
        let plan = TransferPlanner.plan(
            records: [record("M3", files: [fileRef(src)])],
            volume: volume(box, free: 100))!
        #expect(!plan.fitsOnVolume)

        let eng = engine()
        #expect(throws: TransferError.self) {
            try eng.enqueue(plan)
        }
    }

    @Test func alreadyRunningThrowsOnSecondEnqueue() async throws {
        let box = Sandbox(testName: "dupe")
        defer { box.cleanup() }

        // Large enough that the first task is still running at second enqueue.
        let src = writeSource(box, "slow.bin", bytes: 200 * 1024 * 1024)
        let plan = TransferPlanner.plan(
            records: [record("M4", files: [fileRef(src)])], volume: volume(box))!

        let eng = engine(chunkSize: 4 * 1024 * 1024)
        try eng.enqueue(plan)
        #expect(throws: TransferError.self) {
            try eng.enqueue(plan)
        }
        eng.cancel(plan.volume.id)
        _ = await waitUntilSettled(eng, id: plan.volume.id, timeout: 30)
    }

    // MARK: - Cancel

    @Test func cancelMidCopyStopsAndCleansPart() async throws {
        let box = Sandbox(testName: "cancel")
        defer { box.cleanup() }

        let src = writeSource(box, "huge.bin", bytes: 300 * 1024 * 1024)
        let plan = TransferPlanner.plan(
            records: [record("M5", files: [fileRef(src)])], volume: volume(box))!

        let eng = engine(chunkSize: 4 * 1024 * 1024)
        try eng.enqueue(plan)
        eng.cancel(plan.volume.id) // lands while chunks are still flowing
        let final = await waitUntilSettled(eng, id: plan.volume.id, timeout: 30)

        #expect(final?.status == .cancelled)
        // No orphaned part files or half-written destinations.
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: plan.volumeRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".weightroom-part") }
        #expect(leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(
            atPath: plan.uniqueFiles.first!.destination.path))
    }

    // MARK: - Missing source

    @Test func missingSourceFailsTheFile() async throws {
        let box = Sandbox(testName: "missing")
        defer { box.cleanup() }

        let src = writeSource(box, "gone.bin", bytes: 1024)
        let plan = TransferPlanner.plan(
            records: [record("M6", files: [fileRef(src)])], volume: volume(box))!
        try FileManager.default.removeItem(at: src)

        let eng = engine()
        try eng.enqueue(plan)
        let final = await waitUntilSettled(eng, id: plan.volume.id)
        #expect(final?.status == .failed)
        #expect(final?.files.first?.error?.contains("missing") == true)
    }

    // MARK: - Dismiss

    @Test func dismissRemovesFinishedTaskOnly() async throws {
        let box = Sandbox(testName: "dismiss")
        defer { box.cleanup() }

        let src = writeSource(box, "tiny.bin", bytes: 256)
        let plan = TransferPlanner.plan(
            records: [record("M7", files: [fileRef(src)])], volume: volume(box))!

        let eng = engine()
        try eng.enqueue(plan)
        _ = await waitUntilSettled(eng, id: plan.volume.id)
        eng.dismiss(plan.volume.id)
        #expect(eng.task(id: plan.volume.id) == nil)
        #expect(eng.snapshot().isEmpty)
    }
}
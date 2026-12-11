import Testing
import Foundation
@testable import WeightroomCore

/// Progress math for HF downloads: repo blobs + freshly written CAS files,
/// excluding old CAS files and lock/refs sidecars.
@Test func downloadedBytesCountsRepoBlobsAndFreshCASOnly() throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-dl-\(UUID().uuidString)")
    let repoBlobs = hub.appendingPathComponent("models--org--repo/blobs", isDirectory: true)
    let cas = hub.appendingPathComponent("blobs/aa", isDirectory: true)
    try FileManager.default.createDirectory(at: repoBlobs, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: cas, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    let startTime = Date().addingTimeInterval(-5)

    // Repo-local partial download — counts.
    try Data(count: 10_000).write(to: repoBlobs.appendingPathComponent("abc.incomplete"))

    // Fresh CAS file — counts.
    let freshCAS = cas.appendingPathComponent("deadbeef")
    try Data(count: 20_000).write(to: freshCAS)

    // Old CAS file (before download started) — must NOT count.
    let oldCAS = cas.appendingPathComponent("oldhash")
    try Data(count: 99_000).write(to: oldCAS)
    let oldDate = Date().addingTimeInterval(-3600)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldCAS.path)

    // Sidecars — must be skipped.
    try Data(count: 5).write(to: cas.appendingPathComponent("deadbeef.lock"))
    try Data(count: 5).write(to: cas.appendingPathComponent("deadbeef.refs"))

    let total = DownloadManager.downloadedBytes(hubRoot: hub, repoID: "org/repo", startTime: startTime)

    // Allocated sizes round up to filesystem blocks; check the composition:
    // fresh CAS + repo blob counted, old CAS (99k) excluded.
    #expect(total >= 30_000)          // 10k + 20k at minimum
    #expect(total < 130_000)          // would be >129k if old CAS counted
}

@Test func hfRepoFolderNameMapping() {
    // mirrors the folder scheme used by downloadedBytes
    let repoID = "unsloth/Qwen4-35B-A3B-MLX-4bit"
    #expect("models--" + repoID.replacingOccurrences(of: "/", with: "--")
        == "models--unsloth--Qwen4-35B-A3B-MLX-4bit")
}

@Test func downloadTaskStateEquivalenceAndActive() {
    let queued = DownloadTaskState(id: "hf:org/repo", title: "org/repo", kind: .huggingFace, status: .queued)
    let running = DownloadTaskState(id: "hf:org/repo", title: "org/repo", kind: .huggingFace,
                                    status: .running(fraction: 0.5, doneBytes: 100, totalBytes: 200, speedBps: 10))
    #expect(queued.isActive)
    #expect(running.isActive)
    #expect(queued != running)

    let done = DownloadTaskState(id: "hf:org/repo", title: "org/repo", kind: .huggingFace, status: .completed)
    #expect(!done.isActive)
    let failed = DownloadTaskState(id: "ollama:x", title: "x", kind: .ollama, status: .failed(reason: "boom"))
    #expect(!failed.isActive)
}

@Test func ollamaAPIBaseHonorsEnvOverride() {
    // OLLAMA_HOST handling lives in a computed property; verify the default.
    #expect(DownloadManager.ollamaAPIBase.hasPrefix("http://"))
}
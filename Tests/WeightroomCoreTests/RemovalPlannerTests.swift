import Testing
import Foundation
@testable import WeightroomCore

/// Builds minimal ModelRecords for removal-planning tests.
func makeTestRecord(
    id: String,
    source: SourceKind = .hfCache,
    files: [(path: String, size: Int64, sharedWith: [String])] = [],
    rootPath: String? = nil
) -> ModelRecord {
    ModelRecord(
        id: id,
        source: source,
        displayName: id,
        format: .gguf,
        familyKey: id,
        status: .complete,
        files: files.map {
            FileRef(
                path: URL(fileURLWithPath: $0.path),
                logicalSize: $0.size,
                allocatedSize: $0.size,
                sharedWith: $0.sharedWith
            )
        },
        exclusiveBytes: files.reduce(0) { $0 + $1.size },
        totalBytes: files.reduce(0) { $0 + $1.size },
        rootPath: URL(fileURLWithPath: rootPath ?? (files.first?.path ?? "/nonexistent"))
    )
}

@Test func removalPlanOllamaDeletesManifestAndExclusiveBlobs() {
    let shared = makeTestRecord(
        id: "ollama:b:latest", source: .ollama,
        files: [("blobs/sha256-shared", 1000, ["ollama:a:latest"])],
        rootPath: "manifests/b/latest"
    )
    let a = makeTestRecord(
        id: "ollama:a:latest", source: .ollama,
        files: [
            ("blobs/sha256-cfg", 10, []),
            ("blobs/sha256-shared", 1000, ["ollama:b:latest"]),
        ],
        rootPath: "manifests/a/latest"
    )

    let plan = RemovalPlanner.plan(record: a, allRecords: [a, shared])

    #expect(plan.deletePaths.contains(URL(fileURLWithPath: "manifests/a/latest")))
    #expect(plan.deletePaths.contains(URL(fileURLWithPath: "blobs/sha256-cfg")))
    #expect(!plan.deletePaths.contains(URL(fileURLWithPath: "blobs/sha256-shared")))
    #expect(plan.sharedFilesKept.map(\.lastPathComponent) == ["sha256-shared"])
    #expect(plan.bytesFreed == 10) // only the exclusive blob; manifest not counted
    #expect(plan.warnings.contains { $0.contains("shared") })
}

@Test func removalPlanHFRepoDeletesWholeFolder() throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-plan-\(UUID().uuidString)")
    let repo = hub.appendingPathComponent("models--org--repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent("blobs"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    let blob = repo.appendingPathComponent("blobs/weight")
    try Data(count: 2048).write(to: blob)

    let record = makeTestRecord(
        id: "hf:org/repo",
        files: [(blob.path, 2048, [])],
        rootPath: repo.appendingPathComponent("snapshots/c1").path
    )

    let plan = RemovalPlanner.plan(record: record, allRecords: [record])

    #expect(plan.deletePaths == [repo]) // whole repo folder, once
    // bytesFreed covers everything inside the folder (measured live).
    #expect(plan.bytesFreed >= 2048)
}

@Test func removalPlanHFKeptRepoFolderWhenAnotherRecordUsesIt() throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-plan2-\(UUID().uuidString)")
    let repo = hub.appendingPathComponent("models--org--repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent("blobs"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    let blobA = repo.appendingPathComponent("blobs/a")
    let blobB = repo.appendingPathComponent("blobs/b")
    try Data(count: 2048).write(to: blobA)
    try Data(count: 4096).write(to: blobB)

    // Two records from the same repo folder (e.g. a repo-level record and a
    // per-file record). Removing the per-file record must NOT delete the folder.
    let repoRecord = makeTestRecord(id: "hf:org/repo", files: [(blobA.path, 2048, [])], rootPath: repo.path)
    let fileRecord = makeTestRecord(id: "hf:org/repo#a.gguf", files: [(blobA.path, 2048, [])], rootPath: blobA.path)

    let plan = RemovalPlanner.plan(record: fileRecord, allRecords: [repoRecord, fileRecord])

    #expect(!plan.deletePaths.contains(repo))
    #expect(plan.deletePaths.isEmpty) // blobA is still referenced by repoRecord
    #expect(plan.sharedFilesKept.map(\.lastPathComponent) == ["a"])
}

@Test func removalPlanCASBlobDeletedOnlyWhenUnreferenced() throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-plan3-\(UUID().uuidString)")
    let cas = hub.appendingPathComponent("blobs/aa", isDirectory: true)
    try FileManager.default.createDirectory(at: cas, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    let casFile = cas.appendingPathComponent("deadbeef")
    try Data(count: 1024).write(to: casFile)

    let keeper = makeTestRecord(id: "hf:org/keeper", files: [(casFile.path, 1024, [])])
    let remover = makeTestRecord(id: "hf:org/remover", files: [(casFile.path, 1024, ["hf:org/keeper"])])

    let planKept = RemovalPlanner.plan(record: remover, allRecords: [keeper, remover])
    #expect(planKept.deletePaths.isEmpty)
    #expect(planKept.sharedFilesKept == [casFile])

    // Now remove BOTH: the blob is no longer referenced and must go.
    let planBoth = RemovalPlanner.plan(recordsToRemove: [remover, keeper], allRecords: [keeper, remover])
    #expect(planBoth.deletePaths.contains(casFile))
    #expect(planBoth.sharedFilesKept.isEmpty)
}

@Test func removalPlanFolderSourceRemovesRootPath() {
    let record = makeTestRecord(
        id: "dir:/tmp/x", source: .folder, files: [], rootPath: "/tmp/definitely-missing-dir"
    )
    let plan = RemovalPlanner.plan(record: record, allRecords: [record])
    #expect(plan.deletePaths == [URL(fileURLWithPath: "/tmp/definitely-missing-dir")])
}

@Test func hfRepoFolderDetection() {
    let hub = URL(fileURLWithPath: "/Users/x/.cache/huggingface/hub")
    #expect(RemovalPlanner.hfRepoFolder(containing: hub.appendingPathComponent("models--org--repo/snapshots/c/model.gguf"))
        == hub.appendingPathComponent("models--org--repo"))
    #expect(RemovalPlanner.hfRepoFolder(containing: hub.appendingPathComponent("blobs/aa/deadbeef")) == nil)
    #expect(RemovalPlanner.hfRepoFolder(containing: URL(fileURLWithPath: "/tmp/x")) == nil)
}

@Test func executorActuallyDeletesAndReports() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wr-exec-\(UUID().uuidString)")
    let file = root.appendingPathComponent("f1")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(count: 5000).write(to: file)
    defer { try? FileManager.default.removeItem(at: root) }

    let plan = RemovalPlan(deletePaths: [file], bytesFreed: 5000)
    let report = await RemovalExecutor.execute(plan: plan, useTrash: false)

    #expect(report.failed.isEmpty)
    #expect(report.deletedPaths == [file])
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(report.bytesFreed > 0)
}

@Test func executorHandlesMissingPathsGracefully() async {
    let plan = RemovalPlan(deletePaths: [URL(fileURLWithPath: "/nonexistent/wr/xyz")])
    let report = await RemovalExecutor.execute(plan: plan, useTrash: false)
    #expect(report.failed.isEmpty) // already gone counts as success
}
import Testing
import Foundation
@testable import WeightroomCore

/// Builds a fake HF hub cache and checks scanning, symlink resolution,
/// partial detection and cross-repo blob sharing.
@Test func hfCacheScansReposWithSymlinksAndPartialStates() async throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-hf-\(UUID().uuidString)")
    let snapshotsRoot = hub.appendingPathComponent("snapshots")
    try FileManager.default.createDirectory(at: snapshotsRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    func makeRepo(_ folder: String) -> URL {
        let repo = hub.appendingPathComponent(folder, isDirectory: true)
        try! FileManager.default.createDirectory(at: repo.appendingPathComponent("refs"), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: repo.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: repo.appendingPathComponent("snapshots"), withIntermediateDirectories: true)
        try! "commitsha123".write(to: repo.appendingPathComponent("refs/main"), atomically: true, encoding: .utf8)
        return repo
    }
    func writeBlob(_ repo: URL, _ name: String, _ content: Data) -> URL {
        let url = repo.appendingPathComponent("blobs").appendingPathComponent(name)
        try! content.write(to: url)
        return url
    }
    func link(_ repo: URL, _ commit: String, _ fileName: String, to blob: URL) {
        let snapDir = repo.appendingPathComponent("snapshots").appendingPathComponent(commit, isDirectory: true)
        try! FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        let linkPath = snapDir.appendingPathComponent(fileName)
        // relative symlink like the real cache: ../../blobs/<name>.
        // relativeTo: makes the destination resolve against snapDir, not CWD.
        try! FileManager.default.createSymbolicLink(
            at: linkPath,
            withDestinationURL: URL(fileURLWithPath: "../../blobs/\(blob.lastPathComponent)", relativeTo: snapDir)
        )
    }

    let configJSON = Data("""
    {"model_type": "qwen3", "torch_dtype": "bfloat16", "max_position_embeddings": 8192}
    """.utf8)
    let readme = Data("""
    ---
    base_model: Qwen/TestModel
    library_name: transformers
    ---
    # Card
    """.utf8)

    // --- Repo 1: complete transformers repo ---
    let repo1 = makeRepo("models--org--repo1")
    let c1 = writeBlob(repo1, "cfgblob", configJSON)
    let w1 = writeBlob(repo1, "weightblob", Data(count: 5000))
    let r1 = writeBlob(repo1, "readmeblob", readme)
    link(repo1, "commitsha123", "config.json", to: c1)
    link(repo1, "commitsha123", "model.safetensors", to: w1)
    link(repo1, "commitsha123", "README.md", to: r1)

    // --- Repo 2: partial (incomplete blob + missing weight) ---
    let repo2 = makeRepo("models--org--repo2")
    let w2 = writeBlob(repo2, "partialweight", Data(count: 1234))
    try! Data(count: 777).write(to: repo2.appendingPathComponent("blobs/deadbeef.incomplete"))
    link(repo2, "commitsha123", "model.safetensors", to: w2)

    // --- Repo 3: empty (refs only) ---
    _ = makeRepo("models--org--repo3")

    // --- Repo 4: dangling symlink ---
    let repo4 = makeRepo("models--org--repo4")
    let c4 = writeBlob(repo4, "cfg", configJSON)
    link(repo4, "commitsha123", "config.json", to: c4)
    let snap4 = repo4.appendingPathComponent("snapshots/commitsha123")
    try! FileManager.default.createSymbolicLink(
        at: snap4.appendingPathComponent("model.safetensors"),
        withDestinationURL: URL(fileURLWithPath: "../../blobs/doesnotexist", relativeTo: snap4)
    )

    // --- Repo 5: multi-GGUF ---
    let repo5 = makeRepo("models--org--repo5")
    let g1 = writeBlob(repo5, "gguf-q4", Data("not-really-gguf".utf8))
    let g2 = writeBlob(repo5, "gguf-q8", Data("also-not-gguf".utf8))
    link(repo5, "commitsha123", "model-Q4_K_M.gguf", to: g1)
    link(repo5, "commitsha123", "model-Q8_0.gguf", to: g2)

    // --- Shared CAS blob between repo6 and repo7 ---
    let cas = hub.appendingPathComponent("blobs/shared", isDirectory: true)
    try! FileManager.default.createDirectory(at: cas, withIntermediateDirectories: true)
    let shared = cas.appendingPathComponent("sharedhash")
    try! Data(count: 9999).write(to: shared)

    let repo6 = makeRepo("models--org--repo6")
    let repo7 = makeRepo("models--org--repo7")
    // snapshots link across repos into the shared CAS (like real Xet storage):
    // from snapshots/<commit>/ the hub root is three levels up.
    for repo in [repo6, repo7] {
        let snapDir = repo.appendingPathComponent("snapshots/commitsha123", isDirectory: true)
        try! FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(
            at: snapDir.appendingPathComponent("model.safetensors"),
            withDestinationURL: URL(fileURLWithPath: "../../../blobs/shared/sharedhash", relativeTo: snapDir)
        )
    }
    let c6 = writeBlob(repo6, "cfg6", configJSON)
    link(repo6, "commitsha123", "config.json", to: c6)

    // --- Scan ---
    let source = HFCacheSource(hubRoot: hub)
    let records = try await source.scan()

    func record(_ id: String) -> ModelRecord? { records.first { $0.id == id } }
    // Expectations use the same allocated-size source the scanner uses, so
    // they hold on any filesystem (APFS block rounding, etc.).
    func alloc(_ url: URL) -> Int64 { DiskUsage.stats(for: url)?.allocatedSize ?? 0 }

    // Repo 1: complete, transformers, base model from README
    let r1rec = record("hf:org/repo1")
    #expect(r1rec != nil)
    #expect(r1rec?.format == .safetensors)
    #expect(r1rec?.status.isComplete == true)
    #expect(r1rec?.baseModelID == "Qwen/TestModel")
    #expect(r1rec?.quant?.label == "BFLOAT16")
    #expect(r1rec?.contextLength == 8192)
    #expect(r1rec?.totalBytes == alloc(w1) + alloc(c1) + alloc(r1))
    #expect(r1rec?.revision == "commitsha123")

    // Repo 2: partial because of the incomplete blob
    let r2rec = record("hf:org/repo2")
    if case .partial(let missing) = r2rec?.status {
        #expect(missing.contains("deadbeef.incomplete"))
    } else {
        Issue.record("repo2 expected partial, got \(String(describing: r2rec?.status))")
    }

    // Repo 3: empty
    let r3rec = record("hf:org/repo3")
    #expect(r3rec?.status == .empty)
    #expect(r3rec?.totalBytes == 0)

    // Repo 4: dangling symlink -> partial listing the missing weight file
    let r4rec = record("hf:org/repo4")
    if case .partial(let missing) = r4rec?.status {
        #expect(missing.contains("model.safetensors"))
    } else {
        Issue.record("repo4 expected partial, got \(String(describing: r4rec?.status))")
    }

    // Repo 5: one record per GGUF file, quant from filename
    let r5q4 = record("hf:org/repo5#model-Q4_K_M.gguf")
    let r5q8 = record("hf:org/repo5#model-Q8_0.gguf")
    #expect(r5q4 != nil)
    #expect(r5q8 != nil)
    #expect(r5q4?.quant?.label == "Q4_K_M")
    #expect(r5q8?.quant?.label == "Q8_0")
    #expect(r5q4?.totalBytes == alloc(g1))

    // Repo 6/7: shared CAS blob counted in total, excluded from exclusive
    let r6 = record("hf:org/repo6")
    let r7 = record("hf:org/repo7")
    #expect(r6 != nil && r7 != nil)
    #expect(r6?.totalBytes == alloc(shared) + alloc(c6))
    #expect(r6?.exclusiveBytes == alloc(c6))                  // shared blob excluded
    #expect(r7?.exclusiveBytes == 0)                          // repo7 only had the shared file
    let sharedRef = r6?.files.first { $0.path.lastPathComponent == "sharedhash" }
    #expect(sharedRef?.sharedWith == ["hf:org/repo7"])

    // Xet orphan detection: the shared blob is referenced, so no orphans;
    // add an unreferenced file and confirm it shows up.
    let referenced = Set(records.flatMap { $0.files.map { $0.path.path } })
    var orphans = HFCacheSource.xetOrphans(hubRoot: hub, referencedPaths: referenced)
    #expect(orphans.fileCount == 0)
    try! Data(count: 42).write(to: cas.appendingPathComponent("orphanfile"))
    orphans = HFCacheSource.xetOrphans(hubRoot: hub, referencedPaths: referenced)
    #expect(orphans.fileCount == 1)
    #expect(orphans.totalBytes == alloc(cas.appendingPathComponent("orphanfile")))
}
/// Split GGUF parts (-0000k-of-0000N) must fold into a single record,
/// not phantom halves — mirrors the FolderSource grouping behavior.
@Test func hfCacheGroupsSplitGGUFPartsIntoOneRecord() async throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-hfsplit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: hub, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    let repo = hub.appendingPathComponent("models--org--splitrepo", isDirectory: true)
    try! FileManager.default.createDirectory(at: repo.appendingPathComponent("refs"), withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: repo.appendingPathComponent("blobs"), withIntermediateDirectories: true)
    try! "commitsha123".write(to: repo.appendingPathComponent("refs/main"), atomically: true, encoding: .utf8)

    func writeBlob(_ name: String, _ content: Data) -> URL {
        let url = repo.appendingPathComponent("blobs").appendingPathComponent(name)
        try! content.write(to: url)
        return url
    }
    func link(_ fileName: String, to blob: URL) {
        let snapDir = repo.appendingPathComponent("snapshots/commitsha123", isDirectory: true)
        try! FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(
            at: snapDir.appendingPathComponent(fileName),
            withDestinationURL: URL(fileURLWithPath: "../../blobs/\(blob.lastPathComponent)", relativeTo: snapDir)
        )
    }

    let g1 = writeBlob("split1", minimalGGUFData(name: "Split Model"))
    let g2 = writeBlob("split2", minimalGGUFData(name: "Split Model"))
    link("model-00001-of-00002.gguf", to: g1)
    link("model-00002-of-00002.gguf", to: g2)

    let records = try await HFCacheSource(hubRoot: hub).scan()

    #expect(records.count == 1)
    let rec = try #require(records.first)
    #expect(rec.id == "hf:org/splitrepo#model")
    #expect(rec.displayName == "model")
    #expect(rec.files.count == 2)
    #expect(rec.status.isComplete)
    #expect(rec.totalBytes == (DiskUsage.stats(for: g1)?.allocatedSize ?? 0) + (DiskUsage.stats(for: g2)?.allocatedSize ?? 0))
    #expect(rec.quant?.label == "IQ3_XS") // minimalGGUFData file_type 22 (canonical)
}

/// Pure grouping: split parts group by directory+prefix; plain quants stay singles.
@Test func groupSplitSnapFilesPartitionsPartsAndSingles() throws {
    func snap(_ rel: String) -> HFCacheSource.ResolvedSnapFile {
        HFCacheSource.ResolvedSnapFile(relPath: rel, finalPath: URL(fileURLWithPath: "/x/" + rel), exists: true)
    }
    let (groups, singles) = HFCacheSource.groupSplitSnapFiles([
        snap("model-00001-of-00002.gguf"),
        snap("model-00002-of-00002.gguf"),
        snap("other-Q4_K_M.gguf"),
    ])
    #expect(groups.count == 1)
    #expect(groups.values.first?.expected == 2)
    #expect(groups.values.first?.parts.count == 2)
    #expect(singles.count == 1)
    #expect(singles.first?.relPath == "other-Q4_K_M.gguf")

    #expect(HFCacheSource.stripSplitSuffix("model-00001-of-00002.gguf") == "model")
    #expect(HFCacheSource.stripSplitSuffix("plain.gguf") == nil)
}

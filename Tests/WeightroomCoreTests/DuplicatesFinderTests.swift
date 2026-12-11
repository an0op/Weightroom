import Testing
import Foundation
@testable import WeightroomCore

// MARK: - Fixture helpers

func writeTestFile(_ dir: URL, _ name: String, _ data: Data) throws -> URL {
    let url = dir.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

/// FileRef built from real disk stats (real inode key, sizes).
func testFileRef(for url: URL) throws -> FileRef {
    guard let stats = DiskUsage.stats(for: url) else {
        Issue.record("DiskUsage.stats failed for \(url.path)")
        return FileRef(path: url, logicalSize: 0, allocatedSize: 0)
    }
    return FileRef(
        path: url,
        logicalSize: stats.logicalSize,
        allocatedSize: stats.allocatedSize,
        inodeKey: stats.inodeKey
    )
}

func makeRecord(
    id: String,
    source: SourceKind,
    refs: [FileRef],
    rootPath: URL
) -> ModelRecord {
    let bytes = refs.map(\.allocatedSize).reduce(0, +)
    return ModelRecord(
        id: id,
        source: source,
        displayName: id,
        format: .gguf,
        familyKey: id,
        status: .complete,
        files: refs,
        exclusiveBytes: bytes,
        totalBytes: bytes,
        rootPath: rootPath
    )
}

// MARK: - Detection

@Test func finderGroupsByteIdenticalCopies() async throws {
    let root = try makeTempDir("dups")
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(repeating: 0xAB, count: 4096)
    let dirX = root.appendingPathComponent("x", isDirectory: true)
    let dirY = root.appendingPathComponent("y", isDirectory: true)
    try FileManager.default.createDirectory(at: dirX, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirY, withIntermediateDirectories: true)

    let r1 = makeRecord(id: "rec1", source: .folder, refs: [try testFileRef(for: try writeTestFile(dirX, "model.gguf", data))], rootPath: dirX)
    let r2 = makeRecord(id: "rec2", source: .folder, refs: [try testFileRef(for: try writeTestFile(dirY, "model.gguf", data))], rootPath: dirY)

    let groups = await DuplicatesFinder.findDuplicates(in: [r1, r2], minBytes: 1)

    #expect(groups.count == 1)
    let group = try #require(groups.first)
    #expect(group.instances.count == 2)
    #expect(group.wastedBytes == group.instances[1].allocatedBytes)
    // Same source rank → lexicographic path decides the keeper: "x" < "y".
    #expect(group.instances[0].path.deletingLastPathComponent().lastPathComponent == "x")
    #expect(group.instances[1].path.deletingLastPathComponent().lastPathComponent == "y")
}

@Test func finderIgnoresSameSizeDifferentContent() async throws {
    let root = try makeTempDir("dupsdiff")
    defer { try? FileManager.default.removeItem(at: root) }
    let dirA = root.appendingPathComponent("a", isDirectory: true)
    let dirB = root.appendingPathComponent("b", isDirectory: true)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

    let r1 = makeRecord(id: "rec1", source: .folder, refs: [try testFileRef(for: try writeTestFile(dirA, "m.gguf", Data(repeating: 0x01, count: 2048)))], rootPath: dirA)
    let r2 = makeRecord(id: "rec2", source: .folder, refs: [try testFileRef(for: try writeTestFile(dirB, "m.gguf", Data(repeating: 0x02, count: 2048)))], rootPath: dirB)

    let groups = await DuplicatesFinder.findDuplicates(in: [r1, r2], minBytes: 1)
    #expect(groups.isEmpty)
}

@Test func finderTreatsSharedInodeAsOneFile() async throws {
    // Simulates HF CAS / hard links: the same inode referenced by two
    // records is one physical file, never a duplicate of itself.
    let root = try makeTempDir("dupsshared")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try writeTestFile(root, "shared.bin", Data(repeating: 0x77, count: 2048))
    let ref = try testFileRef(for: file)

    let r1 = makeRecord(id: "recA", source: .hfCache, refs: [ref], rootPath: root)
    let r2 = makeRecord(id: "recB", source: .hfCache, refs: [ref], rootPath: root)

    let groups = await DuplicatesFinder.findDuplicates(in: [r1, r2], minBytes: 1)
    #expect(groups.isEmpty)
}

@Test func finderRespectsMinBytesFloor() async throws {
    let root = try makeTempDir("dupsfloor")
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(repeating: 0x33, count: 512)
    let dirX = root.appendingPathComponent("x", isDirectory: true)
    let dirY = root.appendingPathComponent("y", isDirectory: true)
    try FileManager.default.createDirectory(at: dirX, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirY, withIntermediateDirectories: true)

    let r1 = makeRecord(id: "rec1", source: .folder, refs: [try testFileRef(for: try writeTestFile(dirX, "m.gguf", data))], rootPath: dirX)
    let r2 = makeRecord(id: "rec2", source: .folder, refs: [try testFileRef(for: try writeTestFile(dirY, "m.gguf", data))], rootPath: dirY)

    #expect(await DuplicatesFinder.findDuplicates(in: [r1, r2], minBytes: 1024).isEmpty)
    #expect(await DuplicatesFinder.findDuplicates(in: [r1, r2], minBytes: 1).count == 1)
}

@Test func finderKeepsManagedStoreCopyFirst() async throws {
    let root = try makeTempDir("dupskeeper")
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(repeating: 0x5C, count: 3000)
    let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
    let folderDir = root.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

    let cacheRef = try testFileRef(for: try writeTestFile(cacheDir, "m.gguf", data))
    let folderRef = try testFileRef(for: try writeTestFile(folderDir, "m.gguf", data))
    let cacheRec = makeRecord(id: "hf:org/repo", source: .hfCache, refs: [cacheRef], rootPath: cacheDir)
    let folderRec = makeRecord(id: "file:folder", source: .folder, refs: [folderRef], rootPath: folderDir)

    let groups = await DuplicatesFinder.findDuplicates(in: [folderRec, cacheRec], minBytes: 1)

    let group = try #require(groups.first)
    #expect(group.instances[0].source == .hfCache)
    #expect(group.instances[1].source == .folder)
    #expect(group.wastedBytes == group.instances[1].allocatedBytes)
}

@Test func finderPrefersShallowerCopyAsKeeper() async throws {
    // The nested copy sorts lexicographically first ("a/inner" < "b") but is
    // deeper — depth must win so the parent-directory copy is kept.
    let root = try makeTempDir("dupsdepth")
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(repeating: 0x9E, count: 1500)
    let nested = root.appendingPathComponent("a/inner", isDirectory: true)
    let outer = root.appendingPathComponent("b", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)

    let rNested = makeRecord(id: "rec1", source: .folder, refs: [try testFileRef(for: try writeTestFile(nested, "model.gguf", data))], rootPath: nested)
    let rOuter = makeRecord(id: "rec2", source: .folder, refs: [try testFileRef(for: try writeTestFile(outer, "model.gguf", data))], rootPath: outer)

    let groups = await DuplicatesFinder.findDuplicates(in: [rNested, rOuter], minBytes: 1)

    let group = try #require(groups.first)
    #expect(group.instances[0].path.deletingLastPathComponent().lastPathComponent == "b")
    #expect(group.instances[1].path.deletingLastPathComponent().lastPathComponent == "inner")
}

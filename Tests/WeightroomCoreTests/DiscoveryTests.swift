import Testing
import Foundation
@testable import WeightroomCore

/// Tests for split-GGUF grouping and disk-wide store discovery.
/// All persistence/fixtures use explicit temp URLs — no global state.
struct DiscoveryTests {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wr-\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: groupSplitGGUFs (pure)

    @Test func splitGroupingSeparatesPartsAndSingles() {
        let dir = URL(fileURLWithPath: "/models")
        let files = [
            dir.appendingPathComponent("Flash-IQ3_S-00001-of-00002.gguf"),
            dir.appendingPathComponent("Flash-IQ3_S-00002-of-00002.gguf"),
            dir.appendingPathComponent("mmproj-Flash-BF16.gguf"),
            dir.appendingPathComponent("solo-model.gguf"),
        ]
        let (groups, singles) = FolderSource.groupSplitGGUFs(files)
        #expect(groups.count == 1)
        let group = groups.values.first!
        #expect(group.expected == 2)
        #expect(group.parts.count == 2)
        #expect(singles.map(\.lastPathComponent).sorted() == ["mmproj-Flash-BF16.gguf", "solo-model.gguf"])
    }

    @Test func splitGroupingTreatsOneOfOneAsSingle() {
        let dir = URL(fileURLWithPath: "/models")
        let files = [dir.appendingPathComponent("Weird-00001-of-00001.gguf")]
        let (groups, singles) = FolderSource.groupSplitGGUFs(files)
        #expect(groups.isEmpty)
        #expect(singles.count == 1)
    }

    @Test func splitGroupingKeepsDifferentDirectoriesApart() {
        let a = URL(fileURLWithPath: "/models/a")
        let b = URL(fileURLWithPath: "/models/b")
        let files = [
            a.appendingPathComponent("M-00001-of-00002.gguf"),
            b.appendingPathComponent("M-00002-of-00002.gguf"),
        ]
        let (groups, _) = FolderSource.groupSplitGGUFs(files)
        #expect(groups.count == 2) // same name, different dirs → separate groups
    }

    // MARK: splitGGUFRecord

    @Test func splitRecordReportsMissingParts() throws {
        let temp = try makeTempDir("splitrec")
        defer { try? FileManager.default.removeItem(at: temp) }

        // Parts 1 and 3 of 3 exist; part 2 is missing.
        let p1 = temp.appendingPathComponent("Flash-IQ3_S-00001-of-00003.gguf")
        let p3 = temp.appendingPathComponent("Flash-IQ3_S-00003-of-00003.gguf")
        try Data("not-really-gguf".utf8).write(to: p1)
        try Data("not-really-gguf".utf8).write(to: p3)

        let record = try FolderSource.splitGGUFRecord(parts: [p1, p3], expected: 3)
        #expect(record.displayName == "Flash-IQ3_S")
        #expect(record.format == .gguf)
        #expect(record.files.count == 2)
        if case .partial(let missing) = record.status {
            #expect(missing.count == 1)
            #expect(missing[0].contains("00002"))
        } else {
            Issue.record("expected partial status, got \(record.status)")
        }
    }

    // MARK: collapseNested (pure)

    @Test func collapseMergesNestedCandidatesIntoAncestor() {
        let parent = ModelStoreDiscovery.Candidate(
            path: URL(fileURLWithPath: "/Users/x/store"),
            weightFileCount: 2, totalBytes: 100, extensions: ["gguf"])
        let nested = ModelStoreDiscovery.Candidate(
            path: URL(fileURLWithPath: "/Users/x/store/models/IQ3_S"),
            weightFileCount: 3, totalBytes: 500, extensions: ["gguf", "bin"])
        let sibling = ModelStoreDiscovery.Candidate(
            path: URL(fileURLWithPath: "/Users/x/other"),
            weightFileCount: 1, totalBytes: 300, extensions: ["safetensors"])

        let result = ModelStoreDiscovery.collapseNested([nested, sibling, parent])
        #expect(result.count == 2)
        let merged = result.first { $0.path.path == "/Users/x/store" }!
        #expect(merged.weightFileCount == 5)
        #expect(merged.totalBytes == 600)
        #expect(merged.extensions.sorted() == ["bin", "gguf"])
    }

    // MARK: find integration

    @Test func candidatesFindsStoresAndSkipsCovered() throws {
        let root = try makeTempDir("discover-root")
        defer { try? FileManager.default.removeItem(at: root) }

        // storeA with a nested subdir, storeB as a second store, and noise.
        let storeA = root.appendingPathComponent("storeA", isDirectory: true)
        let storeASub = storeA.appendingPathComponent("models/IQ3_S", isDirectory: true)
        let storeB = root.appendingPathComponent("storeB", isDirectory: true)
        let noise = root.appendingPathComponent("node_modules/pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: storeASub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: noise, withIntermediateDirectories: true)

        let blob = Data(count: 60 * 1024 * 1024) // above the 50 MB threshold
        try blob.write(to: storeA.appendingPathComponent("M-00001-of-00002.gguf"))
        try blob.write(to: storeASub.appendingPathComponent("shard.safetensors"))
        try blob.write(to: storeB.appendingPathComponent("model.safetensors"))
        try blob.write(to: noise.appendingPathComponent("junk.bin"))
        // Small file must be ignored.
        try Data(count: 1024).write(to: storeB.appendingPathComponent("tiny.gguf"))

        let candidates = ModelStoreDiscovery.candidates(roots: [root], excluding: [])
        // find reports real (symlink-resolved) paths — compare canonically.
        func canonical(_ url: URL) -> String { ModelStoreDiscovery.normalized(url) }
        let paths = candidates.map { canonical($0.path) }

        // storeA survives with its nested dir merged in; storeB present;
        // node_modules pruned.
        #expect(paths.contains(canonical(storeA)))
        #expect(paths.contains(canonical(storeB)))
        #expect(!paths.contains(canonical(storeASub)))
        #expect(!paths.contains(where: { $0.contains("node_modules") }))

        let a = candidates.first { canonical($0.path) == canonical(storeA) }!
        #expect(a.weightFileCount == 2) // merged nested shard
        let b = candidates.first { canonical($0.path) == canonical(storeB) }!
        #expect(b.weightFileCount == 1) // tiny file ignored
    }
}
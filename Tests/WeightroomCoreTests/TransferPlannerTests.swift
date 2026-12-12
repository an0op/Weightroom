import Testing
import Foundation
@testable import WeightroomCore

/// Tests for the pure ferry planner: destination layouts, dedupe, capacity
/// gate, sanitization, sha-name detection, README.
struct TransferPlannerTests {

    // MARK: - Fixtures

    private let ollamaRoot = URL(fileURLWithPath: "/tmp/wr-test-ollama")
    private let hfRoot = URL(fileURLWithPath: "/tmp/wr-test-hf")
    private let volumeRoot = URL(fileURLWithPath: "/Volumes/FERRY/Weightroom Ferry")

    private func file(_ path: String, _ bytes: Int64 = 1_000) -> FileRef {
        FileRef(path: URL(fileURLWithPath: path), logicalSize: bytes, allocatedSize: bytes)
    }

    private func record(id: String = "rec-1",
                        name: String = "Test Model",
                        source: SourceKind = .hfCache,
                        files: [FileRef] = []) -> ModelRecord {
        ModelRecord(
            id: id,
            source: source,
            displayName: name,
            format: .safetensors,
            quant: nil,
            familyKey: "test",
            status: .complete,
            files: files,
            exclusiveBytes: files.map(\.logicalSize).reduce(0, +),
            totalBytes: files.map(\.logicalSize).reduce(0, +),
            rootPath: URL(fileURLWithPath: "/tmp/\(id)"),
            modifiedAt: Date()
        )
    }

    private func volume(free: Int64 = 1 << 40) -> ExternalVolume {
        ExternalVolume(url: URL(fileURLWithPath: "/Volumes/FERRY"),
                       name: "FERRY", totalBytes: 2 << 40, freeBytes: free,
                       fileSystem: "exfat", isRemovable: true, isReadOnly: false)
    }

    // MARK: - destinationURL layouts

    @Test func ollamaFilesMirrorModelsTree() {
        let rec = record(source: .ollama)
        let manifest = file("/tmp/wr-test-ollama/manifests/registry.ollama.ai/library/llama/latest")
        let blob = file("/tmp/wr-test-ollama/blobs/sha256-abcdef", 5_000)

        let manifestDest = TransferPlanner.destinationURL(for: manifest, record: rec,
                                                          volumeRoot: volumeRoot,
                                                          ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        let blobDest = TransferPlanner.destinationURL(for: blob, record: rec,
                                                      volumeRoot: volumeRoot,
                                                      ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(manifestDest.path == "/Volumes/FERRY/Weightroom Ferry/ollama/manifests/registry.ollama.ai/library/llama/latest")
        #expect(blobDest.path == "/Volumes/FERRY/Weightroom Ferry/ollama/blobs/sha256-abcdef")
    }

    @Test func hfFilesMirrorHubTree() {
        let rec = record(source: .hfCache)
        let f = file("/tmp/wr-test-hf/models--org--repo/snapshots/abc123/model.safetensors", 9_000)
        let dest = TransferPlanner.destinationURL(for: f, record: rec,
                                                  volumeRoot: volumeRoot,
                                                  ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(dest.path == "/Volumes/FERRY/Weightroom Ferry/hf/models--org--repo/snapshots/abc123/model.safetensors")
    }

    @Test func folderModelsLandInModelsFolder() {
        let rec = record(name: "My Model", source: .folder)
        let f = file("/Users/x/models/My Model/weights.bin", 2_000)
        let dest = TransferPlanner.destinationURL(for: f, record: rec,
                                                  volumeRoot: volumeRoot,
                                                  ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(dest.path == "/Volumes/FERRY/Weightroom Ferry/models/My-Model/weights.bin")
    }

    @Test func ollamaFileOutsideModelsRootFallsBack() {
        let rec = record(source: .ollama)
        let stray = file("/tmp/somewhere-else/model.bin")
        let dest = TransferPlanner.destinationURL(for: stray, record: rec,
                                                  volumeRoot: volumeRoot,
                                                  ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(dest.path == "/Volumes/FERRY/Weightroom Ferry/models/Test-Model/model.bin")
    }

    // MARK: - sanitization

    @Test func sanitizeComponentReplacesUnsafeChars() {
        #expect(TransferPlanner.sanitizeComponent("Qwen/Qwen3 8B") == "Qwen-Qwen3-8B")
        #expect(TransferPlanner.sanitizeComponent("safe-name_v1.2") == "safe-name_v1.2")
        #expect(TransferPlanner.sanitizeComponent("") == "model")
        #expect(TransferPlanner.sanitizeComponent("///") == "model")
    }

    // MARK: - sha name detection

    @Test func sha256NameIsExactly64Hex() {
        let hex64 = String(repeating: "a", count: 64)
        #expect(TransferPlanner.isSHA256Name(hex64))
        #expect(!TransferPlanner.isSHA256Name(String(repeating: "a", count: 63)))
        #expect(!TransferPlanner.isSHA256Name(String(repeating: "a", count: 65)))
        #expect(!TransferPlanner.isSHA256Name(hex64 + "g"))
        #expect(!TransferPlanner.isSHA256Name("model.safetensors"))
    }

    @Test func ollamaPrefixedBlobNamesAreRecognized() {
        // On-disk ollama blobs: sha256-<64hex>
        let hex64 = String(repeating: "ab", count: 32)
        let prefixed = "sha256-\(hex64)"
        #expect(TransferPlanner.isSHA256Name(prefixed))
        #expect(TransferPlanner.expectedDigest(from: prefixed) == hex64)
        #expect(TransferPlanner.expectedDigest(from: hex64) == hex64)
        // Wrong lengths / non-hex after the prefix → no verification.
        #expect(!TransferPlanner.isSHA256Name("sha256-\(hex64)0"))
        #expect(!TransferPlanner.isSHA256Name("sha256-zzz"))
        #expect(!TransferPlanner.isSHA256Name("SHA256-\(hex64)"))
        #expect(TransferPlanner.expectedDigest(from: "sha256-zzz") == nil)
    }

    // MARK: - plan()

    @Test func planCountsSharedFilesOnce() {
        // Real-world shared file: two ollama manifests referencing the same blob.
        let blob = file("/tmp/wr-test-ollama/blobs/sha256-aaa", 4_000)
        let r1 = record(id: "r1", name: "llama3:8b", source: .ollama,
                        files: [file("/tmp/wr-test-ollama/manifests/m8b", 100), blob])
        let r2 = record(id: "r2", name: "llama3:70b", source: .ollama,
                        files: [file("/tmp/wr-test-ollama/manifests/m70b", 100), blob])

        let plan = TransferPlanner.plan(records: [r1, r2], volume: volume(),
                                        ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(plan != nil)
        // 4 legs total, but the shared blob copies once → 3 unique.
        #expect(plan!.uniqueFiles.count == 3)
        #expect(plan!.totalBytes == 4_200)
        #expect(plan!.records.count == 2)
        #expect(plan!.records[0].displayName == "llama3:8b")
        #expect(plan!.records[1].displayName == "llama3:70b")
    }

    @Test func planCopiesSharedFileTwiceWhenDestinationsDiffer() {
        // Same source file, different fallback folders (distinct display names)
        // → each model folder must be self-contained, so both legs copy.
        let shared = file("/tmp/shared/weights.bin", 4_000)
        let r1 = record(id: "r1", name: "Alpha", files: [shared])
        let r2 = record(id: "r2", name: "Beta", files: [shared])
        let plan = TransferPlanner.plan(records: [r1, r2], volume: volume())
        #expect(plan!.uniqueFiles.count == 2)
        #expect(plan!.totalBytes == 8_000)
    }

    @Test func planDropsEmptyRecordsAndReturnsNilWhenAllEmpty() {
        let empty = record(id: "r1", files: [])
        #expect(TransferPlanner.plan(records: [empty], volume: volume()) == nil)

        let mixed = [empty, record(id: "r2", files: [file("/tmp/x.bin", 10)])]
        let plan = TransferPlanner.plan(records: mixed, volume: volume())
        #expect(plan?.records.count == 1)
    }

    @Test func capacityGateRefusesWithExactShortfall() {
        let rec = record(files: [file("/tmp/big.bin", 1_000_000)])
        let tight = volume(free: 500_000)
        let plan = TransferPlanner.plan(records: [rec], volume: tight)
        #expect(plan != nil)
        #expect(!plan!.fitsOnVolume)
        #expect(plan!.shortfallBytes == 1_000_000 + 8_192 - 500_000)

        let roomy = volume(free: 2_000_000)
        #expect(TransferPlanner.plan(records: [rec], volume: roomy)!.fitsOnVolume)
    }

    @Test func planLayoutsFollowSourceKind() {
        let ollamaRec = record(id: "o", name: "llama3", source: .ollama,
                               files: [file("/tmp/wr-test-ollama/blobs/sha256-zzz", 7_000)])
        let plan = TransferPlanner.plan(records: [ollamaRec], volume: volume(),
                                        ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(plan!.uniqueFiles.first?.destination.path
                == "/Volumes/FERRY/Weightroom Ferry/ollama/blobs/sha256-zzz")
        // 64-hex name → blob verification armed
        #expect(plan!.uniqueFiles.first?.isOllamaBlob == false) // "sha256-zzz" is not bare hex
    }

    @Test func bareHexBlobGetsShaVerification() {
        let hex = String(repeating: "ab", count: 32) // 64 chars
        let rec = record(id: "o", source: .ollama,
                         files: [file("/tmp/wr-test-ollama/blobs/\(hex)", 7_000)])
        let plan = TransferPlanner.plan(records: [rec], volume: volume(),
                                        ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        let item = plan!.uniqueFiles.first!
        #expect(item.isOllamaBlob)
        #expect(item.expectedSHA256 == hex)
    }

    // MARK: - README

    @Test func readmeListsModelsAndEnvHints() {
        let rec = record(name: "Qwen3-8B", files: [file("/tmp/q.bin", 2_000)])
        let plan = TransferPlanner.plan(records: [rec], volume: volume())
        let text = plan!.readmeText
        #expect(text.contains("Qwen3-8B"))
        #expect(text.contains("OLLAMA_MODELS"))
        #expect(text.contains("HF_HUB_CACHE"))
        #expect(text.contains("Weightroom Ferry"))
    }

    @Test func relativePathRejectsSiblings() {
        let root = URL(fileURLWithPath: "/tmp/root")
        #expect(TransferPlanner.relativePath(of: URL(fileURLWithPath: "/tmp/root/a/b"), under: root) == "a/b")
        #expect(TransferPlanner.relativePath(of: URL(fileURLWithPath: "/tmp/other/a"), under: root) == nil)
        #expect(TransferPlanner.relativePath(of: URL(fileURLWithPath: "/tmp/rootx/a"), under: root) == nil)
    }

    // MARK: - Ollama manifests

    private func tempManifest(name: String, contents: String = "{\"schemaVersion\":2}") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wr-manifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func ollamaManifestIncludedInPlan() throws {
        let manifest = try tempManifest(name: "latest")
        let blob = file("/tmp/wr-test-ollama/blobs/sha256-aaa", 4_000)
        let rec = ModelRecord(
            id: "ollama:nomic-embed-text:latest", source: .ollama,
            displayName: "nomic-embed-text:latest", format: .ollamaGGUF,
            quant: nil, familyKey: "nomic", status: .complete,
            files: [blob], exclusiveBytes: 4_000, totalBytes: 4_000,
            rootPath: manifest, modifiedAt: Date()
        )
        let plan = TransferPlanner.plan(records: [rec], volume: volume(),
                                        ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(plan != nil)
        // Manifest + blob = 2 unique legs.
        #expect(plan!.uniqueFiles.count == 2)
        let manifestLeg = plan!.uniqueFiles.first { $0.source == manifest }
        #expect(manifestLeg != nil)
        #expect(manifestLeg!.destination.path
                == "/Volumes/FERRY/Weightroom Ferry/models/nomic-embed-text-latest/latest")
        // Manifest bytes count toward the total.
        #expect(plan!.totalBytes == 4_000 + manifestLeg!.bytes)
    }

    @Test func ollamaManifestLandsUnderOllamaRootWhenInTree() throws {
        // Manifest inside the ollama tree → mirrors to ollama/manifests/...
        let modelsRoot = URL(fileURLWithPath: "/tmp/wr-test-ollama")
        let manifestDir = modelsRoot
            .appendingPathComponent("manifests/registry.ollama.ai/library/nomic-embed-text", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        let manifest = manifestDir.appendingPathComponent("latest")
        try "{\"schemaVersion\":2}".write(to: manifest, atomically: true, encoding: .utf8)

        let rec = ModelRecord(
            id: "ollama:nomic-embed-text:latest", source: .ollama,
            displayName: "nomic-embed-text:latest", format: .ollamaGGUF,
            quant: nil, familyKey: "nomic", status: .complete,
            files: [], exclusiveBytes: 0, totalBytes: 0,
            rootPath: manifest, modifiedAt: Date()
        )
        let plan = TransferPlanner.plan(records: [rec], volume: volume(),
                                        ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(plan != nil)
        #expect(plan!.uniqueFiles.first?.destination.path
                == "/Volumes/FERRY/Weightroom Ferry/ollama/manifests/registry.ollama.ai/library/nomic-embed-text/latest")
    }

    @Test func missingManifestIsSkippedGracefully() {
        let rec = ModelRecord(
            id: "ollama:ghost:latest", source: .ollama,
            displayName: "ghost:latest", format: .ollamaGGUF,
            quant: nil, familyKey: "ghost", status: .complete,
            files: [file("/tmp/wr-test-ollama/blobs/sha256-bbb", 100)],
            exclusiveBytes: 100, totalBytes: 100,
            rootPath: URL(fileURLWithPath: "/tmp/definitely-not-here/latest"),
            modifiedAt: Date()
        )
        let plan = TransferPlanner.plan(records: [rec], volume: volume(),
                                        ollamaRoot: ollamaRoot, hfRoot: hfRoot)
        #expect(plan != nil)
        #expect(plan!.uniqueFiles.count == 1) // blob only
    }

    @Test func folderRecordsNeverGetManifests() throws {
        let fake = try tempManifest(name: "stray.json")
        let rec = record(name: "Folder Model", source: .folder,
                         files: [file("/tmp/folder-model/weights.bin", 500)])
        // Point a folder record's rootPath at a real file — resolver must ignore it.
        let recWithRoot = ModelRecord(
            id: rec.id, source: rec.source, displayName: rec.displayName,
            format: rec.format, quant: rec.quant, familyKey: rec.familyKey,
            status: rec.status, files: rec.files,
            exclusiveBytes: rec.exclusiveBytes, totalBytes: rec.totalBytes,
            rootPath: fake, modifiedAt: rec.modifiedAt
        )
        let plan = TransferPlanner.plan(records: [recWithRoot], volume: volume())
        #expect(plan != nil)
        #expect(plan!.uniqueFiles.count == 1)
    }
}
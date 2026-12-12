import Testing
import Foundation
@testable import WeightroomCore

// MARK: - Fixture helpers (littleEndianData / ggufString live in ParserTests.swift)

/// Minimal but valid GGUF v3 file with one KV name + one tensor.
func minimalGGUFData(name: String = "Folder Model", fileType: UInt32 = 22) -> Data {
    var g = Data()
    g.append(Data("GGUF".utf8))
    g.append(littleEndianData(UInt32(3)))     // version
    g.append(littleEndianData(UInt64(1)))     // tensor count
    g.append(littleEndianData(UInt64(2)))     // kv count

    g.append(ggufString("general.name")); g.append(littleEndianData(UInt32(8))); g.append(ggufString(name))
    g.append(ggufString("general.file_type")); g.append(littleEndianData(UInt32(4))); g.append(littleEndianData(UInt32(fileType)))

    // One tensor: shape [50] → 50 params.
    g.append(ggufString("output.weight")); g.append(littleEndianData(UInt32(1)))
    g.append(littleEndianData(UInt64(50)))
    g.append(littleEndianData(UInt32(0))); g.append(littleEndianData(UInt64(0)))
    g.append(Data(count: 64))                 // trailing tensor data
    return g
}

/// Minimal valid safetensors file: 2 tensors, 210 params, BF16.
func minimalSafetensorsData() -> Data {
    let headerJSON: [String: Any] = [
        "weight": ["dtype": "BF16", "shape": [10, 20], "data_offsets": [0, 400]],
        "bias": ["dtype": "BF16", "shape": [10], "data_offsets": [400, 420]],
        "__metadata__": ["format": "pt"],
    ]
    let json = try! JSONSerialization.data(withJSONObject: headerJSON)
    var data = littleEndianData(UInt64(json.count))
    data.append(json)
    data.append(Data(count: 420))
    return data
}

func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-\(prefix)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Scanning

@Test func folderSourceFindsStandaloneGGUF() throws {
    let dir = try makeTempDir("fsgguf")
    defer { try? FileManager.default.removeItem(at: dir) }
    try minimalGGUFData().write(to: dir.appendingPathComponent("mymodel.gguf"))

    let records = try FolderSource.scan(folder: dir)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("file:"))
    #expect(record.source == .folder)
    #expect(record.format == .gguf)
    #expect(record.displayName == "mymodel")
    #expect(record.quant?.label == "IQ3_XS")   // file_type 22 (canonical LlamaFileType)
    #expect(record.status.isComplete)
    #expect(record.totalBytes > 0)
    #expect(record.files.count == 1)
}

@Test func folderSourceFindsSafetensorsDirectory() throws {
    let root = try makeTempDir("fsst")
    defer { try? FileManager.default.removeItem(at: root) }
    let modelDir = root.appendingPathComponent("my-transformers-model", isDirectory: true)
    try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
    try minimalSafetensorsData().write(to: modelDir.appendingPathComponent("model-00001-of-00002.safetensors"))
    try Data(count: 100).write(to: modelDir.appendingPathComponent("model-00002-of-00002.safetensors"))
    try Data("""
    {"model_type": "testarch"}
    """.utf8).write(to: modelDir.appendingPathComponent("config.json"))

    let records = try FolderSource.scan(folder: root)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("dir:"))
    #expect(record.source == .folder)
    #expect(record.format == .safetensors)
    #expect(record.displayName == "my-transformers-model")
    #expect(record.paramCount == 210)
    #expect(record.quant?.label == "BF16")
    #expect(record.architecture == "testarch")
    #expect(record.status.isComplete)
    #expect(record.files.count == 2)
}

@Test func folderSourceDetectsMLXDirectory() throws {
    let root = try makeTempDir("fsmlx")
    defer { try? FileManager.default.removeItem(at: root) }
    let modelDir = root.appendingPathComponent("qwen-mlx-4bit", isDirectory: true)
    try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
    // MLX weights are typically .npz (or safetensors); npz-only ⇒ MLX format.
    try Data(count: 2048).write(to: modelDir.appendingPathComponent("model.safetensors.npz"))
    try Data("""
    {"model_type": "qwen3"}
    """.utf8).write(to: modelDir.appendingPathComponent("config.json"))

    let records = try FolderSource.scan(folder: root)

    let record = try #require(records.first)
    #expect(record.format == .mlx)
    #expect(record.quant?.label == "4-bit") // from folder name hint
    #expect(record.architecture == "qwen3")
    #expect(record.status.isComplete)
}

@Test func folderSourceFindsNestedWeights() throws {
    let root = try makeTempDir("fsnested")
    defer { try? FileManager.default.removeItem(at: root) }
    let deep = root.appendingPathComponent("a/b/c", isDirectory: true)
    try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
    try minimalGGUFData().write(to: deep.appendingPathComponent("deep.gguf"))

    let records = try FolderSource.scan(folder: root)

    #expect(records.count == 1)
    #expect(records.first?.displayName == "deep")
}

@Test func folderSourceMixedContentsYieldTwoRecords() throws {
    let root = try makeTempDir("fsmixed")
    defer { try? FileManager.default.removeItem(at: root) }
    try minimalGGUFData().write(to: root.appendingPathComponent("standalone.gguf"))
    let modelDir = root.appendingPathComponent("sub-model", isDirectory: true)
    try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
    try minimalSafetensorsData().write(to: modelDir.appendingPathComponent("model.safetensors"))

    let records = try FolderSource.scan(folder: root)

    #expect(records.count == 2)
    #expect(records.contains { $0.id.hasPrefix("file:") })
    #expect(records.contains { $0.id.hasPrefix("dir:") })
}

@Test func folderSourceIgnoresFoldersWithoutWeights() throws {
    let root = try makeTempDir("fsempty")
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("notes".utf8).write(to: root.appendingPathComponent("readme.txt"))
    let sub = root.appendingPathComponent("pics", isDirectory: true)
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    try Data(count: 10).write(to: sub.appendingPathComponent("photo.png"))

    let records = try FolderSource.scan(folder: root)
    #expect(records.isEmpty)
}

@Test func folderSourceRejectsCacheRoots() throws {
    // The Ollama models root is owned by OllamaSource; scanning it as a
    // folder must be refused before any walking happens.
    #expect(throws: FolderSource.FolderError.self) {
        _ = try FolderSource.scan(folder: ModelPaths.ollamaModelsRoot)
    }
    #expect(throws: FolderSource.FolderError.self) {
        _ = try FolderSource.scan(folder: ModelPaths.hfHubRoot)
    }
}

// MARK: - Registry persistence

@Test func folderRegistryAddRemoveAndPersist() throws {
    let tempState = try makeTempDir("fsreg")
    defer { try? FileManager.default.removeItem(at: tempState) }
    // Explicit store URL — no shared global state, no races with other tests.
    let storeFile = tempState.appendingPathComponent("folder-sources.json")

    let dirA = try makeTempDir("fsreg-a")
    let dirB = try makeTempDir("fsreg-b")
    defer {
        try? FileManager.default.removeItem(at: dirA)
        try? FileManager.default.removeItem(at: dirB)
    }

    var registry = FolderSourceRegistry.load(from: storeFile)
    #expect(registry.entries.isEmpty)

    registry.add(path: dirA)
    registry.add(path: dirA) // duplicate — ignored
    registry.add(path: dirB)
    #expect(registry.entries.count == 2)

    // Persistence round-trip.
    let reloaded = FolderSourceRegistry.load(from: storeFile)
    #expect(reloaded.entries.count == 2)

    registry.remove(path: dirA)
    #expect(registry.entries.count == 1)
    #expect(FolderSourceRegistry.load(from: storeFile).entries.count == 1)
}

import Testing
import Foundation
@testable import WeightroomCore

@Test func userMetadataFavoritesTagsAndPersistence() throws {
    let tempState = FileManager.default.temporaryDirectory
        .appendingPathComponent("wr-um-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempState, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempState) }
    // Explicit store URL — no shared global state, no races with other tests.
    let storeFile = tempState.appendingPathComponent("user-metadata.json")

    var meta = UserMetadata.load(from: storeFile)
    #expect(meta.favorites.isEmpty)

    meta.toggleFavorite("hf:org/repo")
    #expect(meta.isFavorite("hf:org/repo"))
    meta.toggleFavorite("hf:org/repo")
    #expect(!meta.isFavorite("hf:org/repo"))

    meta.toggleFavorite("hf:org/repo")
    meta.addTag("Daily Driver", to: "hf:org/repo")
    meta.addTag("daily driver", to: "hf:org/repo") // duplicate after normalization
    meta.addTag("  ", to: "hf:org/repo")          // blank ignored
    meta.addTag("fast", to: "hf:org/repo")
    #expect(meta.tags(for: "hf:org/repo") == ["daily driver", "fast"])
    #expect(meta.allTags == ["daily driver", "fast"])

    meta.removeTag("fast", from: "hf:org/repo")
    #expect(meta.tags(for: "hf:org/repo") == ["daily driver"])

    // Persistence round-trip.
    let reloaded = UserMetadata.load(from: storeFile)
    #expect(reloaded.isFavorite("hf:org/repo"))
    #expect(reloaded.tags(for: "hf:org/repo") == ["daily driver"])

    // Pruning stale ids.
    var pruned = reloaded
    pruned.prune(validIDs: ["something-else"])
    #expect(pruned.favorites.isEmpty)
    #expect(pruned.tags(for: "hf:org/repo").isEmpty)
    #expect(UserMetadata.load(from: storeFile).favorites.isEmpty)
}
@Test func folderRegistryTrailingSlashTolerance() throws {
    let temp = try makeTempDir("fsslash")
    defer { try? FileManager.default.removeItem(at: temp) }
    let storeFile = temp.appendingPathComponent("folder-sources.json")

    let dir = try makeTempDir("fsslash-dir")
    defer { try? FileManager.default.removeItem(at: dir) }

    var registry = FolderSourceRegistry(storeURL: storeFile)
    registry.add(path: dir)
    // Removing with a trailing slash must still match the stored entry.
    registry.remove(path: URL(fileURLWithPath: dir.path + "/"))
    #expect(registry.entries.isEmpty)

    // Re-adding with either slash spelling is deduplicated.
    registry.add(path: dir)
    registry.add(path: URL(fileURLWithPath: dir.path + "/"))
    #expect(registry.entries.count == 1)
}

// MARK: - Strata & interrupted downloads

@Test func folderSourceFindsStrataFile() throws {
    let dir = try makeTempDir("fsstrata")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 2048).write(to: dir.appendingPathComponent("Qwen4-35B-A3B-Ultra.strata"))
    try Data("ok".utf8).write(to: dir.appendingPathComponent("Qwen4-35B-A3B-Ultra.strata.done"))

    let records = try FolderSource.scan(folder: dir)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("file:"))
    #expect(record.format == .unknown)
    #expect(record.displayName == "Qwen4-35B-A3B-Ultra")
    #expect(record.status.isComplete) // .done marker present
    #expect(record.totalBytes > 0)
}

@Test func folderSourceStrataWithoutDoneMarkerIsPartial() throws {
    let dir = try makeTempDir("fsstratapartial")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 2048).write(to: dir.appendingPathComponent("unfinished.strata"))

    let records = try FolderSource.scan(folder: dir)

    let record = try #require(records.first)
    if case .partial = record.status {} else {
        Issue.record("expected partial, got \(record.status)")
    }
}

@Test func folderSourceSkipsStalePartialWhenCompleteExists() throws {
    let dir = try makeTempDir("fsstalepart")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 2048).write(to: dir.appendingPathComponent("X.strata"))
    try Data("ok".utf8).write(to: dir.appendingPathComponent("X.strata.done"))
    try Data(count: 512).write(to: dir.appendingPathComponent("X.strata.part"))

    let records = try FolderSource.scan(folder: dir)

    #expect(records.count == 1) // only the complete record, no phantom partial
    #expect(records.first?.status.isComplete == true)
}

@Test func folderSourceFindsIncompleteDownload() throws {
    let dir = try makeTempDir("fsincomplete")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 4096).write(to: dir.appendingPathComponent("model-00001-of-00009.safetensors.incomplete"))

    let records = try FolderSource.scan(folder: dir)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("partial:"))
    #expect(record.format == .safetensors)
    #expect(record.displayName == "model-00001-of-00009")
    if case .partial(let missing) = record.status {
        #expect(missing == ["download incomplete"])
    } else {
        Issue.record("expected partial status")
    }
    #expect(record.totalBytes > 0)
}

@Test func folderSourceClaimsRootThatIsAModelDirectory() throws {
    // Registering the model folder itself (shards directly inside the root)
    // must yield one directory record — the Nanbeige case.
    let root = try makeTempDir("fsrootmodel")
    defer { try? FileManager.default.removeItem(at: root) }
    try minimalSafetensorsData().write(to: root.appendingPathComponent("model-00001-of-00002.safetensors"))
    try Data(count: 100).write(to: root.appendingPathComponent("model-00002-of-00002.safetensors"))

    let records = try FolderSource.scan(folder: root)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("dir:"))
    #expect(record.format == .safetensors)
    #expect(record.files.count == 2)
    #expect(record.status.isComplete)
}

@Test func folderSourceFindsCheckpointFiles() throws {
    // ComfyUI/SD ecosystem: classic single-file weights, opaque records.
    let dir = try makeTempDir("fsckpt")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 2048).write(to: dir.appendingPathComponent("sd15.ckpt"))
    try Data(count: 1024).write(to: dir.appendingPathComponent("detector.onnx"))
    try Data(count: 512).write(to: dir.appendingPathComponent("eva02.pt"))

    let records = try FolderSource.scan(folder: dir)

    #expect(records.count == 3)
    #expect(records.allSatisfy { $0.format == .unknown })
    #expect(records.allSatisfy { $0.status.isComplete })
    #expect(records.allSatisfy { $0.id.hasPrefix("file:") })
    #expect(Set(records.map(\.displayName)) == ["sd15", "detector", "eva02"])
}

@Test func folderSourceCountsCheckpointsInsideClaimedDirectory() throws {
    let root = try makeTempDir("fsckptdir")
    defer { try? FileManager.default.removeItem(at: root) }
    let modelDir = root.appendingPathComponent("clip-model", isDirectory: true)
    try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
    try minimalSafetensorsData().write(to: modelDir.appendingPathComponent("model.safetensors"))
    try Data(count: 300).write(to: modelDir.appendingPathComponent("extra_weights.pth"))
    try Data("""
    {"model_type": "testarch"}
    """.utf8).write(to: modelDir.appendingPathComponent("config.json"))

    let records = try FolderSource.scan(folder: root)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("dir:"))
    #expect(record.files.count == 2) // safetensors shard + .pth sibling
}

@Test func folderSourceFindsIncompleteCheckpoint() throws {
    let dir = try makeTempDir("fsckptpart")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 4096).write(to: dir.appendingPathComponent("download.ckpt.incomplete"))

    let records = try FolderSource.scan(folder: dir)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.id.hasPrefix("partial:"))
    #expect(record.format == .unknown)
    if case .partial = record.status {} else { Issue.record("expected partial status") }
}

@Test func partialBaseURLExtensionDetection() throws {
    let dir = URL(fileURLWithPath: "/tmp/store")
    #expect(FolderSource.partialBaseURL(for: dir.appendingPathComponent("model.gguf.part"))?.pathExtension == "gguf")
    #expect(FolderSource.partialBaseURL(for: dir.appendingPathComponent("model.safetensors.incomplete"))?.pathExtension == "safetensors")
    #expect(FolderSource.partialBaseURL(for: dir.appendingPathComponent("X.strata.part"))?.pathExtension == "strata")
    #expect(FolderSource.partialBaseURL(for: dir.appendingPathComponent("video.mp4.part")) == nil)   // not a weight
    #expect(FolderSource.partialBaseURL(for: dir.appendingPathComponent("profile.bin")) == nil)      // no partial suffix
    #expect(FolderSource.partialBaseURL(for: dir.appendingPathComponent("model.gguf")) == nil)       // complete file
}

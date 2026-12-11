import Testing
import Foundation
@testable import WeightroomCore

// MARK: - GGUF fixture builder (scalars only, no tensors)

func ggufKVStr(_ key: String, _ value: String) -> (key: String, type: UInt32, value: Data) {
    (key, 8, ggufString(value))
}

func ggufKVUint(_ key: String, _ value: UInt32) -> (key: String, type: UInt32, value: Data) {
    (key, 4, littleEndianData(value))
}

/// Minimal GGUF v3 with arbitrary scalar/string KVs and no tensors.
func ggufFixture(kvs: [(key: String, type: UInt32, value: Data)]) -> Data {
    var g = Data()
    g.append(Data("GGUF".utf8))
    g.append(littleEndianData(UInt32(3)))
    g.append(littleEndianData(UInt64(0)))           // tensor count
    g.append(littleEndianData(UInt64(kvs.count)))   // kv count
    for kv in kvs {
        g.append(ggufString(kv.key))
        g.append(littleEndianData(kv.type))
        g.append(kv.value)
    }
    return g
}

/// Standard llama.cpp-style dimension KVs.
func llamaDimsKVs(layers: UInt32 = 32, heads: UInt32 = 32, kvHeads: UInt32 = 8, dim: UInt32 = 128) -> [(key: String, type: UInt32, value: Data)] {
    [
        ggufKVStr("general.architecture", "llama"),
        ggufKVUint("llama.block_count", layers),
        ggufKVUint("llama.attention.head_count", heads),
        ggufKVUint("llama.attention.head_count_kv", kvHeads),
        ggufKVUint("llama.attention.key_length", dim),
    ]
}

// MARK: - Record fixture for advice/check tests

func adviceRecord(
    id: String,
    displayName: String,
    source: SourceKind = .hfCache,
    format: ModelFormat = .gguf,
    totalBytes: Int64 = 1_000_000,
    status: ModelStatus = .complete,
    contextLength: Int? = nil,
    raw: [String: String] = [:]
) -> ModelRecord {
    ModelRecord(
        id: id,
        source: source,
        displayName: displayName,
        format: format,
        contextLength: contextLength,
        familyKey: id,
        status: status,
        files: [],
        exclusiveBytes: totalBytes,
        totalBytes: totalBytes,
        rootPath: URL(fileURLWithPath: "/tmp/\(id)"),
        rawMetadata: raw
    )
}

// MARK: - KV dimension extraction

@Test func kvExtractStandardGQA() throws {
    let dims = try #require(KVDimensions.extract(from: [
        "general.architecture": "llama",
        "llama.block_count": "32",
        "llama.attention.head_count": "32",
        "llama.attention.head_count_kv": "8",
        "llama.attention.key_length": "128",
    ]))
    #expect(dims.layerCount == 32)
    #expect(dims.attentionLayers == 32) // standard attention: every block
    #expect(dims.headCountKV == 8)
    #expect(dims.headDim == 128)
    #expect(!dims.isUpperBound)
    #expect(dims.bytesPerToken == 2 * 32 * 8 * 128 * 2) // 131,072
}

@Test func kvExtractHybridFlashNextWithIndexerDecoys() throws {
    // Real qwen4exp shape: 48 blocks, full attention every 4th block, and
    // sparse-attention indexer counters that must NOT be mistaken for the
    // main attention's dims (they'd sort first alphabetically).
    let dims = try #require(KVDimensions.extract(from: [
        "general.architecture": "qwen4exp",
        "qwen4exp.block_count": "48",
        "qwen4exp.full_attention_interval": "4",
        "qwen4exp.attention.head_count": "8",
        "qwen4exp.attention.head_count_kv": "2",
        "qwen4exp.attention.key_length": "256",
        "qwen4exp.attention.indexer.head_count": "64",
        "qwen4exp.attention.indexer.key_length": "128",
        "qwen4exp.embedding_length": "4096",
        "qwen4exp.embedding_length_per_layer_input": "1024",
    ]))
    #expect(dims.layerCount == 48)
    #expect(dims.attentionLayers == 12)  // ceil(48/4)
    #expect(dims.headDim == 256)         // not the indexer's 128
    #expect(dims.headCountKV == 2)
    #expect(dims.isUpperBound)           // hybrid caches less than shown
    #expect(dims.bytesPerToken == 2 * 12 * 2 * 256 * 2) // 24,576
}

@Test func kvExtract35BRecurrentBlockCount() throws {
    // 35B GGUF: 41 blocks, every 4th keeps attention (the extra is the
    // nextn/MTP layer) → ceil(41/4) = 11.
    let dims = try #require(KVDimensions.extract(from: [
        "general.architecture": "qwen4exp",
        "qwen4exp.block_count": "41",
        "qwen4exp.full_attention_interval": "4",
        "qwen4exp.attention.head_count_kv": "4",
        "qwen4exp.attention.key_length": "128",
    ]))
    #expect(dims.attentionLayers == 11)
    #expect(dims.isUpperBound)
}

@Test func kvExtractMirrorsHeadCountWhenKVHeadsMissing() throws {
    // llama.cpp default: no head_count_kv means full attention.
    let dims = try #require(KVDimensions.extract(from: [
        "general.architecture": "llama",
        "llama.block_count": "8",
        "llama.attention.head_count": "16",
        "llama.attention.key_length": "64",
    ]))
    #expect(dims.headCountKV == 16)
}

@Test func kvExtractMLXTextConfigKeys() throws {
    let direct = try #require(KVDimensions.extract(from: [
        "text_config.num_hidden_layers": "62",
        "text_config.num_key_value_heads": "8",
        "text_config.head_dim": "128",
    ]))
    #expect(direct.layerCount == 62)
    #expect(direct.headCountKV == 8)
    #expect(direct.headDim == 128)

    // No head_dim: derive hidden_size ÷ num_attention_heads (must divide evenly).
    let derived = try #require(KVDimensions.extract(from: [
        "text_config.num_hidden_layers": "40",
        "text_config.num_key_value_heads": "4",
        "text_config.hidden_size": "5120",
        "text_config.num_attention_heads": "40",
    ]))
    #expect(derived.headDim == 128)
}

@Test func kvExtractUpperBoundMarkers() throws {
    let sliding = try #require(KVDimensions.extract(from:
        ["llama.attention.sliding_window": "4096"]
        .merging([
            "general.architecture": "llama",
            "llama.block_count": "32",
            "llama.attention.head_count_kv": "8",
            "llama.attention.key_length": "128",
        ]) { $1 }))
    #expect(sliding.isUpperBound)
}

@Test func kvExtractNilWhenDimsMissingOrGarbage() throws {
    // Strata-style custom file: unrelated KVs only.
    #expect(KVDimensions.extract(from: [
        "general.architecture": "strata-ple",
        "strata-ple.hidden_scale": "2",
    ]) == nil)
    #expect(KVDimensions.extract(from: [:]) == nil)
    // Bounds: garbage from a corrupt/hostile file must not overflow arithmetic.
    #expect(KVDimensions.extract(from: [
        "general.architecture": "llama",
        "llama.block_count": "99999999",
        "llama.attention.head_count_kv": "8",
        "llama.attention.key_length": "128",
    ]) == nil)
    #expect(KVDimensions.extract(from: [
        "general.architecture": "llama",
        "llama.block_count": "32",
        "llama.attention.head_count_kv": "99999",
        "llama.attention.key_length": "128",
    ]) == nil)
}

// MARK: - Context rounding

@Test func roundedContextFloorsAndEnforcesMinimum() throws {
    #expect(ModelParameters.roundedContext(1024) == nil)
    #expect(ModelParameters.roundedContext(2047) == nil)
    #expect(ModelParameters.roundedContext(-5) == nil)
    #expect(ModelParameters.roundedContext(2048) == 2048)
    #expect(ModelParameters.roundedContext(3000) == 2048)
    #expect(ModelParameters.roundedContext(131071) == 130048)
}

// MARK: - Exclusions

@Test func auxiliaryModelsGetVerdictOnly() throws {
    let mmproj = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "a", displayName: "mmproj-Qwen4.gguf"),
    ], profile: HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)).first)
    #expect(mmproj.exclusion != nil)
    #expect(mmproj.maxSafeContext == nil)

    let byType = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "b", displayName: "vision", raw: ["general.type": "mmproj"]),
    ], profile: HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)).first)
    #expect(byType.exclusion?.contains("not a chat model") == true)

    let embedding = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "c", displayName: "nomic-embed-text:latest", source: .ollama,
                     raw: ["capabilities": "embedding"]),
    ], profile: HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)).first)
    #expect(embedding.exclusion?.contains("embedding") == true)

    let normal = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "d", displayName: "Qwen4-35B-A3B", raw: [
            "general.architecture": "llama",
            "llama.block_count": "32",
            "llama.attention.head_count_kv": "8",
            "llama.attention.key_length": "128",
        ]),
    ], profile: HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)).first)
    #expect(normal.exclusion == nil)
}

// MARK: - Advice math

@Test func adviceWillSwapNeverShowsContext() throws {
    // 60 GB on a 64 GB machine: weights alone exceed the budget. A positive
    // "safe context" next to "Will swap" would contradict the verdict.
    let profile = HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)
    let advice = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "big", displayName: "Huge", totalBytes: 60_000_000_000,
                     raw: ["general.architecture": "llama",
                           "llama.block_count": "32",
                           "llama.attention.head_count_kv": "8",
                           "llama.attention.key_length": "128"]),
    ], profile: profile).first)
    #expect(advice.verdict == .willSwap)
    #expect(advice.maxSafeContext == nil)
    #expect(advice.recommendedContext == nil)
    #expect(advice.contextUnavailableReason?.contains("no headroom") == true)
    #expect(advice.configSnippet == nil)
}

@Test func adviceUnknownDimsYieldsNilContextNotZero() throws {
    let advice = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "mystery", displayName: "Mystery", totalBytes: 10_000_000_000),
    ], profile: HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)).first)
    #expect(advice.kv == nil)
    #expect(advice.maxSafeContext == nil)
    #expect(advice.contextUnavailableReason == "architecture dimensions not published")
}

@Test func adviceTightModelShowsRoundedContextCappedByNative() throws {
    let profile = HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)
    let bytes: Int64 = 30_000_000_000
    let advice = try #require(ModelParameters.advise(records: [
        adviceRecord(id: "mid", displayName: "Mid", totalBytes: bytes, contextLength: 8192,
                     raw: ["general.architecture": "llama",
                           "llama.block_count": "32",
                           "llama.attention.head_count_kv": "8",
                           "llama.attention.key_length": "128"]),
    ], profile: profile).first)
    #expect(advice.verdict == .tight) // 34.5 GB estimated vs 48.1 GB usable

    // Memory-limited context (recomputed with the same inputs), then capped
    // by the model's native 8192.
    let budget = profile.usableMemory - HardwareAdvisor.estimateMemory(totalBytes: bytes)
    let memoryLimited = Int(budget / 131_072) / 1024 * 1024
    #expect(advice.maxSafeContext == memoryLimited)
    #expect(advice.recommendedContext == 8192)
}

@Test func adviceSnippetsAreSourceSpecific() throws {
    let profile = HardwareProfile(physicalMemory: 64 * 1024 * 1024 * 1024)
    let dims: [String: String] = [
        "general.architecture": "llama",
        "llama.block_count": "32",
        "llama.attention.head_count_kv": "8",
        "llama.attention.key_length": "128",
    ]
    func adviceFor(source: SourceKind, format: ModelFormat) -> ModelParameters.Advice {
        ModelParameters.advise(records: [
            adviceRecord(id: "s", displayName: "S", source: source, format: format,
                         totalBytes: 1_000_000, contextLength: 8192, raw: dims),
        ], profile: profile)[0]
    }
    #expect(adviceFor(source: .ollama, format: .ollamaGGUF).configSnippet?.command == "PARAMETER num_ctx 8192")
    #expect(adviceFor(source: .hfCache, format: .gguf).configSnippet?.command == "-c 8192")
    #expect(adviceFor(source: .hfCache, format: .mlx).configSnippet?.command == "mlx_lm.server --max-kv-size 8192")
    // Transformers/safetensors repos have no single canonical runner flag.
    #expect(adviceFor(source: .hfCache, format: .safetensors).configSnippet == nil)
}

// MARK: - Doctor checks

@Test func doctorAllClearWhenEverythingHealthy() throws {
    let findings = Doctor.runChecks(
        ollamaDaemonUp: true, hfCLIPath: "/opt/homebrew/bin/hf",
        volumeFreeBytes: 500 * 1024 * 1024 * 1024,
        quotaMinFreeBytes: nil, quotaMaxModelsBytes: nil,
        attributedLibraryBytes: 100 * 1024 * 1024 * 1024,
        records: [], xetOrphanFiles: 0, xetOrphanBytes: 0
    )
    #expect(findings.count == 1)
    #expect(findings.first?.id == "all-clear")
}

@Test func doctorFlagsEachProblemIndependently() throws {
    func check(
        daemon: Bool = true, cli: String? = "/bin/hf", free: Int64? = 500 * 1024 * 1024 * 1024,
        floor: Int64? = nil, maxModels: Int64? = nil, libBytes: Int64 = 0,
        records: [ModelRecord] = [], orphans: Int = 0
    ) -> Set<String> {
        Set(Doctor.runChecks(
            ollamaDaemonUp: daemon, hfCLIPath: cli, volumeFreeBytes: free,
            quotaMinFreeBytes: floor, quotaMaxModelsBytes: maxModels,
            attributedLibraryBytes: libBytes, records: records,
            xetOrphanFiles: orphans, xetOrphanBytes: 0
        ).map(\.id))
    }

    #expect(check(daemon: false).contains("ollama-daemon"))
    #expect(check(cli: nil).contains("hf-cli"))
    #expect(check(free: 1 * 1024 * 1024 * 1024).contains("disk-critical"))
    #expect(check(free: 50 * 1024 * 1024 * 1024, floor: 100 * 1024 * 1024 * 1024).contains("disk-quota"))
    #expect(check(maxModels: 10, libBytes: 100).contains("library-quota"))
    #expect(check(records: [
        adviceRecord(id: "p", displayName: "Partial", status: .partial(missing: ["x"])),
    ]).contains("incomplete-models"))
    #expect(check(orphans: 3).contains("xet-orphans"))

    // Healthy inputs produce no problem findings.
    let ids = check()
    #expect(ids == ["all-clear"])
}

// MARK: - HFConfigParser nested text_config

@Test func hfConfigFlattensTextConfigAndFallsBackForTypedFields() throws {
    let dir = try makeTempDir("hfcfg-nested")
    defer { try? FileManager.default.removeItem(at: dir) }
    let configURL = dir.appendingPathComponent("config.json")
    try """
    {
      "architectures": ["Qwen4MoeForConditionalGeneration"],
      "model_type": "qwen4_moe",
      "text_config": {
        "num_hidden_layers": 62,
        "hidden_size": 4096,
        "max_position_embeddings": 262144,
        "num_key_value_heads": 4,
        "num_attention_heads": 32,
        "head_dim": 128
      }
    }
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let config = try #require(HFConfigParser.parse(configURL: configURL))
    // Typed fields fall back into text_config.
    #expect(config.numLayers == 62)
    #expect(config.hiddenSize == 4096)
    #expect(config.maxPositionEmbeddings == 262144)
    // Raw view carries prefixed scalars; arrays/unknown dicts stay skipped.
    #expect(config.raw["text_config.num_key_value_heads"] == "4")
    #expect(config.raw["text_config.head_dim"] == "128")
    #expect(config.raw["model_type"] == "qwen4_moe")

    // End-to-end: the parser output feeds dimension extraction.
    let dims = try #require(KVDimensions.extract(from: config.raw))
    #expect(dims.layerCount == 62)
    #expect(dims.headCountKV == 4)
    #expect(dims.headDim == 128)
}

// MARK: - Source plumbing: GGUF dims reach rawMetadata

@Test func hfCacheRecordCarriesGGUFDimensions() async throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-hfdims-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: hub.appendingPathComponent("snapshots"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hub) }

    let repo = hub.appendingPathComponent("models--org--dimtest", isDirectory: true)
    try! FileManager.default.createDirectory(at: repo.appendingPathComponent("refs"), withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: repo.appendingPathComponent("blobs"), withIntermediateDirectories: true)
    try! "commitsha123".write(to: repo.appendingPathComponent("refs/main"), atomically: true, encoding: .utf8)

    let gguf = ggufFixture(kvs: llamaDimsKVs())
    let blob = repo.appendingPathComponent("blobs/dimblob")
    try! gguf.write(to: blob)
    let snapDir = repo.appendingPathComponent("snapshots/commitsha123", isDirectory: true)
    try! FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    try! FileManager.default.createSymbolicLink(
        at: snapDir.appendingPathComponent("model.gguf"),
        withDestinationURL: URL(fileURLWithPath: "../../blobs/dimblob", relativeTo: snapDir)
    )

    let records = try await HFCacheSource(hubRoot: hub).scan()
    let rec = try #require(records.first)
    #expect(rec.rawMetadata["general.architecture"] == "llama")
    #expect(rec.rawMetadata["llama.block_count"] == "32")
    // And the whole point: dims extract from what the scanner stored.
    let dims = try #require(KVDimensions.extract(from: rec.rawMetadata))
    #expect(dims.layerCount == 32)
    #expect(dims.bytesPerToken == 131_072)
}

@Test func ollamaRecordCarriesGGUFDimensions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wr-ollamadims-\(UUID().uuidString)")
    let manifests = root.appendingPathComponent("manifests/registry.ollama.ai/library/dim", isDirectory: true)
    let blobs = root.appendingPathComponent("blobs", isDirectory: true)
    try! FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let configBlob = blobs.appendingPathComponent("sha256-cfg")
    try! Data("""
    {"model_format": "gguf"}
    """.utf8).write(to: configBlob)
    let gguf = ggufFixture(kvs: llamaDimsKVs())
    let modelBlob = blobs.appendingPathComponent("sha256-model")
    try! gguf.write(to: modelBlob)
    try! """
    {"schemaVersion": 2,
     "config": {"mediaType": "application/vnd.ollama.image.config", "digest": "sha256:cfg", "size": 20},
     "layers": [
       {"mediaType": "application/vnd.ollama.image.model", "digest": "sha256-model", "size": \(gguf.count)}
     ]}
    """.write(to: manifests.appendingPathComponent("latest"), atomically: true, encoding: .utf8)

    let records = try await OllamaSource(modelsRoot: root).scan()
    let rec = try #require(records.first)
    #expect(rec.rawMetadata["general.architecture"] == "llama")
    #expect(rec.rawMetadata["llama.attention.head_count_kv"] == "8")
    let dims = try #require(KVDimensions.extract(from: rec.rawMetadata))
    #expect(dims.layerCount == 32)
}

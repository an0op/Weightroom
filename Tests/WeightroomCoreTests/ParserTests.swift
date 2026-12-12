import Testing
import Foundation
@testable import WeightroomCore

// MARK: - Binary fixtures helpers

func littleEndianData<T: FixedWidthInteger>(_ value: T) -> Data {
    var data = Data(count: MemoryLayout<T>.size)
    for i in 0 ..< MemoryLayout<T>.size {
        data[i] = UInt8(truncatingIfNeeded: value >> (8 * i))
    }
    return data
}

func ggufString(_ s: String) -> Data {
    var data = littleEndianData(UInt64(s.utf8.count))
    data.append(Data(s.utf8))
    return data
}

// MARK: - GGUF reader

@Test func ggufHeaderParsing() throws {
    var g = Data()
    g.append(Data("GGUF".utf8))
    g.append(littleEndianData(UInt32(3)))     // version
    g.append(littleEndianData(UInt64(2)))     // tensor count
    g.append(littleEndianData(UInt64(8)))     // kv count

    // KV pairs
    g.append(ggufString("general.name")); g.append(littleEndianData(UInt32(8))); g.append(ggufString("Test Model"))
    g.append(ggufString("general.architecture")); g.append(littleEndianData(UInt32(8))); g.append(ggufString("testarch"))
    g.append(ggufString("general.file_type")); g.append(littleEndianData(UInt32(4))); g.append(littleEndianData(UInt32(22)))
    g.append(ggufString("testarch.context_length")); g.append(littleEndianData(UInt32(4))); g.append(littleEndianData(UInt32(4096)))
    g.append(ggufString("general.size_label")); g.append(littleEndianData(UInt32(8))); g.append(ggufString("7B"))
    g.append(ggufString("add_bos_token")); g.append(littleEndianData(UInt32(7))); g.append(littleEndianData(UInt8(1)))
    // String array — must be skipped without storing (tokenizer.ggml.tokens style)
    g.append(ggufString("tokenizer.ggml.tokens")); g.append(littleEndianData(UInt32(9)))
    g.append(littleEndianData(UInt32(8)))     // element type: string
    g.append(littleEndianData(UInt64(2)))     // count
    g.append(ggufString("aaa")); g.append(ggufString("bbbb"))
    // Float array — skipped (tokenizer.ggml.scores style)
    g.append(ggufString("tokenizer.ggml.scores")); g.append(littleEndianData(UInt32(9)))
    g.append(littleEndianData(UInt32(6)))     // element type: float32
    g.append(littleEndianData(UInt64(3)))     // count
    g.append(Data(count: 12))                 // 3 floats of payload

    // Tensor descriptors: 100x200 + 50 = 20050 params
    g.append(ggufString("blk.0.weight")); g.append(littleEndianData(UInt32(2)))
    g.append(littleEndianData(UInt64(100))); g.append(littleEndianData(UInt64(200)))
    g.append(littleEndianData(UInt32(0))); g.append(littleEndianData(UInt64(0)))
    g.append(ggufString("output.weight")); g.append(littleEndianData(UInt32(1)))
    g.append(littleEndianData(UInt64(50)))
    g.append(littleEndianData(UInt32(0))); g.append(littleEndianData(UInt64(80_000)))

    // Trailing "tensor data" that must never be read
    g.append(Data(count: 1024))

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-gguf-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("test.gguf")
    try g.write(to: file)

    #expect(GGUFReader.looksLikeGGUF(at: file))
    let header = try GGUFReader.readHeader(at: file)
    #expect(header.version == 3)
    #expect(header.name == "Test Model")
    #expect(header.architecture == "testarch")
    #expect(header.sizeLabel == "7B")
    #expect(header.fileType == 22)
    // Canonical LlamaFileType anchors — including the two values verified
    // against real files on disk (Q5_K_M repo, IQ2_XS repo).
    #expect(GGUFFileType.quantLabel(for: 22) == "IQ3_XS")
    #expect(GGUFFileType.quantLabel(for: 17) == "Q5_K_M")
    #expect(GGUFFileType.quantLabel(for: 20) == "IQ2_XS")
    #expect(GGUFFileType.quantLabel(for: 1024) == nil) // GUESSED → filename fallback
    #expect(header.contextLength == 4096)
    #expect(header.tensorParamCount == 20_050)
    #expect(header.allKVs["add_bos_token"] == "true")
    #expect(header.allKVs["tokenizer.ggml.tokens"] == nil) // arrays not stored
}

@Test func ggufRejectsNonGGUF() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-gguf-bad-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("not.gguf")
    try Data("hello world, definitely not a model".utf8).write(to: file)

    #expect(!GGUFReader.looksLikeGGUF(at: file))
    #expect(throws: GGUFError.self) {
        _ = try GGUFReader.readHeader(at: file)
    }
}

// MARK: - Safetensors

@Test func safetensorsHeaderParsing() throws {
    let headerJSON: [String: Any] = [
        "weight": ["dtype": "BF16", "shape": [10, 20], "data_offsets": [0, 400]],
        "bias": ["dtype": "BF16", "shape": [10], "data_offsets": [400, 420]],
        "__metadata__": ["format": "pt"],
    ]
    let json = try JSONSerialization.data(withJSONObject: headerJSON)
    var data = littleEndianData(UInt64(json.count))
    data.append(json)
    data.append(Data(count: 420)) // fake tensor data

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-st-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("model.safetensors")
    try data.write(to: file)

    let info = try SafetensorsHeader.read(at: file)
    #expect(info.paramCount == 210)
    #expect(info.dtypes["BF16"] == 2)
    #expect(info.metadata["format"] == "pt")
}

// MARK: - HF config + frontmatter

@Test func hfConfigParsing() throws {
    let json = """
    {"model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"], "torch_dtype": "bfloat16",
     "max_position_embeddings": 32768, "hidden_size": 4096,
     "quantization": {"bits": 4, "group_size": 64, "mode": "nvfp4"}}
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-cfg-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("config.json")
    try Data(json.utf8).write(to: file)

    let config = HFConfigParser.parse(configURL: file)
    #expect(config?.modelType == "qwen3")
    #expect(config?.architectures == ["Qwen3ForCausalLM"])
    #expect(config?.torchDtype == "bfloat16")
    #expect(config?.maxPositionEmbeddings == 32768)
    #expect(config?.quantBits == 4)
    #expect(config?.quantGroupSize == 64)
    #expect(config?.quantMode == "nvfp4")
    #expect(config?.looksLikeMLX == true)
}

@Test func frontmatterParsing() throws {
    let readme = """
    ---
    license: mit
    base_model: Qwen/TestModel
    library_name: mlx
    tags:
      - mlx
    ---
    # Model card body
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-fm-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("README.md")
    try Data(readme.utf8).write(to: file)

    let fm = HFConfigParser.parseFrontmatter(readmeURL: file)
    #expect(fm["license"] == "mit")
    #expect(fm["base_model"] == "Qwen/TestModel")
    #expect(fm["library_name"] == "mlx")
}

// MARK: - Ollama manifest

@Test func ollamaManifestParsing() throws {
    let json = """
    {"schemaVersion": 2,
     "config": {"mediaType": "application/vnd.ollama.image.config", "digest": "sha256:cfg", "size": 10},
     "layers": [
       {"mediaType": "application/vnd.ollama.image.model", "digest": "sha256:model", "size": 1000},
       {"mediaType": "application/vnd.ollama.image.template", "digest": "sha256:tmpl", "size": 50}
     ]}
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-oll-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("latest")
    try Data(json.utf8).write(to: file)

    let manifest = OllamaManifestParser.parseManifest(at: file)
    #expect(manifest?.config.digest == "sha256:cfg")
    #expect(manifest?.layers.count == 2)
    #expect(OllamaManifestParser.blobFileName(forDigest: "sha256:abc") == "sha256-abc")
    #expect(OllamaManifestParser.detectFormat(layers: manifest!.layers, configFormat: nil) == .ollamaGGUF)

    let tensorLayers = [OllamaLayer(mediaType: OllamaManifestParser.tensorLayerType, digest: "sha256:t", size: 1, name: "w")]
    #expect(OllamaManifestParser.detectFormat(layers: tensorLayers, configFormat: "safetensors") == .ollamaSafetensors)

    let config = OllamaManifestParser.parseConfig(data: Data("""
    {"model_format": "gguf", "file_type": "Q4_K_M", "capabilities": ["completion", "vision"]}
    """.utf8))
    #expect(config.modelFormat == "gguf")
    #expect(config.fileType == "Q4_K_M")
    #expect(config.capabilities == ["completion", "vision"])
}

// MARK: - Name normalizer

@Test func familyKeyNormalization() {
    #expect(NameNormalizer.familyKey(fromName: "Qwen4-35B-A3B-MLX-4bit") == "qwen4-35b-a3b")
    #expect(NameNormalizer.familyKey(fromName: "qwen3.8-27b-mlx") == "qwen3.8-27b")
    #expect(NameNormalizer.familyKey(fromName: "Inkling-2-Mini-MLX-8bit") == "inkling-2-mini")
    #expect(NameNormalizer.familyKey(fromName: "Nanbeige4.3-33B-MLX-4bit") == "nanbeige4.3-33b")
    #expect(NameNormalizer.familyKey(fromName: "LFM3-Omni-2B-GGUF") == "lfm3-omni-2b")
}

@Test func paramLabelParsing() {
    #expect(NameNormalizer.paramLabel(fromName: "Qwen4-35B-A3B") == "35B-A3B")
    #expect(NameNormalizer.paramLabel(fromName: "Nanbeige4.3-33B") == "33B")
    #expect(NameNormalizer.paramLabel(fromName: "qwen3.8:27b-mlx") == "27B")
    #expect(NameNormalizer.paramLabel(fromName: "LFM3-Omni-2B") == "2B")
}

// MARK: - Repo id parsing

@Test func repoIDFromFolderName() {
    let source = HFCacheSource(hubRoot: URL(fileURLWithPath: "/nonexistent"))
    #expect(source.repoID(fromFolderName: "models--unsloth--Qwen4-35B-A3B-MLX-4bit") == "unsloth/Qwen4-35B-A3B-MLX-4bit")
    #expect(source.repoID(fromFolderName: "models--Qwen--Qwen3.8-27B") == "Qwen/Qwen3.8-27B")
    #expect(source.repoID(fromFolderName: "datasets--foo--bar") == nil)
    #expect(source.repoID(fromFolderName: "models--badformat") == nil)
}
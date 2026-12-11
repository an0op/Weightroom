import Testing
import Foundation
@testable import WeightroomCore

/// Builds a fake Ollama models root and checks scanning + reference counting.
@Test func ollamaSourceScansWithSharedBlobs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wr-ollama-\(UUID().uuidString)")
    let manifests = root.appendingPathComponent("manifests/registry.ollama.ai/library")
    let blobs = root.appendingPathComponent("blobs")
    try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func writeBlob(_ name: String, _ content: Data) {
        try! content.write(to: blobs.appendingPathComponent(name))
    }
    func writeManifest(_ tag: String, _ json: String) {
        let dir = manifests.appendingPathComponent("alpha", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try! json.write(to: dir.appendingPathComponent(tag), atomically: true, encoding: .utf8)
    }

    // config blob (JSON)
    writeBlob("sha256-cfg", Data("""
    {"model_format": "gguf", "file_type": "Q4_K_M", "capabilities": ["completion"]}
    """.utf8))
    writeBlob("sha256-cfg2", Data("""
    {"model_format": "gguf", "file_type": "Q8_0"}
    """.utf8))
    // shared layer between the two tags (1000 bytes), plus tag-unique layers
    writeBlob("sha256-shared", Data(count: 1000))
    writeBlob("sha256-tmpl", Data(count: 50))
    writeBlob("sha256-own", Data(count: 700))

    writeManifest("latest", """
    {"schemaVersion": 2,
     "config": {"mediaType": "application/vnd.ollama.image.config", "digest": "sha256:cfg", "size": 10},
     "layers": [
       {"mediaType": "application/vnd.ollama.image.model", "digest": "sha256-shared", "size": 1000},
       {"mediaType": "application/vnd.ollama.image.template", "digest": "sha256-tmpl", "size": 50}
     ]}
    """)
    writeManifest("v2", """
    {"schemaVersion": 2,
     "config": {"mediaType": "application/vnd.ollama.image.config", "digest": "sha256-cfg2", "size": 10},
     "layers": [
       {"mediaType": "application/vnd.ollama.image.model", "digest": "sha256-shared", "size": 1000},
       {"mediaType": "application/vnd.ollama.image.model", "digest": "sha256-own", "size": 700}
     ]}
    """)

    let source = OllamaSource(modelsRoot: root)
    let records = try await source.scan()

    #expect(records.count == 2)
    let latest = records.first { $0.id == "ollama:alpha:latest" }
    let v2 = records.first { $0.id == "ollama:alpha:v2" }
    #expect(latest != nil)
    #expect(v2 != nil)

    // Format from layer media types
    #expect(latest?.format == .ollamaGGUF)
    // Quant from config file_type
    #expect(latest?.quant?.label == "Q4_K_M")
    #expect(v2?.quant?.label == "Q8_0")
    // Status
    #expect(latest?.status.isComplete == true)

    // totalBytes includes the shared blob; exclusiveBytes excludes it.
    // Expectations read allocated sizes from the same source the scanner uses.
    func alloc(_ name: String) -> Int64 {
        DiskUsage.stats(for: blobs.appendingPathComponent(name))?.allocatedSize ?? 0
    }
    #expect(latest?.totalBytes == alloc("sha256-cfg") + alloc("sha256-shared") + alloc("sha256-tmpl"))
    #expect(latest?.exclusiveBytes == alloc("sha256-cfg") + alloc("sha256-tmpl"))  // shared belongs to neither tag
    #expect(v2?.totalBytes == alloc("sha256-cfg2") + alloc("sha256-shared") + alloc("sha256-own"))
    #expect(v2?.exclusiveBytes == alloc("sha256-cfg2") + alloc("sha256-own"))

    // sharedWith annotations
    let latestShared = latest?.files.first { $0.path.lastPathComponent == "sha256-shared" }
    #expect(latestShared?.sharedWith == ["ollama:alpha:v2"])
}

@Test func ollamaSourceDetectsMissingBlobs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wr-ollama-broken-\(UUID().uuidString)")
    let manifests = root.appendingPathComponent("manifests/registry.ollama.ai/library")
    try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dir = manifests.appendingPathComponent("ghost", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try """
    {"schemaVersion": 2,
     "config": {"mediaType": "application/vnd.ollama.image.config", "digest": "sha256:nope", "size": 10},
     "layers": []}
    """.write(to: dir.appendingPathComponent("latest"), atomically: true, encoding: .utf8)

    let records = try await OllamaSource(modelsRoot: root).scan()
    #expect(records.count == 1)
    if case .broken = records[0].status {
        // expected
    } else {
        Issue.record("expected .broken status, got \(records[0].status)")
    }
}
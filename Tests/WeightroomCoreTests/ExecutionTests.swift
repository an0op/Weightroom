import Testing
import Foundation
@testable import WeightroomCore

func makeRecord(
    source: SourceKind = .folder,
    format: ModelFormat = .gguf,
    assetKind: AssetKind = .llm,
    files: [FileRef] = [],
    displayName: String = "test-model"
) -> ModelRecord {
    ModelRecord(
        id: "test:\(displayName)",
        source: source,
        displayName: displayName,
        format: format,
        assetKind: assetKind,
        familyKey: "test-family",
        status: .complete,
        files: files,
        rootPath: URL(fileURLWithPath: "/tmp/\(displayName)")
    )
}

func fileRef(path: String, allocated: Int64 = 100) -> FileRef {
    FileRef(path: URL(fileURLWithPath: path), logicalSize: allocated, allocatedSize: allocated, inodeKey: nil)
}

@Test func runPlannerOllamaLLMAndEmbedding() {
    let llm = makeRecord(source: .ollama, format: .ollamaGGUF, assetKind: .llm, displayName: "qwen3:8b")
    let options = RunPlanner.options(for: llm)
    #expect(options == [RunOption(engine: .ollama, mode: .chat, ollamaModel: "qwen3:8b")])

    let embedding = makeRecord(source: .ollama, format: .ollamaGGUF, assetKind: .embedding, displayName: "nomic-embed-text:latest")
    let embOptions = RunPlanner.options(for: embedding)
    #expect(embOptions == [RunOption(engine: .ollama, mode: .embeddings, ollamaModel: "nomic-embed-text:latest")])
}

@Test func runPlannerGGUFUsesFirstNonProjectorFile() {
    let record = makeRecord(files: [
        fileRef(path: "/tmp/mmproj-model-BF16.gguf"),
        fileRef(path: "/tmp/model-Q4_K_M.gguf"),
        fileRef(path: "/tmp/model-Q8_0.gguf"),
    ])
    let options = RunPlanner.options(for: record)
    #expect(options.count == 1)
    #expect(options.first?.engine == .llamaCpp)
    #expect(options.first?.ggufFile == URL(fileURLWithPath: "/tmp/model-Q4_K_M.gguf"))
}

@Test func runPlannerNonRunnableKinds() {
    for kind: AssetKind in [.lora, .vae, .textEncoder, .controlNet, .upscaler, .imageGeneration] {
        let record = makeRecord(assetKind: kind, files: [fileRef(path: "/tmp/x.gguf")])
        #expect(RunPlanner.options(for: record).isEmpty)
        #expect(RunPlanner.unavailabilityReason(for: record) != nil)
    }
    // safetensors LLM needs conversion.
    let st = makeRecord(format: .safetensors, assetKind: .llm)
    #expect(RunPlanner.options(for: st).isEmpty)
    #expect(RunPlanner.unavailabilityReason(for: st)?.contains("conversion") == true)
}

@Test func runPlannerMLXRecordUsesServer() {
    let record = makeRecord(
        source: .hfCache, format: .mlx, assetKind: .llm,
        displayName: "mlx-community/Muse-Glimmer-1.5-30B-MLX-4bit"
    )
    let options = RunPlanner.options(for: record)
    #expect(options == [RunOption(engine: .mlxServer, mode: .chat,
                                  serverModel: "mlx-community/Muse-Glimmer-1.5-30B-MLX-4bit")])
    // A folder MLX dir (no repo-style id) gets no run option.
    let folderRecord = makeRecord(source: .folder, format: .mlx, assetKind: .llm, displayName: "my-mlx-dir")
    #expect(RunPlanner.options(for: folderRecord).isEmpty)
}

@Test func openAICompatibleClientParsing() throws {
    let body = OpenAICompatibleClient.chatBody(model: "mlx-community/X", messages: [["role": "user", "content": "Hi"]])
    #expect(body["model"] as? String == "mlx-community/X")
    #expect(body["stream"] as? Bool == false)

    let withContent = Data(#"{"choices":[{"message":{"role":"assistant","content":"Hello!"}}]}"#.utf8)
    #expect(try OpenAICompatibleClient.parseChatResponse(withContent) == "Hello!")

    // Reasoning model: content null, reasoning_content present.
    let reasoningOnly = Data(#"{"choices":[{"message":{"role":"assistant","content":null,"reasoning_content":"Thinking…"}}]}"#.utf8)
    #expect(try OpenAICompatibleClient.parseChatResponse(reasoningOnly) == "Thinking…")

    let models = Data(#"{"data":[{"id":"mlx-community/X"},{"id":"other/Y"}]}"#.utf8)
    #expect(try OpenAICompatibleClient.parseModelIDs(models) == ["mlx-community/X", "other/Y"])
}

@Test func ollamaClientPureBodiesAndParsing() throws {
    let chat = OllamaClient.chatBody(model: "qwen3:8b", messages: [["role": "user", "content": "Hi"]])
    #expect(chat["model"] as? String == "qwen3:8b")
    #expect(chat["stream"] as? Bool == false)
    #expect((chat["messages"] as? [[String: String]])?.first?["content"] == "Hi")

    let response = Data(#"{"message":{"role":"assistant","content":"Hello!"}}"#.utf8)
    #expect(try OllamaClient.parseChatResponse(response) == "Hello!")

    let generate = Data(#"{"response":"done"}"#.utf8)
    #expect(try OllamaClient.parseGenerateResponse(generate) == "done")

    let embeddings = Data(#"{"embeddings":[[0.1,0.2],[0.3,0.4]]}"#.utf8)
    #expect(try OllamaClient.parseEmbeddingsResponse(embeddings) == [[0.1, 0.2], [0.3, 0.4]])

    #expect(throws: (any Error).self) {
        try OllamaClient.parseChatResponse(Data("{}".utf8))
    }
}

@Test func llamaCppArgumentsAndParsing() throws {
    let args = LlamaCppServerManager.arguments(
        model: URL(fileURLWithPath: "/tmp/model.gguf"),
        port: 8081, ctxSize: 4096, alias: "model"
    )
    #expect(args.contains("-m"))
    #expect(args.contains("/tmp/model.gguf"))
    #expect(args.contains("--port"))
    #expect(args.contains("8081"))
    #expect(args.contains("-c"))
    #expect(args.contains("4096"))

    let noCtx = LlamaCppServerManager.arguments(
        model: URL(fileURLWithPath: "/tmp/model.gguf"),
        port: 8081, ctxSize: nil, alias: "model"
    )
    #expect(!noCtx.contains("-c"))

    let response = Data(#"{"choices":[{"message":{"role":"assistant","content":"Hi there"}}]}"#.utf8)
    #expect(try LlamaCppServerManager.parseChatResponse(response) == "Hi there")
}

@Test func engineLocatorFindsExecutableInSearchPath() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("engine-locator-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let exe = dir.appendingPathComponent("fake-llama-server")
    try Data("#!/bin/sh\n".utf8).write(to: exe)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    #expect(EngineLocator.locate("fake-llama-server", searchPaths: [dir]) == exe)
    #expect(EngineLocator.locate("does-not-exist", searchPaths: [dir]) == nil)
}

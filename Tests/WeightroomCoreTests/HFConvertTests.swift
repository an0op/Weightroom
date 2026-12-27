import Testing
import Foundation
@testable import WeightroomCore

@Test func hfConvertEligibility() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-hfconvert-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // MLX format is never eligible.
    let mlxRecord = makeRecord(format: .mlx, assetKind: .llm, displayName: "mlx-community/X")
    #expect(!HFConvertPlanner.isConvertible(record: mlxRecord))

    // safetensors format but no config.json on disk.
    var record = makeRecord(format: .safetensors, assetKind: .llm, displayName: "org/X")
    record.rootPath = dir
    #expect(!HFConvertPlanner.isConvertible(record: record))

    try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
    try Data().write(to: dir.appendingPathComponent("model.safetensors"))
    #expect(HFConvertPlanner.isConvertible(record: record))
}

@Test func findTargetModelDirMatchesSiblingRepo() throws {
    let hub = FileManager.default.temporaryDirectory.appendingPathComponent("wr-hub-\(UUID().uuidString)")
    let inputRepo = hub.appendingPathComponent("models--meta-models--Muse-Glimmer-1.5-30B-assistant", isDirectory: true)
    let inputSnapshot = inputRepo.appendingPathComponent("snapshots/abc", isDirectory: true)
    try FileManager.default.createDirectory(at: inputSnapshot, withIntermediateDirectories: true)
    let targetRepo = hub.appendingPathComponent("models--mlx-community--Muse-Glimmer-1.5-30B-MLX-4bit", isDirectory: true)
    let targetSnapshot = targetRepo.appendingPathComponent("snapshots/def", isDirectory: true)
    try FileManager.default.createDirectory(at: targetSnapshot, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: targetSnapshot.appendingPathComponent("tokenizer.json"))

    func normalized(_ url: URL) -> String {
        var p = url.path
        if p.hasPrefix("/private/") { p = String(p.dropFirst("/private".count)) }
        if p.hasSuffix("/") { p = String(p.dropLast()) }
        return p
    }
    #expect(ConverterToolchain.findTargetModelDir(inputDir: inputSnapshot).map(normalized) == normalized(targetSnapshot))
    // Without tokenizer.json there is no target.
    try FileManager.default.removeItem(at: targetSnapshot.appendingPathComponent("tokenizer.json"))
    #expect(ConverterToolchain.findTargetModelDir(inputDir: inputSnapshot) == nil)
}

@Test func hfConvertRunnerSurfacesScriptFailure() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-hfconvert-run-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fakePython = dir.appendingPathComponent("fake-python")
    try Data("#!/bin/sh\necho convert boom >&2\nexit 3\n".utf8).write(to: fakePython)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakePython.path)
    let tools = ConverterToolchain.Tools(
        repoRoot: dir, venvPython: fakePython,
        script: dir.appendingPathComponent("convert_hf_to_gguf.py")
    )
    let plan = HFConvertPlan(inputDir: dir, output: dir.appendingPathComponent("out-f16.gguf"), outtype: .f16)
    #expect(throws: HFConvertError.self) {
        _ = try ConverterToolchain.convert(tools: tools, plan: plan)
    }
}

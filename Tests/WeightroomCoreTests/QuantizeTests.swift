import Testing
import Foundation
@testable import WeightroomCore

/// Minimal GGUF fixture: one `general.file_type` KV and one tensor.
func writeTestGGUF(at url: URL, fileType: UInt32) throws {
    var g = Data()
    g.append(Data("GGUF".utf8))
    g.append(littleEndianData(UInt32(3)))     // version
    g.append(littleEndianData(UInt64(1)))     // tensor count
    g.append(littleEndianData(UInt64(1)))     // kv count
    g.append(ggufString("general.file_type"))
    g.append(littleEndianData(UInt32(4)))     // UINT32
    g.append(littleEndianData(fileType))
    // One tensor descriptor: name, 1 dim, type 0, offset 0.
    g.append(ggufString("blk.0.weight"))
    g.append(littleEndianData(UInt32(1)))
    g.append(littleEndianData(UInt64(4)))
    g.append(littleEndianData(UInt32(0)))
    g.append(littleEndianData(UInt64(0)))
    try g.write(to: url)
}

@Test func quantizePlannerNamingAndRequantizeFlag() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-quant-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Q8_0 (7) is already quantized -> --allow-requantize.
    let quantized = dir.appendingPathComponent("model-Q8_0.gguf")
    try writeTestGGUF(at: quantized, fileType: 7)
    let plan = try QuantizePlanner.plan(input: quantized, type: .q4KM)
    #expect(plan.output.path == dir.appendingPathComponent("model-Q8_0-Q4_K_M.gguf").path)
    #expect(plan.allowRequantize)
    #expect(plan.arguments.first == "--allow-requantize")
    #expect(plan.arguments.last == "Q4_K_M")

    // F16 (1) is a base type -> no flag.
    let base = dir.appendingPathComponent("model-F16.gguf")
    try writeTestGGUF(at: base, fileType: 1)
    let basePlan = try QuantizePlanner.plan(input: base, type: .q4KM)
    #expect(!basePlan.allowRequantize)
    #expect(!basePlan.arguments.contains("--allow-requantize"))
    #expect(basePlan.arguments == [base.path, basePlan.output.path, "Q4_K_M"])
}

@Test func quantizePlannerRefusesExistingOutput() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-quant-exists-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let input = dir.appendingPathComponent("model-Q8_0.gguf")
    try writeTestGGUF(at: input, fileType: 7)
    try Data().write(to: QuantizePlanner.outputURL(for: input, type: .q4KM))
    #expect(throws: QuantizeError.self) {
        _ = try QuantizePlanner.plan(input: input, type: .q4KM)
    }
}

@Test func quantizeRunnerSurfacesExecutableFailure() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-quant-runner-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = dir.appendingPathComponent("fake-llama-quantize")
    try Data("#!/bin/sh\necho quantize boom >&2\nexit 3\n".utf8).write(to: fake)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

    let plan = QuantizePlan(
        input: dir.appendingPathComponent("in.gguf"),
        output: dir.appendingPathComponent("out.gguf"),
        type: .q4KM,
        allowRequantize: false
    )
    #expect(throws: QuantizeError.self) {
        _ = try QuantizeRunner.run(executable: fake, plan: plan)
    }
}

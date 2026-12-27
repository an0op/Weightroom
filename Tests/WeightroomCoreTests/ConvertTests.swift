import Testing
import Foundation
@testable import WeightroomCore

@Test func convertPlannerModelNameAndModelfile() {
    let gguf = URL(fileURLWithPath: "/tmp/Qwen3.8-Flash-Next-GSQ RCO-abliterated-IQ2_XS-00001-of-00002.gguf")
    #expect(ConvertPlanner.modelName(for: gguf) == "qwen3.8-flash-next-gsq-rco-abliterated-iq2_xs-00001-of-00002")
    let plan = ConvertPlanner.makePlan(gguf: gguf)
    #expect(plan.modelfileContents == "FROM \(gguf.path)\n")
    #expect(plan.modelName == ConvertPlanner.modelName(for: gguf))
    // Explicit name wins.
    #expect(ConvertPlanner.makePlan(gguf: gguf, modelName: "my-model").modelName == "my-model")
}

@Test func convertPlannerPrimaryGGUFFileSkipsMmproj() {
    let record = makeRecord(files: [
        fileRef(path: "/tmp/mmproj-model-BF16.gguf"),
        fileRef(path: "/tmp/model-Q4_K_M.gguf"),
    ])
    #expect(ConvertPlanner.primaryGGUFFile(in: record) == URL(fileURLWithPath: "/tmp/model-Q4_K_M.gguf"))
}

@Test func convertRunnerSurfacesExecutableFailure() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wr-convert-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = dir.appendingPathComponent("fake-ollama")
    try Data("#!/bin/sh\necho create boom >&2\nexit 3\n".utf8).write(to: fake)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

    let plan = ConvertPlanner.makePlan(gguf: dir.appendingPathComponent("model.gguf"))
    #expect(throws: ConvertError.self) {
        try ConvertRunner.run(executable: fake, plan: plan, workDirectory: dir.appendingPathComponent("work"))
    }
}

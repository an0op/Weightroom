import Testing
import Foundation
@testable import WeightroomCore

@Test func comfyUIDetectorFindsInstall() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("wr-comfy-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    // No install yet.
    #expect(ComfyUIDetector.detect(home: home) == nil)

    // main.py alone is not enough.
    let root = home.appendingPathComponent("ComfyUI", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("main.py"))
    #expect(ComfyUIDetector.detect(home: home) == nil)

    // main.py + models/ is an install.
    try FileManager.default.createDirectory(at: root.appendingPathComponent("models", isDirectory: true), withIntermediateDirectories: true)
    let found = ComfyUIDetector.detect(home: home)
    #expect(found?.root == root)
    #expect(found?.modelsRoot.path == root.appendingPathComponent("models").path)
}

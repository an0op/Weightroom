import Testing
import Foundation
@testable import WeightroomCore

@Test func comfyUISubstitutesCheckpoint() {
    var workflow: [String: Any] = [
        "1": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": "old.safetensors"]],
        "2": ["class_type": "EmptyLatentImage", "inputs": ["width": 512]],
    ]
    let substituted = ComfyUIClient.substituteCheckpoint(workflow: workflow, checkpointName: "new.safetensors")
    let node1 = substituted["1"] as? [String: Any]
    let inputs = node1?["inputs"] as? [String: Any]
    #expect(inputs?["ckpt_name"] as? String == "new.safetensors")
    // Non-checkpoint nodes untouched.
    let node2 = substituted["2"] as? [String: Any]
    #expect((node2?["inputs"] as? [String: Any])?["width"] as? Int == 512)
}

@Test func comfyUIParsesPromptAndHistory() throws {
    #expect(try ComfyUIClient.parsePromptResponse(Data(#"{"prompt_id":"abc-123"}"#.utf8)) == "abc-123")

    let history = Data(#"""
    {"abc-123": {"status": {"status_str": "success", "completed": true},
                 "outputs": {"9": {"images": [{"filename": "ComfyUI_00001_.png", "subfolder": "", "type": "output"}]}}}}
    """#.utf8)
    let parsed = ComfyUIClient.parseHistory(history, promptID: "abc-123")
    #expect(parsed?.images == [ComfyOutputImage(filename: "ComfyUI_00001_.png", subfolder: "", type: "output")])
    #expect(parsed?.error == nil)

    // Absent entry (still queued) -> nil.
    #expect(ComfyUIClient.parseHistory(Data(#"{}"#.utf8), promptID: "abc-123") == nil)

    let errored = Data(#"{"abc-123": {"status": {"status_str": "error"}, "outputs": {}}}"#.utf8)
    #expect(ComfyUIClient.parseHistory(errored, promptID: "abc-123")?.error != nil)
}

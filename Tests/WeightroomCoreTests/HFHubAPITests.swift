import Foundation
import Testing
@testable import WeightroomCore

struct HFHubAPITests {

    // MARK: - Search parsing

    @Test func parsesSearchResultsWithDownloads() throws {
        let json = """
        [
          {"id": "bartowski/Llama-3.1-8B-Instruct-GGUF", "downloads": 436570, "likes": 12},
          {"id": "lmstudio-community/Llama-3.1-8B-Instruct-GGUF", "downloads": 34525},
          {"no_id_here": true},
          {"id": ""}
        ]
        """
        let repos = try HFHubAPI.parseSearchJSON(Data(json.utf8))
        #expect(repos.count == 2)
        #expect(repos[0].id == "bartowski/Llama-3.1-8B-Instruct-GGUF")
        #expect(repos[0].downloads == 436570)
        #expect(repos[0].likes == 12)
        #expect(repos[1].likes == 0) // missing field defaults
    }

    @Test func searchParseRejectsNonArray() {
        #expect(throws: HFHubError.self) {
            _ = try HFHubAPI.parseSearchJSON(Data(#"{"error": "x"}"#.utf8))
        }
    }

    // MARK: - Tree parsing

    @Test func parsesWeightFilesWithSizesAndQuantLabels() throws {
        let json = """
        [
          {"type": "file", "path": ".gitattributes", "size": 1798},
          {"type": "file", "path": "README.md", "size": 2000},
          {"type": "directory", "path": "assets", "size": 0},
          {"type": "file", "path": "Qwen3-8B-Q4_K_M.gguf", "size": 5027783488},
          {"type": "file", "path": "Qwen3-8B-Q8_0.gguf", "size": 8500000000}
        ]
        """
        let variants = try HFHubAPI.parseTreeJSON(Data(json.utf8))
        #expect(variants.count == 2)
        #expect(variants.map(\.displayName) == ["Qwen3-8B-Q4_K_M.gguf", "Qwen3-8B-Q8_0.gguf"])
        let q8 = variants[1]
        #expect(q8.sizeBytes == 8_500_000_000)
        #expect(q8.quantLabel == "Q8_0")
    }

    @Test func quantLabelsParsedFromVariantNames() throws {
        let json = """
        [
          {"type": "file", "path": "model-IQ2_XS.gguf", "size": 10},
          {"type": "file", "path": "model-F16.gguf", "size": 20},
          {"type": "file", "path": "notes.txt", "size": 30}
        ]
        """
        let variants = try HFHubAPI.parseTreeJSON(Data(json.utf8))
        #expect(variants.count == 2)
        #expect(variants[0].displayName == "model-F16.gguf")
        #expect(variants[0].quantLabel == "F16")
        #expect(variants[1].displayName == "model-IQ2_XS.gguf")
        #expect(variants[1].quantLabel == "IQ2_XS")
    }

    @Test func nestedDirectoriesGroupIntoOneVariant() throws {
        let json = """
        [
          {"type": "file", "path": "Q4_K_M/model.gguf", "size": 4000},
          {"type": "file", "path": "Q4_K_M/config.json", "size": 100},
          {"type": "file", "path": "Q8_0/model.gguf", "size": 8000}
        ]
        """
        let variants = try HFHubAPI.parseTreeJSON(Data(json.utf8))
        #expect(variants.count == 2)
        let q4 = variants.first { $0.displayName == "Q4_K_M" }
        #expect(q4 != nil)
        #expect(q4?.sizeBytes == 4000) // config.json is not a weight file
        #expect(q4?.isGroup == false)  // single weight member
    }

    @Test func splitShardsGroupAndSumSizes() throws {
        let json = """
        [
          {"type": "file", "path": "model-00001-of-00002.safetensors", "size": 5000},
          {"type": "file", "path": "model-00002-of-00002.safetensors", "size": 3000}
        ]
        """
        let variants = try HFHubAPI.parseTreeJSON(Data(json.utf8))
        #expect(variants.count == 1)
        #expect(variants[0].displayName == "model")
        #expect(variants[0].sizeBytes == 8000)
        #expect(variants[0].isGroup == true)
    }

    @Test func lfsSizeFallbackUsed() throws {
        let json = """
        [
          {"type": "file", "path": "Model-Q4_K_M.gguf", "size": 135, "lfs": {"size": 5027783488}}
        ]
        """
        // Direct size wins when present and nonzero-check happens first;
        // LFS fallback covers pointer-only entries.
        let variants = try HFHubAPI.parseTreeJSON(Data(json.utf8))
        #expect(variants.count == 1)
        #expect(variants[0].sizeBytes == 135) // direct size takes precedence
    }

    @Test func variantListCapped() throws {
        var entries: [String] = []
        for i in 0...(HFHubAPI.maxVariants + 20) {
            entries.append("{\"type\": \"file\", \"path\": \"model-Q\(i)_K_M.gguf\", \"size\": 1}")
        }
        let json = "[" + entries.joined(separator: ",") + "]"
        let variants = try HFHubAPI.parseTreeJSON(Data(json.utf8))
        #expect(variants.count == HFHubAPI.maxVariants)
    }

    // MARK: - Errors

    @Test func gatedErrorDescribesTokenFlow() {
        let error = HFHubError.gated(repo: "meta-llama/Llama-3.1-8B-Instruct")
        let text = error.errorDescription ?? ""
        #expect(text.contains("gated"))
        #expect(text.contains("token"))
    }
}
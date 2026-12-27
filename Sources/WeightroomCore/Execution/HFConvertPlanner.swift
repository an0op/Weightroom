import Foundation

/// Output precision for HF -> GGUF conversion.
public enum HFOutType: String, CaseIterable, Sendable, Hashable, Codable {
    case f32 = "f32"
    case f16 = "f16"
    case bf16 = "bf16"
    case q8_0 = "q8_0"
    case auto = "auto"

    public var label: String { rawValue }
}

public struct HFConvertPlan: Sendable, Hashable {
    public let inputDir: URL
    public let output: URL
    public let outtype: HFOutType
}

public enum HFConvertError: Error, LocalizedError {
    case inputNotConvertible(String)
    case toolPrepFailed(step: String, logTail: String)
    case failed(status: Int32, logTail: String)
    case outputMissing(URL)
    case invalidOutput(String)

    public var errorDescription: String? {
        switch self {
        case .inputNotConvertible(let detail): return "Input is not convertible: \(detail)"
        case .toolPrepFailed(let step, let tail): return "Tool preparation failed at \(step): \(tail)"
        case .failed(let status, let tail): return "convert_hf_to_gguf.py exited with status \(status): \(tail)"
        case .outputMissing(let url): return "Conversion finished but no output at \(url.path)"
        case .invalidOutput(let detail): return "Output is not a readable GGUF: \(detail)"
        }
    }
}

/// Plans HF (transformers safetensors) -> GGUF conversion. Only
/// `.safetensors` records whose root directory holds a `config.json`
/// and safetensors shards are eligible; MLX layouts and GGUF inputs
/// are refused up front instead of failing deep inside the script.
public enum HFConvertPlanner {

    public static func isConvertible(
        record: ModelRecord,
        fileManager: FileManager = .default
    ) -> Bool {
        guard record.format == .safetensors else { return false }
        guard let contents = try? fileManager.contentsOfDirectory(
            at: record.rootPath,
            includingPropertiesForKeys: nil
        ) else { return false }
        let names = contents.map(\.lastPathComponent)
        guard names.contains("config.json") else { return false }
        return names.contains { $0.hasSuffix(".safetensors") }
    }

    public static func makePlan(
        record: ModelRecord,
        outtype: HFOutType,
        outputDirectory: URL
    ) -> HFConvertPlan {
        let base = record.displayName
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") })
            .joined(separator: "-")
        let output = outputDirectory.appendingPathComponent("\(base)-\(outtype.rawValue).gguf")
        return HFConvertPlan(inputDir: record.rootPath, output: output, outtype: outtype)
    }
}

/// Prepares the conversion toolchain: a shallow llama.cpp clone plus
/// a `uv` virtualenv with torch/transformers/gguf, under a tools
/// directory. Idempotent: existing pieces are reused.
public enum ConverterToolchain {

    public struct Tools: Sendable, Hashable {
        public let repoRoot: URL
        public let venvPython: URL
        public let script: URL
    }

    public static let repositoryURL = "https://github.com/ggml-org/llama.cpp.git"

    static func runProcess(executable: URL, arguments: [String]) -> (status: Int32, log: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, "failed to launch \(executable.lastPathComponent): \(error.localizedDescription)")
        }
        process.waitUntilExit()
        let log = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, log)
    }

    public static func prepare(toolsRoot: URL, uv: URL) throws -> Tools {
        let fm = FileManager.default
        let repoRoot = toolsRoot.appendingPathComponent("gguf-convert", isDirectory: true)
        let script = repoRoot.appendingPathComponent("convert_hf_to_gguf.py")
        try fm.createDirectory(at: toolsRoot, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: script.path) {
            let git = URL(fileURLWithPath: "/usr/bin/git")
            let result = runProcess(executable: git, arguments: [
                "clone", "--depth", "1", "--filter=blob:none", Self.repositoryURL, repoRoot.path,
            ])
            guard result.status == 0, fm.fileExists(atPath: script.path) else {
                throw HFConvertError.toolPrepFailed(step: "git clone", logTail: String(result.log.suffix(400)))
            }
        }

        let venv = toolsRoot.appendingPathComponent("venv", isDirectory: true)
        let venvPython = venv.appendingPathComponent("bin/python")
        if !fm.fileExists(atPath: venvPython.path) {
            let result = runProcess(executable: uv, arguments: ["venv", venv.path, "--python", "3.12"])
            guard result.status == 0 else {
                throw HFConvertError.toolPrepFailed(step: "uv venv", logTail: String(result.log.suffix(400)))
            }
        }

        let install = runProcess(executable: uv, arguments: [
            "pip", "install", "--python", venvPython.path,
            "gguf", "transformers", "torch", "numpy", "sentencepiece", "mistral_common",
        ])
        guard install.status == 0 else {
            throw HFConvertError.toolPrepFailed(step: "uv pip install", logTail: String(install.log.suffix(400)))
        }

        return Tools(repoRoot: repoRoot, venvPython: venvPython, script: script)
    }

    /// Runs `convert_hf_to_gguf.py` and verifies the output is a
    /// readable GGUF file. Draft models need `--target-model-dir`;
    /// when the first attempt fails with that specific error, retry
    /// once with the best-matching sibling repo in the same hub cache.
    public static func convert(tools: Tools, plan: HFConvertPlan) throws -> URL {
        let baseArguments = [
            tools.script.path,
            plan.inputDir.path,
            "--outfile", plan.output.path,
            "--outtype", plan.outtype.rawValue,
        ]
        let first = runProcess(executable: tools.venvPython, arguments: baseArguments)
        if first.status == 0 {
            try verifyOutput(plan.output)
            return plan.output
        }
        if first.log.contains("requires --target-model-dir"),
           let target = findTargetModelDir(inputDir: plan.inputDir) {
            let retry = runProcess(executable: tools.venvPython, arguments: baseArguments + [
                "--target-model-dir", target.path,
            ])
            if retry.status == 0 {
                try verifyOutput(plan.output)
                return plan.output
            }
            throw HFConvertError.failed(status: retry.status, logTail: String(retry.log.suffix(500)))
        }
        throw HFConvertError.failed(status: first.status, logTail: String(first.log.suffix(500)))
    }

    private static func verifyOutput(_ output: URL) throws {
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw HFConvertError.outputMissing(output)
        }
        do {
            _ = try GGUFReader.readHeader(at: output)
        } catch {
            throw HFConvertError.invalidOutput(error.localizedDescription)
        }
    }

    /// Sibling hub repo (not the input) whose name shares a token with
    /// the input repo and whose snapshot holds a tokenizer.json.
    public static func findTargetModelDir(inputDir: URL, fileManager: FileManager = .default) -> URL? {
        // inputDir = <hub>/models--<repo>/snapshots/<commit>
        let repoDir = inputDir.deletingLastPathComponent().deletingLastPathComponent()
        let hub = repoDir.deletingLastPathComponent()
        guard let entries = try? fileManager.contentsOfDirectory(at: hub, includingPropertiesForKeys: nil) else {
            return nil
        }
        let inputName = repoDir.lastPathComponent
            .replacingOccurrences(of: "models--", with: "")
            .replacingOccurrences(of: "--", with: "/")
        let inputTokens = Set(inputName.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map { $0.lowercased() }.filter { $0.count >= 4 })
        guard !inputTokens.isEmpty else { return nil }
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard entry.lastPathComponent.hasPrefix("models--"), entry != repoDir else { continue }
            let candidateName = entry.lastPathComponent
                .replacingOccurrences(of: "models--", with: "")
                .replacingOccurrences(of: "--", with: "/")
            let candidateTokens = Set(candidateName.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
                .map { $0.lowercased() }.filter { $0.count >= 4 })
            guard !inputTokens.isDisjoint(with: candidateTokens) else { continue }
            let snapshots = entry.appendingPathComponent("snapshots", isDirectory: true)
            guard let commits = try? fileManager.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil) else {
                continue
            }
            for commit in commits {
                if fileManager.fileExists(atPath: commit.appendingPathComponent("tokenizer.json").path) {
                    return commit
                }
            }
        }
        return nil
    }
}

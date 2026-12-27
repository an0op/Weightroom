import Foundation

/// Plans `ollama create` conversions from a GGUF file: a Modelfile
/// whose only directive is `FROM <gguf path>`. The source GGUF is
/// never modified; Ollama writes its own blob store.
public struct OllamaConvertPlan: Sendable, Hashable {
    public let gguf: URL
    public let modelName: String
    public let modelfileContents: String

    public init(gguf: URL, modelName: String) {
        self.gguf = gguf
        self.modelName = modelName
        self.modelfileContents = "FROM \(gguf.path)\n"
    }
}

public enum ConvertError: Error, LocalizedError {
    case executableNotFound(String)
    case failedToStart(String)
    case failed(status: Int32, logTail: String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name): return "Executable not found: \(name)"
        case .failedToStart(let detail): return "ollama failed to start: \(detail)"
        case .failed(let status, let tail): return "ollama create exited with status \(status): \(tail)"
        }
    }
}

public enum ConvertPlanner {

    /// First non-mmproj GGUF file of a record, sorted by name.
    public static func primaryGGUFFile(in record: ModelRecord) -> URL? {
        record.files
            .filter { $0.path.pathExtension.lowercased() == "gguf" }
            .filter { !$0.path.lastPathComponent.lowercased().hasPrefix("mmproj") }
            .sorted { $0.path.lastPathComponent < $1.path.lastPathComponent }
            .first?.path
    }

    /// Ollama model name derived from a GGUF file: basename without
    /// extension, lowercased, characters outside [a-z0-9._-] replaced
    /// with "-".
    public static func modelName(for gguf: URL) -> String {
        let base = gguf.deletingPathExtension().lastPathComponent
        return base.lowercased().map { ch in
            (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-") ? ch : "-"
        }.reduce(into: "") { $0.append($1) }
    }

    public static func makePlan(gguf: URL, modelName: String? = nil) -> OllamaConvertPlan {
        OllamaConvertPlan(gguf: gguf, modelName: modelName ?? Self.modelName(for: gguf))
    }
}

/// Runs `ollama create` for a plan, writing the Modelfile into a
/// caller-provided work directory first.
public enum ConvertRunner {

    public static func run(executable: URL, plan: OllamaConvertPlan, workDirectory: URL) throws {
        let modelfile = workDirectory.appendingPathComponent("Modelfile")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        try plan.modelfileContents.write(to: modelfile, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = executable
        process.arguments = ["create", plan.modelName, "-f", modelfile.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw ConvertError.failedToStart(error.localizedDescription)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let log = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ConvertError.failed(status: process.terminationStatus, logTail: String(log.suffix(500)))
        }
    }
}

import Foundation

/// A quantization target accepted by `llama-quantize`.
public enum QuantType: String, CaseIterable, Sendable, Hashable, Codable {
    case q2K = "Q2_K"
    case q3KS = "Q3_K_S"
    case q3KM = "Q3_K_M"
    case q3KL = "Q3_K_L"
    case q4_0 = "Q4_0"
    case q4_1 = "Q4_1"
    case q4KS = "Q4_K_S"
    case q4KM = "Q4_K_M"
    case q5KS = "Q5_K_S"
    case q5KM = "Q5_K_M"
    case q6K = "Q6_K"
    case q8_0 = "Q8_0"
    case f16 = "F16"
    case f32 = "F32"
    case iq2XXS = "IQ2_XXS"
    case iq2XS = "IQ2_XS"
    case iq3XXS = "IQ3_XXS"
    case iq3XS = "IQ3_XS"
    case iq3S = "IQ3_S"
    case iq3M = "IQ3_M"
    case iq4NL = "IQ4_NL"
    case iq4XS = "IQ4_XS"
    case iq2S = "IQ2_S"
    case iq2M = "IQ2_M"

    public var label: String { rawValue }
}

public struct QuantizePlan: Sendable, Hashable {
    public let input: URL
    public let output: URL
    public let type: QuantType
    /// Input is already quantized (file_type not F32/F16): pass
    /// `--allow-requantize` or llama-quantize refuses.
    public let allowRequantize: Bool

    public var arguments: [String] {
        var args: [String] = []
        if allowRequantize { args.append("--allow-requantize") }
        args += [input.path, output.path, type.rawValue]
        return args
    }
}

public enum QuantizeError: Error, LocalizedError {
    case unreadableInput(String)
    case outputExists(URL)
    case executableNotFound(String)
    case failedToStart(String)
    case failed(status: Int32, logTail: String)
    case outputMissing(URL)

    public var errorDescription: String? {
        switch self {
        case .unreadableInput(let detail): return "Cannot read input GGUF header: \(detail)"
        case .outputExists(let url): return "Output already exists (never overwritten): \(url.path)"
        case .executableNotFound(let name): return "Executable not found: \(name)"
        case .failedToStart(let detail): return "llama-quantize failed to start: \(detail)"
        case .failed(let status, let tail): return "llama-quantize exited with status \(status): \(tail)"
        case .outputMissing(let url): return "llama-quantize succeeded but no output at \(url.path)"
        }
    }
}

/// Plans GGUF quantization. The source is never modified; the output is
/// a sibling file `<base>-<TYPE>.gguf`, and an existing output refuses
/// the plan instead of being overwritten.
public enum QuantizePlanner {

    public static func outputURL(for input: URL, type: QuantType) -> URL {
        URL(fileURLWithPath: input.deletingPathExtension().path + "-" + type.rawValue + ".gguf")
    }

    /// True when the GGUF `general.file_type` is a quantized type
    /// (anything other than F32=0 / F16=1).
    public static func isAlreadyQuantized(fileType: UInt32?) -> Bool {
        guard let fileType else { return false }
        return fileType != 0 && fileType != 1
    }

    public static func plan(input: URL, type: QuantType) throws -> QuantizePlan {
        let header = try GGUFReader.readHeader(at: input)
        let output = outputURL(for: input, type: type)
        if FileManager.default.fileExists(atPath: output.path) {
            throw QuantizeError.outputExists(output)
        }
        return QuantizePlan(
            input: input,
            output: output,
            type: type,
            allowRequantize: isAlreadyQuantized(fileType: header.fileType)
        )
    }
}

/// Runs `llama-quantize` for a plan, capturing its log, and verifies
/// the output file afterwards.
public enum QuantizeRunner {

    public static func run(executable: URL, plan: QuantizePlan) throws -> URL {
        let process = Process()
        process.executableURL = executable
        process.arguments = plan.arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw QuantizeError.failedToStart(error.localizedDescription)
        }
        process.waitUntilExit()
        let log = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw QuantizeError.failed(status: process.terminationStatus,
                                       logTail: String(log.suffix(500)))
        }
        guard FileManager.default.fileExists(atPath: plan.output.path),
              let size = try? FileManager.default.attributesOfItem(atPath: plan.output.path)[.size] as? Int,
              size > 0 else {
            throw QuantizeError.outputMissing(plan.output)
        }
        return plan.output
    }
}

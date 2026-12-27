import Foundation

public enum LlamaCppError: Error, LocalizedError {
    case executableNotFound(String)
    case failedToStart(String)
    case healthTimeout(seconds: Int)
    case http(status: Int, body: String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name): return "Executable not found: \(name)"
        case .failedToStart(let detail): return "llama-server failed to start: \(detail)"
        case .healthTimeout(let seconds): return "llama-server did not become healthy within \(seconds)s"
        case .http(let status, let body): return "llama-server returned HTTP \(status): \(body)"
        case .badResponse(let detail): return "Bad llama-server response: \(detail)"
        }
    }
}

/// Manages a `llama-server` subprocess for one GGUF file: spawn, wait
/// for /health, OpenAI-compatible chat, stop. The server is local-only
/// (127.0.0.1) and is stopped when the manager is deallocated or
/// `stop()` is called.
public final class LlamaCppServerManager: @unchecked Sendable {
    public let executable: URL
    public let model: URL
    public let port: Int
    public let ctxSize: Int?
    public let alias: String

    private let process = Process()
    private let session: URLSession
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var lastLog: String = ""

    public init(executable: URL, model: URL, port: Int = 8081, ctxSize: Int? = nil, alias: String? = nil, session: URLSession = .shared) {
        self.executable = executable
        self.model = model
        self.port = port
        self.ctxSize = ctxSize
        self.alias = alias ?? model.deletingPathExtension().lastPathComponent
        self.session = session
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    public var endpoint: String { "http://127.0.0.1:\(port)" }
    public var isRunning: Bool { process.isRunning }

    // MARK: - Pure builders

    public static func arguments(model: URL, port: Int, ctxSize: Int?, alias: String) -> [String] {
        var args = ["-m", model.path, "--host", "127.0.0.1", "--port", "\(port)", "--alias", alias]
        if let ctxSize { args += ["-c", "\(ctxSize)"] }
        return args
    }

    public static func chatBody(model: String, messages: [[String: String]], temperature: Double? = nil) -> [String: Any] {
        var body: [String: Any] = ["model": model, "messages": messages, "stream": false]
        if let temperature { body["temperature"] = temperature }
        return body
    }

    /// Extracts the assistant reply from an OpenAI-compatible response.
    public static func parseChatResponse(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw LlamaCppError.badResponse("no choices[0].message.content in /v1/chat/completions response")
        }
        return content
    }

    // MARK: - Lifecycle

    public func start(healthTimeoutSeconds: Int = 120) async throws {
        guard !process.isRunning else { return }
        let args = Self.arguments(model: model, port: port, ctxSize: ctxSize, alias: alias)
        process.executableURL = executable
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        stdoutPipe = outPipe
        stderrPipe = errPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            throw LlamaCppError.failedToStart(error.localizedDescription)
        }

        // Poll /health until the server is up, or give up.
        let deadline = Date().addingTimeInterval(TimeInterval(healthTimeoutSeconds))
        while Date() < deadline {
            if !process.isRunning {
                lastLog = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw LlamaCppError.failedToStart(lastLog.isEmpty ? "exited immediately" : lastLog)
            }
            if await isHealthy() { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        stop()
        throw LlamaCppError.healthTimeout(seconds: healthTimeoutSeconds)
    }

    public func stop() {
        if process.isRunning { process.terminate() }
    }

    func isHealthy() async -> Bool {
        guard let url = URL(string: "\(endpoint)/health") else { return false }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return false }
            // llama.cpp returns {"status":"ok"} when loaded.
            let text = String(data: data, encoding: .utf8) ?? ""
            return text.contains("\"ok\"")
        } catch {
            return false
        }
    }

    /// Chat against the running server; returns the assistant reply.
    public func chat(messages: [[String: String]], temperature: Double? = nil) async throws -> String {
        guard let url = URL(string: "\(endpoint)/v1/chat/completions") else {
            throw LlamaCppError.badResponse("invalid endpoint")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: Self.chatBody(model: alias, messages: messages, temperature: temperature))
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LlamaCppError.badResponse("non-HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw LlamaCppError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        return try Self.parseChatResponse(data)
    }
}

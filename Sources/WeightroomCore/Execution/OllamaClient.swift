import Foundation

public enum OllamaError: Error, LocalizedError {
    case daemonUnreachable(String)
    case http(status: Int, body: String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .daemonUnreachable(let detail): return "Ollama daemon unreachable: \(detail)"
        case .http(let status, let body): return "Ollama returned HTTP \(status): \(body)"
        case .badResponse(let detail): return "Bad Ollama response: \(detail)"
        }
    }
}

/// Thin HTTP client for the Ollama daemon (default 127.0.0.1:11434,
/// `OLLAMA_HOST` overrides). Request bodies and response parsing are
/// pure functions so they can be unit-tested without a daemon.
public struct OllamaClient: Sendable {
    public let baseURL: URL
    public let session: URLSession

    public init(baseURL: URL? = nil, session: URLSession = .shared) {
        if let baseURL {
            self.baseURL = baseURL
        } else if let host = ProcessInfo.processInfo.environment["OLLAMA_HOST"], !host.isEmpty {
            self.baseURL = URL(string: host.hasPrefix("http") ? host : "http://\(host)") ?? Self.defaultBaseURL
        } else {
            self.baseURL = Self.defaultBaseURL
        }
        self.session = session
    }

    public static let defaultBaseURL = URL(string: "http://127.0.0.1:11434")!

    // MARK: - Pure request builders

    public static func chatBody(model: String, messages: [[String: String]], options: [String: Any]? = nil) -> [String: Any] {
        var body: [String: Any] = ["model": model, "messages": messages, "stream": false]
        if let options { body["options"] = options }
        return body
    }

    public static func generateBody(model: String, prompt: String, options: [String: Any]? = nil) -> [String: Any] {
        var body: [String: Any] = ["model": model, "prompt": prompt, "stream": false]
        if let options { body["options"] = options }
        return body
    }

    public static func embeddingsBody(model: String, inputs: [String]) -> [String: Any] {
        ["model": model, "input": inputs]
    }

    // MARK: - Pure response parsing

    /// Extracts the assistant reply from an /api/chat response.
    public static func parseChatResponse(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw OllamaError.badResponse("no message.content in /api/chat response")
        }
        return content
    }

    /// Extracts the generated text from an /api/generate response.
    public static func parseGenerateResponse(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let response = object["response"] as? String else {
            throw OllamaError.badResponse("no response in /api/generate response")
        }
        return response
    }

    /// Extracts the embedding vectors from an /api/embeddings response.
    public static func parseEmbeddingsResponse(_ data: Data) throws -> [[Double]] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let embeddings = object["embeddings"] as? [[Any]] else {
            throw OllamaError.badResponse("no embeddings in /api/embeddings response")
        }
        return embeddings.map { row in row.compactMap { value in
            if let number = value as? NSNumber { return number.doubleValue }
            if let double = value as? Double { return double }
            return nil
        } }
    }

    // MARK: - Live calls

    private func postJSON(path: String, body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OllamaError.badResponse("non-HTTP response")
            }
            guard (200...299).contains(http.statusCode) else {
                throw OllamaError.http(status: http.statusCode,
                                       body: String(data: data, encoding: .utf8) ?? "")
            }
            return data
        } catch let error as OllamaError {
            throw error
        } catch {
            throw OllamaError.daemonUnreachable(error.localizedDescription)
        }
    }

    /// Sends a chat conversation; returns the assistant's reply text.
    public func chat(model: String, messages: [[String: String]], options: [String: Any]? = nil) async throws -> String {
        let data = try await postJSON(path: "api/chat", body: Self.chatBody(model: model, messages: messages, options: options))
        return try Self.parseChatResponse(data)
    }

    /// Single-prompt completion.
    public func generate(model: String, prompt: String, options: [String: Any]? = nil) async throws -> String {
        let data = try await postJSON(path: "api/generate", body: Self.generateBody(model: model, prompt: prompt, options: options))
        return try Self.parseGenerateResponse(data)
    }

    /// Embedding vectors for the given inputs.
    public func embed(model: String, inputs: [String]) async throws -> [[Double]] {
        let data = try await postJSON(path: "api/embeddings", body: Self.embeddingsBody(model: model, inputs: inputs))
        return try Self.parseEmbeddingsResponse(data)
    }
}

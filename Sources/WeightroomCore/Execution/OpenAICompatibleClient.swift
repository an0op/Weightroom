import Foundation

public enum OpenAICompatibleError: Error, LocalizedError {
    case serverUnreachable(String)
    case http(status: Int, body: String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .serverUnreachable(let detail): return "MLX server unreachable: \(detail)"
        case .http(let status, let body): return "MLX server returned HTTP \(status): \(body)"
        case .badResponse(let detail): return "Bad MLX server response: \(detail)"
        }
    }
}

/// OpenAI-compatible client for a local MLX server (default
/// http://127.0.0.1:8000). Used to run `.mlx` records without
/// converting them to GGUF. Request bodies and response parsing are
/// pure functions so they can be unit-tested without a server.
public struct OpenAICompatibleClient: Sendable {
    public let baseURL: URL
    public let session: URLSession

    public init(baseURL: URL? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL ?? Self.defaultBaseURL
        self.session = session
    }

    public static let defaultBaseURL = URL(string: "http://127.0.0.1:8000")!

    // MARK: - Pure builders

    public static func chatBody(model: String, messages: [[String: String]], maxTokens: Int? = nil) -> [String: Any] {
        var body: [String: Any] = ["model": model, "messages": messages, "stream": false]
        if let maxTokens { body["max_tokens"] = maxTokens }
        return body
    }

    // MARK: - Pure parsing

    /// Extracts the assistant reply from a /v1/chat/completions
    /// response. Falls back to `reasoning_content` when `content` is
    /// null (reasoning models that spent the whole budget thinking).
    public static func parseChatResponse(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw OpenAICompatibleError.badResponse("no choices[0].message in /v1/chat/completions response")
        }
        if let content = message["content"] as? String, !content.isEmpty {
            return content
        }
        if let reasoning = message["reasoning_content"] as? String, !reasoning.isEmpty {
            return reasoning
        }
        throw OpenAICompatibleError.badResponse("message has neither content nor reasoning_content")
    }

    /// Model ids from a /v1/models response.
    public static func parseModelIDs(_ data: Data) throws -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArray = object["data"] as? [[String: Any]] else {
            throw OpenAICompatibleError.badResponse("no data in /v1/models response")
        }
        return dataArray.compactMap { $0["id"] as? String }
    }

    // MARK: - Live calls

    public func chat(model: String, messages: [[String: String]], maxTokens: Int? = nil) async throws -> String {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: Self.chatBody(model: model, messages: messages, maxTokens: maxTokens))
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OpenAICompatibleError.badResponse("non-HTTP response")
            }
            guard (200...299).contains(http.statusCode) else {
                throw OpenAICompatibleError.http(status: http.statusCode,
                                                 body: String(data: data, encoding: .utf8) ?? "")
            }
            return try Self.parseChatResponse(data)
        } catch let error as OpenAICompatibleError {
            throw error
        } catch {
            throw OpenAICompatibleError.serverUnreachable(error.localizedDescription)
        }
    }

    public func listModels() async throws -> [String] {
        let (data, response) = try await session.data(from: baseURL.appendingPathComponent("v1/models"))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw OpenAICompatibleError.http(status: (response as? HTTPURLResponse)?.statusCode ?? -1,
                                             body: String(data: data, encoding: .utf8) ?? "")
        }
        return try Self.parseModelIDs(data)
    }
}

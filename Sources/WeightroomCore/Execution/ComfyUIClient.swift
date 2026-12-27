import Foundation

public enum ComfyUIError: Error, LocalizedError {
    case serverUnreachable(String)
    case http(status: Int, body: String)
    case badResponse(String)
    case workflowFailed(String)
    case timeout(seconds: Int)

    public var errorDescription: String? {
        switch self {
        case .serverUnreachable(let detail): return "ComfyUI server unreachable: \(detail)"
        case .http(let status, let body): return "ComfyUI returned HTTP \(status): \(body)"
        case .badResponse(let detail): return "Bad ComfyUI response: \(detail)"
        case .workflowFailed(let detail): return "Workflow failed: \(detail)"
        case .timeout(let seconds): return "Workflow did not finish within \(seconds)s"
        }
    }
}

public struct ComfyOutputImage: Sendable, Hashable {
    public let filename: String
    public let subfolder: String
    public let type: String
}

/// HTTP client for a local ComfyUI server (default 127.0.0.1:8188).
/// Workflows are API-format JSON (node id -> {class_type, inputs}).
/// Request building and response parsing are pure functions.
public struct ComfyUIClient: Sendable {
    public let baseURL: URL
    public let session: URLSession

    public init(baseURL: URL? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL ?? Self.defaultBaseURL
        self.session = session
    }

    public static let defaultBaseURL = URL(string: "http://127.0.0.1:8188")!

    // MARK: - Pure helpers

    /// Rewrites every `CheckpointLoaderSimple` node's `ckpt_name` to
    /// `checkpointName`. Workflows without such a node pass through
    /// unchanged.
    public static func substituteCheckpoint(
        workflow: [String: Any],
        checkpointName: String
    ) -> [String: Any] {
        var result = workflow
        for (nodeID, nodeValue) in workflow {
            guard var node = nodeValue as? [String: Any],
                  (node["class_type"] as? String) == "CheckpointLoaderSimple",
                  var inputs = node["inputs"] as? [String: Any] else { continue }
            inputs["ckpt_name"] = checkpointName
            node["inputs"] = inputs
            result[nodeID] = node
        }
        return result
    }

    public static func parsePromptResponse(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let promptID = object["prompt_id"] as? String else {
            throw ComfyUIError.badResponse("no prompt_id in /prompt response")
        }
        return promptID
    }

    /// Parses /history/<id>: returns the produced images and whether
    /// the run finished with an error. `nil` when the entry is absent
    /// (still queued/running).
    public static func parseHistory(_ data: Data, promptID: String) -> (images: [ComfyOutputImage], error: String?)? {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = top[promptID] as? [String: Any] else { return nil }
        var images: [ComfyOutputImage] = []
        if let outputs = entry["outputs"] as? [String: Any] {
            for (_, nodeOutput) in outputs {
                guard let node = nodeOutput as? [String: Any],
                      let imageArray = node["images"] as? [[String: Any]] else { continue }
                for image in imageArray {
                    guard let filename = image["filename"] as? String else { continue }
                    images.append(ComfyOutputImage(
                        filename: filename,
                        subfolder: image["subfolder"] as? String ?? "",
                        type: image["type"] as? String ?? "output"
                    ))
                }
            }
        }
        var error: String?
        if let status = entry["status"] as? [String: Any],
           (status["status_str"] as? String) == "error" {
            error = "ComfyUI reported an error for this prompt"
        }
        return (images, error)
    }

    // MARK: - Live calls

    private func request(_ urlRequest: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                throw ComfyUIError.badResponse("non-HTTP response")
            }
            guard (200...299).contains(http.statusCode) else {
                throw ComfyUIError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
            }
            return data
        } catch let error as ComfyUIError {
            throw error
        } catch {
            throw ComfyUIError.serverUnreachable(error.localizedDescription)
        }
    }

    /// Queues a workflow; returns its prompt id.
    public func queuePrompt(workflow: [String: Any]) async throws -> String {
        var req = URLRequest(url: baseURL.appendingPathComponent("prompt"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["prompt": workflow])
        return try Self.parsePromptResponse(try await request(req))
    }

    /// Polls history until the prompt completes or `timeoutSeconds`
    /// elapse. Returns the produced images.
    public func waitForOutputs(promptID: String, timeoutSeconds: Int = 600, pollIntervalSeconds: Double = 2) async throws -> [ComfyOutputImage] {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while Date() < deadline {
            if let parsed = try await fetchHistory(promptID: promptID) {
                if let error = parsed.error { throw ComfyUIError.workflowFailed(error) }
                if !parsed.images.isEmpty { return parsed.images }
            }
            try? await Task.sleep(nanoseconds: UInt64(pollIntervalSeconds * 1_000_000_000))
        }
        throw ComfyUIError.timeout(seconds: timeoutSeconds)
    }

    func fetchHistory(promptID: String) async throws -> (images: [ComfyOutputImage], error: String?)? {
        var req = URLRequest(url: baseURL.appendingPathComponent("history/\(promptID)"))
        req.httpMethod = "GET"
        let data = try await request(req)
        return Self.parseHistory(data, promptID: promptID)
    }

    /// Downloads one produced image from /view.
    public func downloadImage(_ image: ComfyOutputImage) async throws -> Data {
        var components = URLComponents(url: baseURL.appendingPathComponent("view"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "filename", value: image.filename),
            URLQueryItem(name: "subfolder", value: image.subfolder),
            URLQueryItem(name: "type", value: image.type),
        ]
        guard let url = components?.url else { throw ComfyUIError.badResponse("bad /view URL") }
        return try await request(URLRequest(url: url))
    }
}

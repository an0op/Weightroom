import Foundation

// MARK: - Types

/// A repository candidate returned by Hugging Face search.
public struct HFHubRepo: Sendable, Identifiable, Hashable {
    /// Repository id, e.g. "bartowski/Llama-3.1-8B-Instruct-GGUF".
    public let id: String
    public var downloads: Int
    public var likes: Int

    public init(id: String, downloads: Int = 0, likes: Int = 0) {
        self.id = id
        self.downloads = downloads
        self.likes = likes
    }
}

/// One downloadable weight variant inside a repository: a single quantization
/// file, a nested per-quant directory, or a group of split shards.
public struct HFHubVariant: Sendable, Identifiable, Hashable {
    /// Path (or paths for grouped variants) inside the repo.
    public let path: String
    /// Human label, e.g. "Model-Q8_0.gguf" or a quant directory name.
    public let displayName: String
    public var quantLabel: String?
    public var sizeBytes: Int64
    /// True when the variant bundles several files (split shards or a directory).
    public var isGroup: Bool

    public var id: String { path }

    public init(path: String, displayName: String, quantLabel: String?, sizeBytes: Int64, isGroup: Bool = false) {
        self.path = path
        self.displayName = displayName
        self.quantLabel = quantLabel
        self.sizeBytes = sizeBytes
        self.isGroup = isGroup
    }
}

public enum HFHubError: Error, LocalizedError {
    /// The repository exists but requires license acceptance + an HF token.
    case gated(repo: String)
    case http(status: Int)
    case network(String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .gated(let repo):
            return "\(repo) is gated. Accept the license on huggingface.co, then add your HF token below."
        case .http(let status):
            return "Hugging Face responded with HTTP \(status)."
        case .network(let message):
            return "Network error: \(message)"
        case .badResponse:
            return "Unexpected response from Hugging Face."
        }
    }
}

// MARK: - Client

/// Thin client for the public Hugging Face Hub API (no SDK, URLSession only).
///
/// Endpoints used:
/// - `GET /api/models?search=…&limit=…&sort=downloads` — repo candidates
/// - `GET /api/models/<repo>/tree/main?recursive=1` — file tree with sizes
///
/// Gated repositories answer 401/403 (`{"error":"Invalid username or
/// password."}`); pass a bearer token via `token` to list/download those.
public struct HFHubAPI: Sendable {

    public static let baseURL = "https://huggingface.co"
    public static let defaultSearchLimit = 20
    /// Safety cap so a 1000-file repo cannot flood the picker.
    public static let maxVariants = 200

    /// File extensions that count as model weight variants.
    public static let weightExtensions: Set<String> = [
        "gguf", "safetensors", "bin", "npz", "pt", "pth", "msgpack",
    ]

    /// Optional bearer token for gated repositories (see HFTokenStore).
    public var token: String?

    public init(token: String? = nil) {
        self.token = token
    }

    // MARK: Endpoints

    /// Search repositories by free text, most-downloaded first.
    public func search(_ query: String, limit: Int = Self.defaultSearchLimit) async throws -> [HFHubRepo] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            throw HFHubError.badResponse
        }
        let urlString = "\(Self.baseURL)/api/models?search=\(encoded)&limit=\(limit)&sort=downloads"
        let (data, status) = try await get(urlString)
        guard status == 200 else { throw error(for: status) }
        return try Self.parseSearchJSON(data)
    }

    /// All weight variants of a repository, alphabetical by display name.
    public func variants(repoID: String) async throws -> [HFHubVariant] {
        let urlString = "\(Self.baseURL)/api/models/\(repoID)/tree/main?recursive=1"
        let (data, status) = try await get(urlString)
        if status == 401 || status == 403 { throw HFHubError.gated(repo: repoID) }
        guard status == 200 else { throw error(for: status) }
        return try Self.parseTreeJSON(data)
    }

    // MARK: Transport

    private func get(_ urlString: String) async throws -> (Data, Int) {
        guard let url = URL(string: urlString) else { throw HFHubError.badResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            return (data, status)
        } catch {
            throw HFHubError.network(error.localizedDescription)
        }
    }

    private func error(for status: Int) -> HFHubError {
        if status == 401 || status == 403 { return .gated(repo: "") }
        return .http(status: status)
    }

    // MARK: Pure parsing (directly testable)

    /// Parse `GET /api/models?search=…` output. Entries without an id are skipped.
    public static func parseSearchJSON(_ data: Data) throws -> [HFHubRepo] {
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw HFHubError.badResponse
        }
        return array.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            return HFHubRepo(
                id: id,
                downloads: entry["downloads"] as? Int ?? 0,
                likes: entry["likes"] as? Int ?? 0
            )
        }
    }

    /// Parse `GET /api/models/<repo>/tree/main?recursive=1` output into
    /// variants: weight files only, nested directories grouped by their
    /// parent folder, `-NNNNN-of-MMMMMM` split shards grouped by prefix.
    public static func parseTreeJSON(_ data: Data) throws -> [HFHubVariant] {
        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw HFHubError.badResponse
        }

        var files: [(path: String, size: Int64)] = []
        for entry in entries {
            guard (entry["type"] as? String) == "file" else { continue }
            guard let path = entry["path"] as? String, !path.hasPrefix(".") else { continue }
            let ext = (path as NSString).pathExtension.lowercased()
            guard weightExtensions.contains(ext) else { continue }
            let size: Int64 = {
                if let direct = entry["size"] as? Int { return Int64(direct) }
                if let lfsSize = (entry["lfs"] as? [String: Any])?["size"] as? Int { return Int64(lfsSize) }
                return 0
            }()
            files.append((path, size))
        }

        // Group key → (displayName, memberPaths, totalBytes)
        var groups: [String: (name: String, members: [String], bytes: Int64)] = [:]
        let splitPattern = #"-(\d+)-of-(\d+)\.(gguf|safetensors)$"#
        let splitRegex = try? NSRegularExpression(pattern: splitPattern)

        for file in files {
            let fileName = (file.path as NSString).lastPathComponent
            let parent = (file.path as NSString).deletingLastPathComponent
            let range = NSRange(fileName.startIndex..., in: fileName)

            if let match = splitRegex?.firstMatch(in: fileName, range: range),
               match.numberOfRanges >= 3,
               let totalRange = Range(match.range(at: 2), in: fileName),
               let expected = Int(fileName[totalRange]), expected > 1,
               let fullRange = Range(match.range(at: 0), in: fileName) {
                // Split shards → one variant keyed by directory + prefix.
                let prefix = String(fileName[fileName.startIndex..<fullRange.lowerBound])
                let key = "group|\(parent)|\(prefix)"
                let existing = groups[key]
                groups[key] = (
                    name: prefix,
                    members: (existing?.members ?? []) + [file.path],
                    bytes: (existing?.bytes ?? 0) + file.size
                )
                continue
            }

            if !parent.isEmpty {
                // Nested weight file → variant named after its folder
                // (e.g. "Q4_K_M/model.gguf" → "Q4_K_M").
                let key = "dir|\(parent)"
                let existing = groups[key]
                groups[key] = (
                    name: (parent as NSString).lastPathComponent,
                    members: (existing?.members ?? []) + [file.path],
                    bytes: (existing?.bytes ?? 0) + file.size
                )
                continue
            }

            // Standalone top-level weight file → its own variant.
            groups["file|\(file.path)"] = (name: fileName, members: [file.path], bytes: file.size)
        }

        let variants = groups.values.map { group in
            HFHubVariant(
                path: group.members.count == 1 ? group.members[0] : group.members.joined(separator: ","),
                displayName: group.name,
                quantLabel: HFCacheSource.quantLabelFromFileName(group.name),
                sizeBytes: group.bytes,
                isGroup: group.members.count > 1
            )
        }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }

        return Array(variants.prefix(Self.maxVariants))
    }
}
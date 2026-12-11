import Foundation

/// User-created metadata (favorites, tags) keyed by model record id.
/// Persisted as JSON next to the scan cache.
public struct UserMetadata: Codable, Sendable {

    /// Where this metadata persists. Defaults to the app-support location;
    /// tests inject an explicit URL so they never share global state.
    public var storeURL: URL = UserMetadata.defaultStoreURL

    public var favorites: Set<String> = []
    /// record id → tags
    public var tags: [String: [String]] = [:]

    /// Only the data is persisted; `storeURL` is runtime configuration.
    private enum CodingKeys: String, CodingKey { case favorites, tags }

    public static var defaultStoreURL: URL {
        ModelPaths.appSupport.appendingPathComponent("user-metadata.json")
    }

    public init(storeURL: URL = UserMetadata.defaultStoreURL) {
        self.storeURL = storeURL
    }

    /// Load from an explicit location (used by tests to avoid global state).
    public static func load(from url: URL) -> UserMetadata {
        guard let data = try? Data(contentsOf: url),
              var metadata = try? JSONDecoder().decode(UserMetadata.self, from: data)
        else { return UserMetadata(storeURL: url) }
        metadata.storeURL = url
        return metadata
    }

    public static func load() -> UserMetadata {
        load(from: defaultStoreURL)
    }

    /// Save to an explicit location (used by tests to avoid global state).
    public func save(to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: url)
        }
    }

    public func save() {
        save(to: storeURL)
    }

    // MARK: Favorites

    public mutating func toggleFavorite(_ recordID: String) {
        if favorites.contains(recordID) {
            favorites.remove(recordID)
        } else {
            favorites.insert(recordID)
        }
        save()
    }

    public func isFavorite(_ recordID: String) -> Bool {
        favorites.contains(recordID)
    }

    // MARK: Tags

    public mutating func addTag(_ tag: String, to recordID: String) {
        let cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return }
        var existing = tags[recordID] ?? []
        guard !existing.contains(cleaned) else { return }
        existing.append(cleaned)
        tags[recordID] = existing
        save()
    }

    public mutating func removeTag(_ tag: String, from recordID: String) {
        var existing = tags[recordID] ?? []
        existing.removeAll { $0 == tag }
        if existing.isEmpty {
            tags[recordID] = nil
        } else {
            tags[recordID] = existing
        }
        save()
    }

    public func tags(for recordID: String) -> [String] {
        tags[recordID] ?? []
    }

    /// All distinct tags across records, sorted.
    public var allTags: [String] {
        Array(Set(tags.values.flatMap { $0 })).sorted()
    }

    /// Drop entries for record ids that no longer exist (called after scans).
    public mutating func prune(validIDs: Set<String>) {
        var changed = false
        for id in favorites where !validIDs.contains(id) {
            favorites.remove(id)
            changed = true
        }
        for id in Array(tags.keys) where !validIDs.contains(id) {
            tags[id] = nil
            changed = true
        }
        if changed { save() }
    }
}
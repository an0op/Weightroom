import Foundation

/// Tracks when each model was last observed in use (loaded into memory or
/// held open by a process). Feeds the "last used" analytics and the
/// stale-model detection. Persisted as JSON next to the scan cache.
public struct UsageTracker: Codable, Sendable {

    /// Where this tracker persists; tests inject an explicit URL.
    public var storeURL: URL = UsageTracker.defaultStoreURL

    /// record id → most recent in-use sighting.
    public var lastSeen: [String: Date] = [:]

    private enum CodingKeys: String, CodingKey { case lastSeen }

    public static var defaultStoreURL: URL {
        ModelPaths.appSupport.appendingPathComponent("usage-tracker.json")
    }

    public init(lastSeen: [String: Date] = [:], storeURL: URL = UsageTracker.defaultStoreURL) {
        self.lastSeen = lastSeen
        self.storeURL = storeURL
    }

    public static func load(from url: URL) -> UsageTracker {
        guard let data = try? Data(contentsOf: url),
              var tracker = try? JSONDecoder().decode(UsageTracker.self, from: data)
        else { return UsageTracker(storeURL: url) }
        tracker.storeURL = url
        return tracker
    }

    public static func load() -> UsageTracker {
        load(from: defaultStoreURL)
    }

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

    /// Record that the given records were seen in use right now.
    public mutating func markSeen(_ ids: [String], at date: Date = Date()) {
        for id in ids { lastSeen[id] = date }
        save()
    }

    /// Best estimate of when a model was last used, given the sighting
    /// history, the filesystem access-time hint, and the modify time.
    public func lastUsed(recordID: String, accessHint: Date?, modified: Date?) -> Date? {
        var candidates: [Date] = []
        if let seen = lastSeen[recordID] { candidates.append(seen) }
        if let hint = accessHint { candidates.append(hint) }
        if let modified { candidates.append(modified) }
        return candidates.max()
    }

    /// Days since a model was last used; nil when there is no signal at all.
    public func daysSinceLastUse(recordID: String, accessHint: Date?, modified: Date?,
                                 now: Date = Date()) -> Int? {
        guard let last = lastUsed(recordID: recordID, accessHint: accessHint, modified: modified)
        else { return nil }
        return Int(now.timeIntervalSince(last) / 86_400)
    }

    /// Drop sightings for records that no longer exist.
    public mutating func prune(validIDs: Set<String>) {
        let before = lastSeen.count
        lastSeen = lastSeen.filter { validIDs.contains($0.key) }
        if lastSeen.count != before { save() }
    }
}
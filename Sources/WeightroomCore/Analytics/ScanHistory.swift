import Foundation

/// Append-only history of library scans, used for the storage timeline
/// sparkline on the dashboard. Persisted as JSON next to the scan cache.
public struct ScanHistory: Codable, Sendable {

    public struct Entry: Codable, Sendable {
        public var date: Date
        public var exclusiveBytes: Int64
        public var volumeFreeBytes: Int64?
        public var recordCount: Int

        public init(date: Date, exclusiveBytes: Int64, volumeFreeBytes: Int64?, recordCount: Int) {
            self.date = date
            self.exclusiveBytes = exclusiveBytes
            self.volumeFreeBytes = volumeFreeBytes
            self.recordCount = recordCount
        }
    }

    /// Where this history persists; tests inject an explicit URL.
    public var storeURL: URL = ScanHistory.defaultStoreURL

    public var entries: [Entry] = []

    private enum CodingKeys: String, CodingKey { case entries }

    /// Cap the timeline so the file stays small (about 2 years of daily scans).
    public static let maxEntries = 750

    public static var defaultStoreURL: URL {
        ModelPaths.appSupport.appendingPathComponent("scan-history.json")
    }

    public init(entries: [Entry] = [], storeURL: URL = ScanHistory.defaultStoreURL) {
        self.entries = entries
        self.storeURL = storeURL
    }

    public static func load(from url: URL) -> ScanHistory {
        guard let data = try? Data(contentsOf: url),
              var history = try? JSONDecoder().decode(ScanHistory.self, from: data)
        else { return ScanHistory(storeURL: url) }
        history.storeURL = url
        return history
    }

    public static func load() -> ScanHistory {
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

    /// Append a scan entry, trimming the oldest beyond `maxEntries`, then save.
    public mutating func append(_ entry: Entry) {
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        save()
    }
}
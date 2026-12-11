import Foundation

/// Persists the last scan so the app can show results instantly on launch
/// and refresh in the background. Stored as JSON in Application Support.
public struct ScanCache: Sendable {

    public struct Payload: Codable, Sendable {
        public var version: Int
        public var savedAt: Date
        public var records: [ModelRecord]
        public var volumeFreeBytes: Int64?

        public init(version: Int, savedAt: Date, records: [ModelRecord], volumeFreeBytes: Int64?) {
            self.version = version
            self.savedAt = savedAt
            self.records = records
            self.volumeFreeBytes = volumeFreeBytes
        }
    }

    public static var cacheDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("Weightroom", isDirectory: true)
    }

    public static var cacheFile: URL {
        cacheDirectory.appendingPathComponent("scan-cache.json")
    }

    public static func save(_ payload: Payload) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(payload)
            try data.write(to: cacheFile, options: .atomic)
        } catch {
            // Cache is best-effort; never surface errors from it.
        }
    }

    public static func load() -> Payload? {
        guard let data = FileManager.default.contents(atPath: cacheFile.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Payload.self, from: data)
    }
}
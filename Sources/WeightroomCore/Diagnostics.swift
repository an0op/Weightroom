import Foundation
import os.log

/// One recorded diagnostic event.
public struct DiagnosticEvent: Sendable, Equatable {
    public let date: Date
    public let category: String
    public let message: String
}

/// In-memory ring buffer of recent diagnostic events, mirrored to the
/// unified log (os_log).
///
/// Powers the "Export diagnostics" affordance in the Doctor sheet: users
/// can hand over a readable transcript of scans, removals, downloads and
/// quota alerts without opening Console.app. Removal events are recorded
/// per file because deletion is the safety-critical path — every trashed
/// or deleted path is auditable after the fact.
public final class DiagnosticsLog: @unchecked Sendable {
    public static let shared = DiagnosticsLog()

    private let lock = NSLock()
    private var events: [DiagnosticEvent] = []
    private let capacity: Int
    private let subsystem = "dev.weightroom.app"

    public init(capacity: Int = 500) {
        self.capacity = max(1, capacity)
    }

    /// Record one event. Mirrors to os_log and keeps the last `capacity`
    /// events in memory (oldest dropped first).
    public func record(_ category: String, _ message: String) {
        let event = DiagnosticEvent(date: Date(), category: category, message: message)
        let log = OSLog(subsystem: subsystem, category: category)
        os_log("%{public}@", log: log, message)
        lock.lock()
        events.append(event)
        if events.count > capacity {
            events.removeFirst(events.count - capacity)
        }
        lock.unlock()
    }

    /// Formatted-message convenience: `record("scan", "%d models", 12)`.
    public func record(_ category: String, _ format: String, _ arguments: [CVarArg]) {
        record(category, String(format: format, arguments: arguments))
    }

    /// Most recent events, oldest first.
    public func recent(limit: Int = 200) -> [DiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return Array(events.suffix(max(0, limit)))
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count
    }

    public func clear() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }

    /// Human-readable transcript for support hand-off.
    public func exportText(appName: String = "Weightroom", appVersion: String = "?") -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let snapshot = recent(limit: Int.max)
        var lines: [String] = [
            "\(appName) \(appVersion) — diagnostics export",
            "Generated: \(formatter.string(from: Date()))",
            "Events retained: \(snapshot.count)",
            String(repeating: "-", count: 60),
        ]
        for event in snapshot {
            lines.append("[\(formatter.string(from: event.date))] [\(event.category)] \(event.message)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
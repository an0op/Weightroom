import Foundation

/// Heuristic advice about the model library: duplicates within a family,
/// redundant quants, and long-unused models the user may want to retire.
public enum Recommendations {

    public enum Kind: String, Sendable {
        /// Same family and quant as a newer/larger sibling.
        case duplicate
        /// Not observed in use for a long time.
        case stale
    }

    public struct Item: Sendable, Identifiable {
        public let recordID: String
        public let displayName: String
        public let kind: Kind
        /// Human-readable reason, e.g. "Duplicate of qwen3:27b (same quant)".
        public let reason: String
        public var id: String { recordID + kind.rawValue }

        public init(recordID: String, displayName: String, kind: Kind, reason: String) {
            self.recordID = recordID
            self.displayName = displayName
            self.kind = kind
            self.reason = reason
        }
    }

    /// Analyze the library. Only complete records are considered for
    /// duplicates; stale detection also requires the usage tracker signal.
    public static func analyze(records: [ModelRecord],
                               usage: UsageTracker,
                               staleDays: Int = 90,
                               now: Date = Date()) -> [Item] {
        var items: [Item] = []
        items += duplicates(records: records)
        items += stale(records: records, usage: usage, staleDays: staleDays, now: now)
        return items
    }

    // MARK: Duplicates within a family

    private static func duplicates(records: [ModelRecord]) -> [Item] {
        var items: [Item] = []
        // Group by family + quantization: two complete models in the same
        // bucket with the same quant are true duplicates. Within a bucket,
        // the largest (ties → newest) is the keeper.
        let buckets = Dictionary(grouping: records.filter { $0.status.isComplete }) { record in
            record.familyKey + "|" + (record.quant?.label ?? "")
        }
        for (_, group) in buckets where group.count > 1 {
            let keeper = group.max { lhs, rhs in
                if lhs.totalBytes != rhs.totalBytes { return lhs.totalBytes < rhs.totalBytes }
                return (lhs.modifiedAt ?? .distantPast) < (rhs.modifiedAt ?? .distantPast)
            }!
            for record in group where record.id != keeper.id {
                items.append(Item(
                    recordID: record.id,
                    displayName: record.displayName,
                    kind: .duplicate,
                    reason: "Duplicate of \(keeper.displayName) (same quant)"
                ))
            }
        }
        return items
    }

    // MARK: Stale models

    private static func stale(records: [ModelRecord], usage: UsageTracker,
                              staleDays: Int, now: Date) -> [Item] {
        var items: [Item] = []
        for record in records {
            guard record.status.isComplete, record.totalBytes > 0 else { continue }
            guard let days = usage.daysSinceLastUse(
                recordID: record.id,
                accessHint: record.lastAccessHint,
                modified: record.modifiedAt,
                now: now
            ) else { continue }
            if days >= staleDays {
                items.append(Item(
                    recordID: record.id,
                    displayName: record.displayName,
                    kind: .stale,
                    reason: "Not used for \(days) days"
                ))
            }
        }
        return items
    }
}
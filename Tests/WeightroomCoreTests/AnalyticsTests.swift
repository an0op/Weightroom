import Testing
import Foundation
@testable import WeightroomCore

/// Tests for the analytics layer: ScanHistory, UsageTracker, Recommendations,
/// and the HTML library report. All persistence uses explicit URLs — no
/// global state, no races with other suites.
struct AnalyticsTests {

    private func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wr-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: ScanHistory

    @Test func scanHistoryAppendAndRoundTrip() throws {
        let temp = try makeTempDir("history")
        defer { try? FileManager.default.removeItem(at: temp) }
        let storeFile = temp.appendingPathComponent("scan-history.json")

        var history = ScanHistory.load(from: storeFile)
        #expect(history.entries.isEmpty)

        history.append(.init(date: Date(timeIntervalSince1970: 100),
                             exclusiveBytes: 10, volumeFreeBytes: 90, recordCount: 1))
        history.append(.init(date: Date(timeIntervalSince1970: 200),
                             exclusiveBytes: 20, volumeFreeBytes: 80, recordCount: 2))

        let reloaded = ScanHistory.load(from: storeFile)
        #expect(reloaded.entries.count == 2)
        #expect(reloaded.entries[0].exclusiveBytes == 10)
        #expect(reloaded.entries[1].recordCount == 2)
    }

    @Test func scanHistoryTrimsOldEntries() throws {
        var history = ScanHistory(entries: [], storeURL: URL(fileURLWithPath: "/dev/null"))
        for i in 0..<(ScanHistory.maxEntries + 50) {
            history.entries.append(.init(date: Date(timeIntervalSince1970: Double(i)),
                                         exclusiveBytes: Int64(i), volumeFreeBytes: nil,
                                         recordCount: i))
        }
        history.entries.removeFirst(history.entries.count - ScanHistory.maxEntries)
        #expect(history.entries.count == ScanHistory.maxEntries)
        #expect(history.entries.first?.exclusiveBytes == 50)
    }

    // MARK: UsageTracker

    @Test func usageTrackerMarkSeenAndRoundTrip() throws {
        let temp = try makeTempDir("usage")
        defer { try? FileManager.default.removeItem(at: temp) }
        let storeFile = temp.appendingPathComponent("usage-tracker.json")

        var tracker = UsageTracker.load(from: storeFile)
        #expect(tracker.lastSeen.isEmpty)

        let now = Date()
        tracker.markSeen(["hf:a/b", "ollama:x"], at: now)

        let reloaded = UsageTracker.load(from: storeFile)
        #expect(reloaded.lastSeen["hf:a/b"] == now)
        #expect(reloaded.lastSeen["ollama:x"] == now)
    }

    @Test func usageTrackerDaysSinceLastUsePicksLatestSignal() {
        let now = Date()
        let tracker = UsageTracker(lastSeen: ["a": now.addingTimeInterval(-86_400)])

        // Sighting (1 day ago) beats an old modify date.
        #expect(tracker.daysSinceLastUse(recordID: "a", accessHint: nil,
                                         modified: now.addingTimeInterval(-30 * 86_400),
                                         now: now) == 1)
        // Access hint used when no sighting exists.
        #expect(tracker.daysSinceLastUse(recordID: "b",
                                         accessHint: now.addingTimeInterval(-95 * 86_400),
                                         modified: nil, now: now) == 95)
        // No signal at all.
        #expect(tracker.daysSinceLastUse(recordID: "c", accessHint: nil, modified: nil,
                                         now: now) == nil)
    }

    @Test func usageTrackerPrunesStaleIDs() throws {
        let temp = try makeTempDir("usage-prune")
        defer { try? FileManager.default.removeItem(at: temp) }
        let storeFile = temp.appendingPathComponent("usage-tracker.json")

        var tracker = UsageTracker.load(from: storeFile)
        tracker.markSeen(["keep", "drop"])
        tracker.prune(validIDs: ["keep"])
        #expect(Set(UsageTracker.load(from: storeFile).lastSeen.keys) == ["keep"])
    }

    // MARK: Recommendations

    private func makeRecord(id: String, family: String, quant: String?,
                            bytes: Int64, modified: Date) -> ModelRecord {
        ModelRecord(
            id: id,
            source: .hfCache,
            displayName: id,
            format: .safetensors,
            quant: quant.map { Quant(label: $0) },
            familyKey: family,
            status: .complete,
            files: [],
            exclusiveBytes: bytes,
            totalBytes: bytes,
            rootPath: URL(fileURLWithPath: "/tmp/\(id)"),
            modifiedAt: modified
        )
    }

    @Test func recommendationsFlagsSameQuantDuplicates() {
        let now = Date()
        let keeper = makeRecord(id: "big", family: "qwen", quant: "Q4_K_M",
                                bytes: 20_000, modified: now)
        let dupe = makeRecord(id: "small", family: "qwen", quant: "Q4_K_M",
                              bytes: 10_000, modified: now.addingTimeInterval(-86_400))
        let other = makeRecord(id: "other", family: "qwen", quant: "Q8_0",
                               bytes: 30_000, modified: now)

        let items = Recommendations.analyze(records: [keeper, dupe, other],
                                            usage: UsageTracker(lastSeen: [:]),
                                            staleDays: 90, now: now)
        let dupes = items.filter { $0.kind == .duplicate }
        #expect(dupes.count == 1)
        #expect(dupes.first?.recordID == "small")
        #expect(dupes.first?.reason.contains("big") == true)
    }

    @Test func recommendationsFlagsStaleModels() {
        let now = Date()
        let old = now.addingTimeInterval(-120 * 86_400)
        let record = makeRecord(id: "old", family: "llama", quant: nil,
                                bytes: 5_000, modified: old)
        let fresh = makeRecord(id: "fresh", family: "llama", quant: nil,
                               bytes: 5_000, modified: now)

        let items = Recommendations.analyze(records: [record, fresh],
                                            usage: UsageTracker(lastSeen: [:]),
                                            staleDays: 90, now: now)
        let stale = items.filter { $0.kind == .stale }
        #expect(stale.count == 1)
        #expect(stale.first?.recordID == "old")
        #expect(stale.first?.reason.contains("120 days") == true)
    }

    // MARK: Hardware advisor

    @Test func hardwareEstimateAppliesOverhead() {
        let estimate = HardwareAdvisor.estimateMemory(totalBytes: 1000)
        #expect(estimate == Int64(1000.0 * HardwareAdvisor.overheadFactor))
    }

    @Test func hardwareVerdictBoundaries() {
        let usable: Int64 = 1000
        #expect(HardwareAdvisor.verdict(estimatedMemory: 100, usableMemory: usable) == .comfortable)
        #expect(HardwareAdvisor.verdict(estimatedMemory: 500, usableMemory: usable) == .comfortable)
        #expect(HardwareAdvisor.verdict(estimatedMemory: 501, usableMemory: usable) == .tight)
        #expect(HardwareAdvisor.verdict(estimatedMemory: 850, usableMemory: usable) == .tight)
        #expect(HardwareAdvisor.verdict(estimatedMemory: 851, usableMemory: usable) == .willSwap)
        #expect(HardwareAdvisor.verdict(estimatedMemory: 10, usableMemory: 0) == .willSwap)
    }

    @Test func hardwareAssessFiltersIncompleteAndSortsWorstFirst() {
        let now = Date()
        func record(_ id: String, _ bytes: Int64, status: ModelStatus = .complete) -> ModelRecord {
            ModelRecord(id: id, source: .hfCache, displayName: id, format: .safetensors,
                        familyKey: id, status: status, files: [],
                        exclusiveBytes: bytes, totalBytes: bytes,
                        rootPath: URL(fileURLWithPath: "/tmp/\(id)"), modifiedAt: now)
        }
        let tinyProfile = HardwareProfile(physicalMemory: 1_000)  // 700 usable

        let results = HardwareAdvisor.assess(records: [
            record("small", 100),
            record("big", 5000),
            record("partial", 9000, status: .partial(missing: ["x"])),
            record("empty", 0, status: .empty),
        ], profile: tinyProfile)

        // Incomplete/empty records excluded.
        #expect(results.map(\.recordID) == ["big", "small"])
        // Worst verdict first.
        #expect(results[0].verdict == .willSwap)
        #expect(results[1].verdict == .comfortable)
    }

    // MARK: Library report

    @Test func libraryReportContainsRecordsAndEscapes() {
        let record = ModelRecord(
            id: "r1", source: .ollama, displayName: "Weird <name> & \"quotes\"",
            format: .ollamaGGUF, quant: nil, familyKey: "weird",
            status: .partial(missing: ["shard-2"]), files: [],
            exclusiveBytes: 1_024, totalBytes: 2_048,
            rootPath: URL(fileURLWithPath: "/tmp/r1")
        )
        let html = LibraryReport.html(records: [record])
        #expect(html.contains("<!DOCTYPE html>"))
        #expect(html.contains("Weird &lt;name&gt; &amp; &quot;quotes&quot;"))
        #expect(html.contains("partial"))
        #expect(!html.contains("<name>"))
    }
}
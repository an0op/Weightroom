import Testing
import Foundation
@testable import WeightroomCore

/// Tests for the diagnostics ring buffer and export formatting.
struct DiagnosticsTests {
    @Test func ringBufferDropsOldestBeyondCapacity() {
        let log = DiagnosticsLog(capacity: 3)
        for i in 0..<10 {
            log.record("test", "event \(i)")
        }
        #expect(log.count == 3)
        #expect(log.recent().map(\.message) == ["event 7", "event 8", "event 9"])
    }

    @Test func recentRespectsLimit() {
        let log = DiagnosticsLog(capacity: 100)
        for i in 0..<10 { log.record("test", "e\(i)") }
        #expect(log.recent(limit: 4).count == 4)
        #expect(log.recent(limit: 4).first?.message == "e6")
    }

    @Test func exportTextContainsHeaderAndEvents() {
        let log = DiagnosticsLog(capacity: 10)
        log.record("scan", "hello world")
        let text = log.exportText(appVersion: "9.9.9")
        #expect(text.contains("Weightroom 9.9.9"))
        #expect(text.contains("[scan] hello world"))
        #expect(text.contains("Events retained: 1"))
    }

    @Test func clearEmptiesBuffer() {
        let log = DiagnosticsLog(capacity: 10)
        log.record("test", "x")
        log.clear()
        #expect(log.count == 0)
        #expect(log.recent().isEmpty)
    }

    @Test func formattedRecord() {
        let log = DiagnosticsLog(capacity: 10)
        log.record("scan", "%d models found", [12])
        #expect(log.recent().first?.message == "12 models found")
    }
}
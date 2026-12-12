import Foundation

/// Executes a RemovalPlan off the main actor.
public enum RemovalExecutor {

    public struct Report: Sendable {
        public var deletedPaths: [URL] = []
        public var failed: [(path: URL, reason: String)] = []
        public var bytesFreed: Int64 = 0
    }

    /// Remove everything in the plan. Deepest paths go first so children are
    /// gone before their parent folder. `useTrash` moves items to the Trash
    /// instead of deleting permanently (space is not reclaimed until the
    /// Trash is emptied).
    public static func execute(plan: RemovalPlan, useTrash: Bool = false) async -> Report {
        await Task.detached(priority: .userInitiated) {
            var report = Report()
            // Deepest first; also dedupe.
            let sorted = plan.deletePaths
                .enumerated()
                .sorted { a, b in
                    let da = a.element.path.components(separatedBy: "/").count
                    let db = b.element.path.components(separatedBy: "/").count
                    return da > db
                }
                .map(\.element)

            DiagnosticsLog.shared.record("removal", "Executor starting: \(sorted.count) paths, useTrash=\(useTrash)")
            for url in sorted {
                // Measure BEFORE deletion — stats are gone afterwards.
                var sizeBefore: Int64 = 0
                if let stats = DiskUsage.stats(for: url), stats.isRegularFile {
                    sizeBefore = stats.allocatedSize
                } else {
                    sizeBefore = DiskUsage.directoryAllocatedSize(url)
                }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    report.deletedPaths.append(url) // already gone — count as done
                    continue
                }
                do {
                    if useTrash {
                        var trashed: NSURL?
                        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                    } else {
                        try FileManager.default.removeItem(at: url)
                    }
                    report.deletedPaths.append(url)
                    report.bytesFreed += sizeBefore
                    DiagnosticsLog.shared.record("removal", "\(useTrash ? "Trashed" : "Deleted") \(url.path) (\(SizeFormat.string(sizeBefore)))")
                } catch {
                    report.failed.append((url, error.localizedDescription))
                    DiagnosticsLog.shared.record("removal", "FAILED \(url.path): \(error.localizedDescription)")
                }
            }
            return report
        }.value
    }
}
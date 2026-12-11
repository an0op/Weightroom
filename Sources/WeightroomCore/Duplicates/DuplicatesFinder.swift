import Foundation
import CryptoKit

/// Byte-level duplicate detection across the scanned library.
///
/// Complements the name-based heuristics in `Recommendations`: files are
/// compared by content hash, so renamed copies and duplicated directory
/// trees are found too. Hard links and shared CAS blobs (same inode) are
/// never duplicates — they already share one allocation.
///
/// Pipeline: collect unique physical files → keep those sharing a logical
/// size (content equality requires it) → stream SHA-256 over the survivors
/// → group by digest. The size prefilter means only same-size candidates are
/// ever hashed, which keeps large libraries fast.
public enum DuplicatesFinder {

    /// One physical file inside a duplicate group. Instances are sorted
    /// keeper-first (see `keeperPriority`): managed stores (Ollama, HF cache)
    /// come before user folders, then lexicographic path.
    public struct Instance: Codable, Sendable, Hashable, Identifiable {
        public let path: URL
        /// Id of the record that first referenced this file.
        public let recordID: String
        public let displayName: String
        public let source: SourceKind
        public let logicalBytes: Int64
        public let allocatedBytes: Int64
        public let inodeKey: String?
        public var id: String { path.path }
    }

    /// Files sharing one content hash. `instances.first` is the recommended
    /// keeper; everything after it is reclaimable.
    public struct Group: Codable, Sendable, Hashable, Identifiable {
        public let hash: String
        /// Logical size of every file in the group (equal by construction).
        public let logicalBytes: Int64
        public let instances: [Instance]
        /// Allocated bytes freed if only the keeper is retained.
        public var wastedBytes: Int64 {
            instances.dropFirst().map(\.allocatedBytes).reduce(0, +)
        }
        public var id: String { hash }
    }

    /// Progress: (candidates hashed so far, total candidates).
    public typealias ProgressHandler = @Sendable (Int, Int) -> Void

    /// Chunk size for streaming hashes (8 MB).
    static let hashChunkBytes = 8 * 1024 * 1024

    /// Files smaller than this never compete for duplicate status — tiny
    /// configs and tokenizers would drown out real weight duplicates.
    public static let defaultMinBytes: Int64 = 1024 * 1024

    /// Detects duplicate files across records. Runs off the caller's actor;
    /// honours cancellation between files (returns what was found so far).
    public static func findDuplicates(
        in records: [ModelRecord],
        minBytes: Int64 = defaultMinBytes,
        progress: ProgressHandler? = nil
    ) async -> [Group] {
        let work = Task.detached(priority: .userInitiated) {
            compute(records: records, minBytes: minBytes, progress: progress)
        }
        return await withTaskCancellationHandler {
            defer { work.cancel() }
            return await work.value
        } onCancel: {
            work.cancel()
        }
    }

    // MARK: - Implementation

    static func compute(
        records: [ModelRecord],
        minBytes: Int64,
        progress: ProgressHandler?
    ) -> [Group] {
        // 1. Unique physical files across all records. The same inode can be
        //    referenced by several records (HF CAS blobs, hard links) — that
        //    is one file, not a duplicate of itself.
        var instances: [Instance] = []
        var seenInodes: Set<String> = []
        for record in records {
            for file in record.files {
                let key = file.inodeKey ?? "path:\(file.path.path)"
                guard !seenInodes.contains(key) else { continue }
                seenInodes.insert(key)
                guard file.logicalSize >= minBytes else { continue }
                instances.append(Instance(
                    path: file.path,
                    recordID: record.id,
                    displayName: record.displayName,
                    source: record.source,
                    logicalBytes: file.logicalSize,
                    allocatedBytes: file.allocatedSize,
                    inodeKey: file.inodeKey
                ))
            }
        }

        // 2. Size prefilter: only files sharing a logical size can be equal.
        let bySize = Dictionary(grouping: instances, by: \.logicalBytes)
        var candidates: [Instance] = []
        for (_, sizeGroup) in bySize where sizeGroup.count > 1 {
            candidates.append(contentsOf: sizeGroup)
        }

        // 3. Hash candidates, grouping by digest.
        progress?(0, candidates.count)
        var hashed = 0
        var byHash: [String: [Instance]] = [:]
        for candidate in candidates {
            if Task.isCancelled { break }
            guard let digest = try? sha256Hex(of: candidate.path) else { continue }
            byHash[digest, default: []].append(candidate)
            hashed += 1
            progress?(hashed, candidates.count)
        }

        // 4. Two or more distinct physical copies make a duplicate group.
        let groups = byHash.compactMap { digest, groupInstances -> Group? in
            guard groupInstances.count > 1 else { return nil }
            let sorted = groupInstances.sorted { keeperPriority($0) < keeperPriority($1) }
            return Group(hash: digest, logicalBytes: sorted[0].logicalBytes, instances: sorted)
        }
        return groups.sorted {
            if $0.wastedBytes != $1.wastedBytes { return $0.wastedBytes > $1.wastedBytes }
            return $0.hash < $1.hash
        }
    }

    /// Streaming SHA-256 of a file's full content. Cancellation mid-file
    /// throws so the partial digest is never used.
    static func sha256Hex(of url: URL) throws -> String {
        var hasher = SHA256()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            if Task.isCancelled { throw CancellationError() }
            guard let chunk = try handle.read(upToCount: hashChunkBytes), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Keeper ordering: managed stores first (their copies back running
    /// models), then user folders; among equals, the shallower path wins
    /// (a nested duplicate is a copy of its parent) with the full path as
    /// deterministic tiebreak.
    static func keeperPriority(_ instance: Instance) -> (Int, Int, String) {
        let rank: Int
        switch instance.source {
        case .ollama: rank = 0
        case .hfCache: rank = 1
        case .folder: rank = 2
        }
        return (rank, instance.path.pathComponents.count, instance.path.path)
    }
}

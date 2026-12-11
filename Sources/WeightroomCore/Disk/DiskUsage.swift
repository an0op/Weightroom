import Foundation
import Darwin

/// Disk-space helpers. Always use *allocated* sizes (sparse files and
/// partial downloads can be much smaller on disk than their nominal size).
public enum DiskUsage {

    public struct FileStats: Sendable {
        public var logicalSize: Int64
        public var allocatedSize: Int64
        public var inodeKey: String?
        public var isSymlink: Bool
        public var isRegularFile: Bool
        public var modifiedAt: Date?
        public var accessedAt: Date?
    }

    /// Cheap raw stat: inode identity + timestamps, one syscall.
    public struct StatInfo: Sendable {
        public var inodeKey: String
        public var modifiedAt: Date
        public var accessedAt: Date
    }

    public static func statInfo(for url: URL) -> StatInfo? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return StatInfo(
            inodeKey: "\(st.st_dev):\(st.st_ino)",
            modifiedAt: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)),
            accessedAt: Date(timeIntervalSince1970: TimeInterval(st.st_atimespec.tv_sec))
        )
    }

    /// Stat a single path. Returns nil when the path cannot be read at all.
    public static func stats(for url: URL) -> FileStats? {
        let keys: Set<URLResourceKey> = [
            .fileSizeKey, .totalFileAllocatedSizeKey, .isSymbolicLinkKey, .isRegularFileKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        let raw = statInfo(for: url)
        return FileStats(
            logicalSize: Int64(values.fileSize ?? 0),
            allocatedSize: Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0),
            inodeKey: raw?.inodeKey,
            isSymlink: values.isSymbolicLink ?? false,
            isRegularFile: values.isRegularFile ?? false,
            modifiedAt: raw?.modifiedAt,
            accessedAt: raw?.accessedAt
        )
    }

    /// Total allocated size of regular files inside a directory,
    /// deduplicated by (dev, inode) so hard links are counted once.
    /// Symlinks are skipped (their targets are counted where they live).
    public static func directoryAllocatedSize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        var seenInodes = Set<String>()
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }
            if values.isSymbolicLink == true { continue }
            guard values.isRegularFile == true else { continue }
            let size = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            if let inode = statInfo(for: fileURL)?.inodeKey {
                if seenInodes.contains(inode) { continue }
                seenInodes.insert(inode)
            }
            total += size
        }
        return total
    }

    /// Free space on the volume containing `url`, accounting for purgeable space.
    public static func volumeFreeBytes(for url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
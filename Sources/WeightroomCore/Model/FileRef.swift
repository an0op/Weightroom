import Foundation

/// One file belonging to a model record.
public struct FileRef: Codable, Sendable, Hashable {
    /// Real path on disk (symlinks resolved for HF snapshots).
    public var path: URL
    public var logicalSize: Int64
    /// Space actually occupied on disk (matters for sparse/partial files).
    public var allocatedSize: Int64
    /// "st_dev:st_ino" — used to deduplicate hard links / shared blobs.
    public var inodeKey: String?
    /// Ids of other model records that reference this same file.
    public var sharedWith: [String]

    public init(
        path: URL,
        logicalSize: Int64,
        allocatedSize: Int64,
        inodeKey: String? = nil,
        sharedWith: [String] = []
    ) {
        self.path = path
        self.logicalSize = logicalSize
        self.allocatedSize = allocatedSize
        self.inodeKey = inodeKey
        self.sharedWith = sharedWith
    }
}
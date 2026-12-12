import Foundation

/// A mounted volume Weightroom can ferry models to (SD card, USB SSD, …).
///
/// Value type produced by `ExternalVolumes.scan()`; the pure predicates
/// (`isTransferable(_:)`, `parseMountTable(_:)`) are unit-tested without hardware.
public struct ExternalVolume: Identifiable, Codable, Sendable, Hashable {

    /// Mount point, e.g. `/Volumes/SANDISK`.
    public let url: URL
    /// User-visible volume name (Finder name).
    public let name: String
    public let totalBytes: Int64
    public let freeBytes: Int64
    /// Filesystem name from the mount table: "apfs", "exfat", "msdos", "hfs", …
    public let fileSystem: String
    public let isRemovable: Bool
    public let isReadOnly: Bool

    public var id: String { url.standardizedFileURL.path }

    public var usedBytes: Int64 { Swift.max(0, totalBytes - freeBytes) }
    public var isWritable: Bool { !isReadOnly }

    /// FAT32/FAT16 ("msdos") cannot store files ≥ 4 GiB.
    public var has4GBLimit: Bool { Self.fstypeHas4GBLimit(fileSystem) }

    /// Pure predicate (unit-tested): only the FAT family carries the limit.
    public static func fstypeHas4GBLimit(_ fileSystem: String) -> Bool {
        fileSystem.lowercased() == "msdos"
    }
}

/// Scans mounted volumes for transfer targets.
///
/// External media live under `/Volumes/…`; the boot volume ("/") and the
/// system data volume ("/System/Volumes/Data") are excluded by
/// `isTransferable(_:)`, which is pure and unit-tested.
///
/// Filesystem type comes from parsing the `mount` table — the macOS SDK's
/// Swift import of `statfs`/`statvfs` strips the fstype fields, so the
/// mount table (plain text, no privileges needed) is the reliable source.
public enum ExternalVolumes {

    /// Mounted, writable volumes with real capacity, sorted by name.
    public static func scan() -> [ExternalVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey, .volumeIsRemovableKey, .volumeIsReadOnlyKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return [] }

        let fstypes = fileSystemTypeTable()
        var volumes: [ExternalVolume] = []
        for url in urls {
            if let volume = makeVolume(url: url, fstypes: fstypes) { volumes.append(volume) }
        }
        return filterTransferable(volumes)
    }

    /// Pure filter (unit-tested): external media only, writable, with capacity.
    public static func filterTransferable(_ volumes: [ExternalVolume]) -> [ExternalVolume] {
        volumes.filter { isTransferable($0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Pure predicate (unit-tested):
    /// - mounted under `/Volumes/` (external media; excludes boot "/" and
    ///   "/System/Volumes/Data")
    /// - reports real capacity
    /// - writable (read-only mounts — locked SD adapters, verified DMGs — are out)
    public static func isTransferable(_ volume: ExternalVolume) -> Bool {
        let path = volume.url.standardizedFileURL.path
        guard path.hasPrefix("/Volumes/") else { return false }
        guard volume.totalBytes > 0 else { return false }
        guard !volume.isReadOnly else { return false }
        return true
    }

    /// Builds a volume record from URL resource values + the mount-table fstype.
    static func makeVolume(url: URL, fstypes: [String: String]) -> ExternalVolume? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey, .volumeIsRemovableKey, .volumeIsReadOnlyKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        guard let name = values.volumeName, !name.isEmpty else { return nil }
        return ExternalVolume(
            url: url,
            name: name,
            totalBytes: Int64(values.volumeTotalCapacity ?? 0),
            freeBytes: Int64(values.volumeAvailableCapacity ?? 0),
            fileSystem: fstypes[url.path] ?? "",
            isRemovable: values.volumeIsRemovable ?? false,
            isReadOnly: values.volumeIsReadOnly ?? false
        )
    }

    // MARK: - Mount table

    /// Mount point → filesystem type, from the live `mount` table.
    public static func fileSystemTypeTable() -> [String: String] {
        parseMountTable(runMountCommand())
    }

    /// Pure parser (unit-tested). Lines look like:
    /// `/dev/disk4s1 on /Volumes/SANDISK (exfat, local)`
    /// Spaces in mount points arrive octal-escaped (`\040`).
    public static func parseMountTable(_ output: String) -> [String: String] {
        var table: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = unescapeMountFields(String(rawLine))
            guard let onIndex = line.range(of: " on ") else { continue }
            let tail = line[onIndex.upperBound...]
            guard let parenIndex = tail.firstIndex(of: "(") else { continue }
            let mountPoint = String(tail[..<parenIndex])
                .trimmingCharacters(in: .whitespaces)
            guard !mountPoint.isEmpty else { continue }
            let afterParen = tail[tail.index(after: parenIndex)...]
            guard let closeIndex = afterParen.firstIndex(of: ")") else { continue }
            let fstype = String(afterParen[..<closeIndex])
                .split(whereSeparator: { $0 == "," || $0 == " " })
                .first
                .map(String.init) ?? ""
            table[mountPoint] = fstype
        }
        return table
    }

    /// mount(8) escapes spaces/tabs/newlines in paths as \040/\011/\012.
    static func unescapeMountFields(_ text: String) -> String {
        text.replacingOccurrences(of: "\\040", with: " ")
            .replacingOccurrences(of: "\\011", with: "\t")
            .replacingOccurrences(of: "\\012", with: "\n")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    static func runMountCommand() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/mount")
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
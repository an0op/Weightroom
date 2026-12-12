import Foundation

/// One file's ferry leg: source → destination on the volume.
public struct TransferFileItem: Identifiable, Codable, Sendable, Hashable {
    /// Stable identity: the destination path (unique within a plan).
    public let id: String
    /// The `ModelRecord.id` this file belongs to (uuid string).
    public let recordID: String
    public let source: URL
    public let destination: URL
    public let bytes: Int64
    /// Ollama blob whose filename IS its sha256 → verifiable after copy.
    public let isOllamaBlob: Bool
    public let expectedSHA256: String?
}

/// One model record's contribution to the ferry.
public struct TransferRecordItem: Identifiable, Codable, Sendable, Hashable {
    public let recordID: String
    public let displayName: String
    public let files: [TransferFileItem]

    public var id: String { recordID }
    public var bytes: Int64 { files.map(\.bytes).reduce(0, +) }
}

/// The complete ferry plan: what goes where on which volume.
///
/// Layout mirrors the source stores so the drive is plug-and-play on other
/// Macs: `OLLAMA_MODELS` → `<vol>/Weightroom Ferry/ollama`,
/// `HF_HUB_CACHE` → `<vol>/Weightroom Ferry/hf`.
public struct TransferPlan: Sendable {
    public let volume: ExternalVolume
    /// `<vol>/Weightroom Ferry`
    public let volumeRoot: URL
    /// Per-record breakdown (display order = input order).
    public let records: [TransferRecordItem]
    /// Unique (source, destination) legs the engine actually copies —
    /// files shared between records appear once.
    public let uniqueFiles: [TransferFileItem]
    /// Sum of unique file bytes (shared files counted once).
    public let totalBytes: Int64
    /// README text written to the volume root.
    public let readmeText: String

    /// 8 KiB slack so the README + directory entries never breach free space.
    private static let slackBytes: Int64 = 8_192

    /// Pure gate: does everything fit (with slack)?
    public var fitsOnVolume: Bool { totalBytes + Self.slackBytes <= volume.freeBytes }
    /// How many bytes short of fitting (0 when it fits).
    public var shortfallBytes: Int64 { Swift.max(0, totalBytes + Self.slackBytes - volume.freeBytes) }
}

/// Pure plan builder — no I/O, fully unit-testable.
public enum TransferPlanner {

    /// Folder name created at the volume root.
    public static let rootDirName = "Weightroom Ferry"

    /// Builds a plan for `records` onto `volume`.
    /// Returns nil when no record has transferable files.
    /// `ollamaRoot`/`hfRoot` are injectable for tests (default: real paths).
    public static func plan(records: [ModelRecord],
                            volume: ExternalVolume,
                            ollamaRoot: URL = ModelPaths.ollamaModelsRoot,
                            hfRoot: URL = ModelPaths.hfHubRoot,
                            manifestResolver: ((ModelRecord) -> FileRef?) = resolveManifestFile) -> TransferPlan? {
        let volumeRoot = volume.url.appendingPathComponent(rootDirName, isDirectory: true)
        var recordItems: [TransferRecordItem] = []
        var uniqueFiles: [TransferFileItem] = []
        var seenLegs: Set<String> = []

        for record in records {
            var recordFiles = record.files
            // Ollama records: the manifest file (rootPath) is part of the model —
            // without it the ferried store can't resolve model:tag.
            if record.source == .ollama, let manifest = manifestResolver(record) {
                recordFiles.insert(manifest, at: 0)
            }
            var files: [TransferFileItem] = []
            for file in recordFiles {
                let dest = destinationURL(for: file, record: record,
                                          volumeRoot: volumeRoot,
                                          ollamaRoot: ollamaRoot, hfRoot: hfRoot)
                let name = dest.lastPathComponent
                let digest = expectedDigest(from: name)
                let item = TransferFileItem(
                    id: dest.path,
                    recordID: record.id,
                    source: file.path,
                    destination: dest,
                    bytes: file.logicalSize,
                    isOllamaBlob: digest != nil,
                    expectedSHA256: digest
                )
                files.append(item)
                // Dedupe by (source, destination) leg: the same file shared by
                // several records copies once; different destinations both stay.
                let legKey = "\(file.path.standardizedFileURL.path)|\(dest.path)"
                if !seenLegs.contains(legKey) {
                    seenLegs.insert(legKey)
                    uniqueFiles.append(item)
                }
            }
            guard !files.isEmpty else { continue }
            recordItems.append(TransferRecordItem(recordID: record.id,
                                                  displayName: record.displayName,
                                                  files: files))
        }
        guard !recordItems.isEmpty else { return nil }

        let total = uniqueFiles.map(\.bytes).reduce(0, +)
        return TransferPlan(volume: volume,
                            volumeRoot: volumeRoot,
                            records: recordItems,
                            uniqueFiles: uniqueFiles,
                            totalBytes: total,
                            readmeText: readmeText(volume: volume, records: recordItems))
    }

    /// Pure destination computation.
    ///
    /// - ollama files under `~/.ollama/models` → `<vol>/Weightroom Ferry/ollama/<relative>`
    ///   (manifests/ + blobs/ stay intact → OLLAMA_MODELS-ready)
    /// - HF cache files under the hub root → `<vol>/Weightroom Ferry/hf/<relative>`
    ///   (models--org--repo/ intact → HF_HUB_CACHE-ready)
    /// - everything else (folder models, or stray paths) →
    ///   `<vol>/Weightroom Ferry/models/<name>/<filename>`
    public static func destinationURL(for file: FileRef,
                                      record: ModelRecord,
                                      volumeRoot: URL,
                                      ollamaRoot: URL,
                                      hfRoot: URL) -> URL {
        switch record.source {
        case .ollama:
            if let rel = relativePath(of: file.path, under: ollamaRoot) {
                return volumeRoot
                    .appendingPathComponent("ollama", isDirectory: true)
                    .appendingPathComponent(rel)
            }
        case .hfCache:
            if let rel = relativePath(of: file.path, under: hfRoot) {
                return volumeRoot
                    .appendingPathComponent("hf", isDirectory: true)
                    .appendingPathComponent(rel)
            }
        case .folder:
            break
        }
        return volumeRoot
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(sanitizeComponent(record.displayName))
            .appendingPathComponent(file.path.lastPathComponent)
    }

    /// Path of `url` relative to `root`, or nil when not under it.
    static func relativePath(of url: URL, under root: URL) -> String? {
        let filePath = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath + "/") else { return nil }
        return String(filePath.dropFirst(rootPath.count + 1))
    }

    /// Filesystem-safe single path component for folder names.
    public static func sanitizeComponent(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = name
            .components(separatedBy: allowed.inverted)
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return cleaned.isEmpty ? "model" : cleaned
    }

    /// Extracts the digest from an Ollama blob filename.
    ///
    /// On-disk blobs are named `sha256-<64hex>` (older stores also use bare
    /// `<64hex>`); anything else returns nil (no verification possible).
    public static func expectedDigest(from name: String) -> String? {
        if name.count == 64, name.allSatisfy({ $0.isHexDigit }) { return name }
        if name.hasPrefix("sha256-") {
            let hex = name.dropFirst(7)
            if hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) { return String(hex) }
        }
        return nil
    }

    /// True when the filename carries its own SHA-256 digest.
    public static func isSHA256Name(_ name: String) -> Bool {
        expectedDigest(from: name) != nil
    }

    /// Builds a FileRef for an ollama record's manifest file (record.rootPath).
    /// Returns nil when the manifest is missing or not a regular file —
    /// the ferry then carries blobs only (still restorable, just not
    /// model:tag-resolvable).
    public static func resolveManifestFile(_ record: ModelRecord) -> FileRef? {
        guard record.source == .ollama else { return nil }
        let url = record.rootPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else { return nil }
        return FileRef(path: url, logicalSize: size, allocatedSize: size)
    }

    /// README written to the volume root — tells the next machine how to use it.
    public static func readmeText(volume: ExternalVolume,
                                  records: [TransferRecordItem],
                                  date: Date = Date()) -> String {
        let fs = volume.fileSystem.isEmpty ? "unknown" : volume.fileSystem
        let list = records
            .map { "  - \($0.displayName)  (\(humanBytes($0.bytes)))" }
            .joined(separator: "\n")
        return """
        Weightroom Ferry — model transfer drive
        Created: \(date.formatted(date: .abbreviated, time: .shortened))
        Volume: \(volume.name) (\(fs))

        This drive mirrors the source stores, so it is plug-and-play on
        another Mac. Point your tools at these folders:

          OLLAMA_MODELS   <drive>/\(rootDirName)/ollama
          HF_HUB_CACHE    <drive>/\(rootDirName)/hf
          loose folders   <drive>/\(rootDirName)/models

        Models ferried in this session:
        \(list)

        Generated by Weightroom. Originals on the source machine are untouched.
        """
    }

    /// Human-readable byte size for the README.
    public static func humanBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
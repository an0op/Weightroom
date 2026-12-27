import Foundation

/// User-registered folders to scan for locally stored models.
/// Persisted as JSON in Application Support so added folders survive relaunch.
public struct FolderSourceRegistry: Codable, Sendable {

    public struct Entry: Codable, Sendable, Hashable {
        public var path: URL
        public var addedAt: Date
        public init(path: URL, addedAt: Date = Date()) {
            self.path = path
            self.addedAt = addedAt
        }
    }

    /// Where this registry persists. Defaults to the app-support location;
    /// tests inject an explicit URL so they never share global state.
    public var storeURL: URL = FolderSourceRegistry.defaultStoreURL

    public var entries: [Entry] = []

    /// Only `entries` is persisted; `storeURL` is runtime configuration.
    private enum CodingKeys: String, CodingKey { case entries }

    public static var defaultStoreURL: URL {
        ModelPaths.appSupport.appendingPathComponent("folder-sources.json")
    }

    public init(entries: [Entry] = [], storeURL: URL = FolderSourceRegistry.defaultStoreURL) {
        self.entries = entries
        self.storeURL = storeURL
    }

    /// Load from an explicit location (used by tests to avoid global state).
    public static func load(from url: URL) -> FolderSourceRegistry {
        guard let data = try? Data(contentsOf: url),
              var registry = try? JSONDecoder().decode(FolderSourceRegistry.self, from: data)
        else { return FolderSourceRegistry(storeURL: url) }
        registry.storeURL = url
        return registry
    }

    public static func load() -> FolderSourceRegistry {
        load(from: defaultStoreURL)
    }

    /// Save to an explicit location (used by tests to avoid global state).
    public func save(to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: url)
        }
    }

    public func save() {
        save(to: storeURL)
    }

    public mutating func add(path: URL) {
        let resolved = Self.key(for: path)
        guard !entries.contains(where: { Self.key(for: $0.path) == resolved }) else { return }
        // Store a canonical (trailing-slash-free) URL.
        entries.append(Entry(path: URL(fileURLWithPath: resolved)))
        save()
    }

    public mutating func remove(path: URL) {
        let resolved = Self.key(for: path)
        let before = entries.count
        entries.removeAll { Self.key(for: $0.path) == resolved }
        if entries.count != before { save() }
    }

    /// Canonical comparison key: real path, no trailing slash, no file scheme
    /// quirks. Trailing slashes must not defeat add/remove matching.
    static func key(for url: URL) -> String {
        let resolved = PathResolution.fullyResolved(url)
        return URL(fileURLWithPath: resolved.path).path
    }
}

/// Scans user-chosen folders for model weight files.
///
/// Discovery rules:
/// - `*.gguf` files become one record each (id `file:<path>`); split parts
///   (`-00001-of-00002.gguf`) group into a single record.
/// - `*.strata` files become one record each (id `file:<path>`, format
///   `.unknown`); complete only when the sibling `<name>.done` marker exists.
/// - Classic checkpoints (`*.ckpt`, `*.pth`, `*.pt`, `*.onnx` — the
///   ComfyUI/stable-diffusion ecosystem) become one opaque record each.
/// - A directory containing `*.safetensors` or `*.npz` (with or without
///   `config.json`) becomes one record for the whole directory
///   (id `dir:<path>`), covering both transformers and MLX layouts.
/// - Interrupted downloads (`*.part`, `*.incomplete` of a weight file) become
///   partial records (id `partial:<base-path>`), skipped when the complete
///   base file exists alongside them.
/// - Folders inside the Ollama or HF cache roots are skipped — those sources
///   already account for them, and double-counting would corrupt size stats.
public enum FolderSource {

    /// Maximum directory depth to search below a registered folder.
    static let maxDepth = 6

    /// Weight-file extensions we recognize.
    static let weightExtensions: Set<String> = [
        "gguf", "safetensors", "npz", "strata",
        "ckpt", "pth", "pt", "onnx",
    ]

    /// Extensions that become one record each instead of being claimed
    /// through their containing directory.
    static let standaloneWeightExtensions: Set<String> = [
        "gguf", "strata", "ckpt", "pth", "pt", "onnx",
    ]

    /// Opaque single-file checkpoint formats: no parseable header, no
    /// completion marker — presence means complete.
    static let opaqueCheckpointExtensions: Set<String> = ["ckpt", "pth", "pt", "onnx"]

    /// Filename suffixes marking an interrupted download of a weight file.
    static let partialSuffixes = ["incomplete", "part"]

    public static func scan(folder root: URL) throws -> [ModelRecord] {
        var rootResolved = PathResolution.fullyResolved(root)
        // Normalize for comparison against covered roots.
        rootResolved = URL(fileURLWithPath: rootResolved.path)

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootResolved.path, isDirectory: &isDir), isDir.boolValue else {
            throw FolderError.notADirectory(rootResolved)
        }

        // Refuse to scan inside caches already owned by other sources.
        for covered in [ModelPaths.ollamaModelsRoot, ModelPaths.hfHubRoot] {
            let coveredPath = URL(fileURLWithPath: PathResolution.fullyResolved(covered).path).path
            if rootResolved.path == coveredPath
                || rootResolved.path.hasPrefix(coveredPath + "/") {
                throw FolderError.coveredByOtherSource(rootResolved)
            }
        }

        var records: [ModelRecord] = []

        // The registered folder may itself BE a model directory (shards
        // directly inside, e.g. a plain download folder). Claim it like any
        // nested model directory; its subtree is not walked further, matching
        // how nested model dirs are treated.
        if containsShardWeights(in: rootResolved) {
            if let record = try? directoryRecord(for: rootResolved) {
                records.append(record)
            }
            return records
        }

        // Walk with explicit depth control.
        var frontier: [(url: URL, depth: Int)] = [(rootResolved, 0)]
        var modelDirectories: Set<String> = [] // resolved dirs already claimed as a record
        var claimedFiles: Set<String> = []     // files inside claimed dirs

        while !frontier.isEmpty {
            let (dir, depth) = frontier.removeLast()
            guard let contents = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            var childModelDirs: [URL] = []
            var standaloneWeightFiles: [URL] = [] // gguf + strata
            var partialWeightFiles: [URL] = []    // *.part / *.incomplete of weight files

            for item in contents {
                let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true

                if isDirectory {
                    let resolvedDir = PathResolution.fullyResolved(item)
                    let dirKey = URL(fileURLWithPath: resolvedDir.path).path
                    // Don't re-enter an ancestor already claimed as a model dir.
                    if modelDirectories.contains(where: { dirKey == $0 || dirKey.hasPrefix($0 + "/") }) {
                        continue
                    }
                    if containsShardWeights(in: resolvedDir) {
                        childModelDirs.append(item)
                    } else if depth < maxDepth {
                        frontier.append((item, depth + 1))
                    }
                } else {
                    // Interrupted downloads first: "part"/"incomplete" are not
                    // weight extensions, so they'd be skipped by the guard below.
                    if Self.partialBaseURL(for: item) != nil {
                        partialWeightFiles.append(item)
                        continue
                    }
                    let ext = item.pathExtension.lowercased()
                    guard weightExtensions.contains(ext) else { continue }
                    if standaloneWeightExtensions.contains(ext) {
                        standaloneWeightFiles.append(item)
                    }
                    // safetensors/npz files are only claimed via their directory.
                }
            }

            // Claim weight-bearing directories as whole-model records.
            for modelDir in childModelDirs {
                let resolvedDir = PathResolution.fullyResolved(modelDir)
                let dirKey = URL(fileURLWithPath: resolvedDir.path).path
                modelDirectories.insert(dirKey)
                if let record = try? directoryRecord(for: resolvedDir) {
                    records.append(record)
                }
                // Mark contained files claimed so stray .gguf siblings aren't
                // double-listed.
                if let enumerator = fm.enumerator(
                    at: modelDir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let fileURL as URL in enumerator {
                        claimedFiles.insert(PathResolution.fullyResolved(fileURL).path)
                    }
                }
            }

            // Standalone GGUF files directly in this directory. Split parts
            // (-00001-of-00002.gguf) group into a single record.
            let ggufs = standaloneWeightFiles.filter { $0.pathExtension.lowercased() == "gguf" }
            let (splits, singles) = FolderSource.groupSplitGGUFs(ggufs)
            for (_, group) in splits where group.expected > 1 {
                let parts = group.parts.sorted { $0.lastPathComponent < $1.lastPathComponent }
                guard let record = try? splitGGUFRecord(parts: parts, expected: group.expected)
                else { continue }
                records.append(record)
                for part in parts {
                    claimedFiles.insert(PathResolution.fullyResolved(part).path)
                }
            }
            let effectiveSingles = singles + splits.filter { $0.value.expected == 1 }.flatMap(\.value.parts)
            for gguf in effectiveSingles {
                let resolved = PathResolution.fullyResolved(gguf)
                if claimedFiles.contains(resolved.path) { continue }
                if let record = try? ggufRecord(for: gguf) {
                    records.append(record)
                }
            }

            // Standalone Strata files: opaque single-file models, no header to
            // parse. Each becomes its own record.
            for strata in standaloneWeightFiles where strata.pathExtension.lowercased() == "strata" {
                let resolved = PathResolution.fullyResolved(strata)
                if claimedFiles.contains(resolved.path) { continue }
                if let record = try? strataRecord(for: strata) {
                    records.append(record)
                }
            }

            // Classic checkpoints (.ckpt/.pth/.pt/.onnx): opaque single files.
            for checkpoint in standaloneWeightFiles
                where opaqueCheckpointExtensions.contains(checkpoint.pathExtension.lowercased()) {
                let resolved = PathResolution.fullyResolved(checkpoint)
                if claimedFiles.contains(resolved.path) { continue }
                if let record = try? checkpointRecord(for: checkpoint) {
                    records.append(record)
                }
            }

            // Interrupted downloads. A partial whose complete base file exists
            // is a stale sidecar — the complete record already counts it.
            for partial in partialWeightFiles {
                let resolvedPartial = PathResolution.fullyResolved(partial)
                if claimedFiles.contains(resolvedPartial.path) { continue }
                guard let base = Self.partialBaseURL(for: partial) else { continue }
                if FileManager.default.fileExists(atPath: base.path) { continue }
                if let record = try? partialRecord(for: resolvedPartial, base: base) {
                    records.append(record)
                }
            }
        }

        return records
    }

    // MARK: Split GGUF grouping

    /// Matches `…-00001-of-00002.gguf` split-part suffixes.
    static let splitPattern = try! NSRegularExpression(
        pattern: #"-(\d{5})-of-(\d{5})\.gguf$"#, options: [.caseInsensitive]
    )

    /// Same suffix without the file extension — for display names.
    static let splitBasePattern = try! NSRegularExpression(
        pattern: #"-(\d{5})-of-(\d{5})$"#, options: [.caseInsensitive]
    )

    struct SplitGroup {
        /// Number of parts the naming claims the model has.
        let expected: Int
        /// Part file URLs found on disk.
        var parts: [URL]
    }

    /// Partition GGUF file URLs into split groups (name → parts) and singles.
    /// Pure function — no disk access — so it is directly testable.
    static func groupSplitGGUFs(_ files: [URL]) -> (groups: [String: SplitGroup], singles: [URL]) {
        var groups: [String: SplitGroup] = [:]
        var singles: [URL] = []
        for file in files {
            let name = file.lastPathComponent
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard let match = splitPattern.firstMatch(in: name, range: range),
                  match.numberOfRanges == 3,
                  let totalRange = Range(match.range(at: 2), in: name),
                  let expected = Int(name[totalRange]), expected > 1
            else {
                singles.append(file)
                continue
            }
            let fullRange = Range(match.range(at: 0), in: name)!
            let prefix = String(name[name.startIndex..<fullRange.lowerBound])
            let key = file.deletingLastPathComponent().path + "|" + prefix
            var group = groups[key] ?? SplitGroup(expected: expected, parts: [])
            group.parts.append(file)
            groups[key] = group
        }
        return (groups, singles)
    }

    /// Suffixes of interrupted downloads, e.g. `model.gguf.part`,
    /// `model.safetensors.incomplete`.
    ///
    /// Returns the URL of the base weight file the partial stands for
    /// (same directory, suffix stripped), or nil when the file is not a
    /// partial of a recognized weight type. Pure function — no disk access.
    static func partialBaseURL(for file: URL) -> URL? {
        let name = file.lastPathComponent
        for suffix in partialSuffixes where name.hasSuffix(".\(suffix)") {
            let baseName = String(name.dropLast(suffix.count + 1))
            guard weightExtensions.contains((baseName as NSString).pathExtension.lowercased()) else {
                return nil
            }
            return file.deletingLastPathComponent().appendingPathComponent(baseName)
        }
        return nil
    }

    public enum FolderError: Error, LocalizedError {
        case notADirectory(URL)
        case coveredByOtherSource(URL)

        public var errorDescription: String? {
            switch self {
            case .notADirectory(let url):
                return "\(url.path) is not a folder."
            case .coveredByOtherSource(let url):
                return "\(url.path) is already covered by the Ollama or Hugging Face source."
            }
        }
    }

    // MARK: Detection helpers

    /// True when the directory directly contains safetensors/npz shards
    /// (the signature of a single multi-file model). GGUF-only directories
    /// are NOT claimed — each GGUF becomes its own record.
    static func containsShardWeights(in dir: URL) -> Bool {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return false }
        for item in contents {
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if !isDirectory {
                let ext = item.pathExtension.lowercased()
                if ext == "safetensors" || ext == "npz" { return true }
            }
        }
        return false
    }

    // MARK: Record builders

    static func ggufRecord(for url: URL) throws -> ModelRecord {
        let resolved = PathResolution.fullyResolved(url)
        guard let stats = DiskUsage.stats(for: resolved) else {
            throw FolderError.notADirectory(resolved)
        }
        let fileName = resolved.deletingPathExtension().lastPathComponent
        var header: GGUFHeader?
        if GGUFReader.looksLikeGGUF(at: resolved) {
            header = try? GGUFReader.readHeader(at: resolved)
        } else {
            throw FolderError.notADirectory(resolved) // not really a GGUF
        }

        let quant: Quant?
        if let fileType = header?.fileType, let label = GGUFFileType.quantLabel(for: fileType) {
            quant = Quant(label: label)
        } else {
            quant = nil
        }

        let paramLabel = header?.sizeLabel ?? NameNormalizer.paramLabel(fromName: fileName)

        return ModelRecord(
            id: "file:\(resolved.path)",
            source: .folder,
            displayName: fileName,
            publisher: header?.repoURL.flatMap { URL(string: $0)?.host },
            format: .gguf,
            assetKind: AssetClassifier.classify(.init(
                architecture: header?.architecture,
                fileName: resolved.lastPathComponent,
                pathComponents: AssetClassifier.pathComponents(for: resolved),
                format: .gguf)),
            quant: quant,
            paramCount: header?.tensorParamCount,
            paramLabel: paramLabel,
            architecture: header?.architecture,
            contextLength: header?.contextLength,
            baseModelID: header?.repoURL,
            familyKey: NameNormalizer.familyKey(fromName: header?.name ?? fileName),
            status: .complete,
            files: [fileRef(for: resolved, stats: stats)],
            exclusiveBytes: stats.allocatedSize,
            totalBytes: stats.allocatedSize,
            rootPath: resolved,
            modifiedAt: stats.modifiedAt,
            rawMetadata: header?.allKVs ?? [:]
        )
    }

    /// Record for a `.strata` single-file model (Strata's opaque container
    /// format — no header parsing). Complete when Strata's sibling
    /// `<name>.done` marker exists; partial otherwise.
    static func strataRecord(for url: URL) throws -> ModelRecord {
        let resolved = PathResolution.fullyResolved(url)
        guard let stats = DiskUsage.stats(for: resolved) else {
            throw FolderError.notADirectory(resolved)
        }
        let fileName = resolved.deletingPathExtension().lastPathComponent
        // Strata marks completed downloads with a sibling `<name>.strata.done`.
        let doneMarker = resolved.appendingPathExtension("done")
        let status: ModelStatus = FileManager.default.fileExists(atPath: doneMarker.path)
            ? .complete
            : .partial(missing: ["download not finalized"])

        return ModelRecord(
            id: "file:\(resolved.path)",
            source: .folder,
            displayName: fileName,
            format: .unknown,
            assetKind: .unknown,
            paramLabel: NameNormalizer.paramLabel(fromName: fileName),
            familyKey: NameNormalizer.familyKey(fromName: fileName),
            status: status,
            files: [fileRef(for: resolved, stats: stats)],
            exclusiveBytes: stats.allocatedSize,
            totalBytes: stats.allocatedSize,
            rootPath: resolved,
            modifiedAt: stats.modifiedAt,
            rawMetadata: [:]
        )
    }

    /// Record for classic single-file checkpoints (.ckpt/.pth/.pt/.onnx —
    /// the ComfyUI/stable-diffusion ecosystem). Opaque: no header parsing,
    /// no completion marker convention — presence means complete.
    static func checkpointRecord(for url: URL) throws -> ModelRecord {
        let resolved = PathResolution.fullyResolved(url)
        guard let stats = DiskUsage.stats(for: resolved) else {
            throw FolderError.notADirectory(resolved)
        }
        let fileName = resolved.deletingPathExtension().lastPathComponent

        return ModelRecord(
            id: "file:\(resolved.path)",
            source: .folder,
            displayName: fileName,
            format: .unknown,
            assetKind: AssetClassifier.classify(.init(
                fileName: resolved.lastPathComponent,
                pathComponents: AssetClassifier.pathComponents(for: resolved),
                format: .unknown)),
            paramLabel: NameNormalizer.paramLabel(fromName: fileName),
            familyKey: NameNormalizer.familyKey(fromName: fileName),
            status: .complete,
            files: [fileRef(for: resolved, stats: stats)],
            exclusiveBytes: stats.allocatedSize,
            totalBytes: stats.allocatedSize,
            rootPath: resolved,
            modifiedAt: stats.modifiedAt,
            rawMetadata: [:]
        )
    }

    /// Record for an interrupted download (`*.part` / `*.incomplete`).
    /// Counted so reclaimable bytes never go invisible; always partial.
    static func partialRecord(for partial: URL, base: URL) throws -> ModelRecord {
        guard let stats = DiskUsage.stats(for: partial) else {
            throw FolderError.notADirectory(partial)
        }
        let baseName = base.deletingPathExtension().lastPathComponent
        let format: ModelFormat
        switch base.pathExtension.lowercased() {
        case "gguf": format = .gguf
        case "safetensors": format = .safetensors
        case "npz": format = .mlx
        default: format = .unknown
        }

        return ModelRecord(
            id: "partial:\(base.path)",
            source: .folder,
            displayName: baseName,
            format: format,
            assetKind: AssetClassifier.classify(.init(
                fileName: base.lastPathComponent,
                pathComponents: AssetClassifier.pathComponents(for: partial),
                format: format)),
            paramLabel: NameNormalizer.paramLabel(fromName: baseName),
            familyKey: NameNormalizer.familyKey(fromName: baseName),
            status: .partial(missing: ["download incomplete"]),
            files: [fileRef(for: partial, stats: stats)],
            exclusiveBytes: stats.allocatedSize,
            totalBytes: stats.allocatedSize,
            rootPath: partial.deletingLastPathComponent(),
            modifiedAt: stats.modifiedAt,
            rawMetadata: [:]
        )
    }

    static func directoryRecord(for dir: URL) throws -> ModelRecord {
        let fm = FileManager.default
        let dirName = dir.lastPathComponent

        var weightFiles: [URL] = []
        if let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                let ext = fileURL.pathExtension.lowercased()
                guard weightExtensions.contains(ext) else { continue }
                let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
                )
                guard values?.isRegularFile == true else { continue }
                weightFiles.append(fileURL)
            }
        }
        guard !weightFiles.isEmpty else { throw FolderError.notADirectory(dir) }

        // Determine format: MLX if config.json says so or only .npz files;
        // transformers if .safetensors with typical transformers keys.
        let hasConfigJSON = fm.fileExists(atPath: dir.appendingPathComponent("config.json").path)
        let allNPZ = weightFiles.allSatisfy { $0.pathExtension.lowercased() == "npz" }
        // Safetensors MLX exports (e.g. loop_adapter_mlx.safetensors) carry no
        // transformers config.json; the folder/file name is the tell.
        let mlxNamed = dirName.lowercased().contains("mlx")
            || weightFiles.contains { $0.lastPathComponent.lowercased().contains("mlx") }
        let format: ModelFormat
        if allNPZ || (mlxNamed && !hasConfigJSON) {
            format = .mlx
        } else {
            format = .safetensors
        }

        // Parse the first readable shard for metadata.
        var paramCount: Int64?
        var dominantDType: String?
        var metadata: [String: String] = [:]
        var tensorKeys: [String] = []
        var firstShardError: Error?
        var sawShard = false
        for file in weightFiles where file.pathExtension.lowercased() == "safetensors" {
            sawShard = true
            do {
                let info = try SafetensorsHeader.read(at: file)
                paramCount = info.paramCount
                metadata = info.metadata
                tensorKeys = info.tensorKeys
                dominantDType = info.dtypes.max { $0.value < $1.value }?.key
                firstShardError = nil // a later shard parsed fine
                break
            } catch {
                firstShardError = error
            }
        }

        // config.json metadata (transformers and MLX layouts). Shard
        // metadata wins on key collisions; config fills the gaps.
        if hasConfigJSON,
           let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
           let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let configMeta = object.compactMapValues { $0 as? String }
            for (key, value) in configMeta where metadata[key] == nil {
                metadata[key] = value
            }
        }

        var totalAllocated: Int64 = 0
        var latestModified: Date?
        var files: [FileRef] = []
        for file in weightFiles {
            guard let stats = DiskUsage.stats(for: file) else { continue }
            totalAllocated += stats.allocatedSize
            if let modified = stats.modifiedAt, modified > (latestModified ?? .distantPast) {
                latestModified = modified
            }
            files.append(fileRef(for: file, stats: stats))
        }

        // Status: complete when at least one shard parsed (or MLX npz present).
        let status: ModelStatus
        if format == .mlx || sawShard == false || firstShardError == nil {
            status = .complete
        } else {
            status = .broken(reason: "Weight header unreadable: \(firstShardError?.localizedDescription ?? "unknown")")
        }

        // Quant hint from dtype, folder name, or config.
        let quant = quantHint(
            dominantDType: dominantDType,
            folderName: dirName,
            metadata: metadata,
            format: format
        )

        let paramLabel = metadata["size_label"]
            ?? NameNormalizer.paramLabel(fromName: dirName)

        return ModelRecord(
            id: "dir:\(dir.path)",
            source: .folder,
            displayName: dirName,
            publisher: nil,
            format: format,
            assetKind: AssetClassifier.classify(.init(
                tensorKeys: tensorKeys,
                architecture: metadata["architectures"] ?? metadata["model_type"],
                fileName: dirName,
                pathComponents: AssetClassifier.pathComponents(for: dir),
                format: format)),
            quant: quant,
            paramCount: paramCount,
            paramLabel: paramLabel,
            architecture: metadata["architectures"] ?? metadata["model_type"],
            baseModelID: metadata["_name_or_path"],
            familyKey: NameNormalizer.familyKey(fromName: dirName),
            status: status,
            files: files,
            exclusiveBytes: totalAllocated,
            totalBytes: totalAllocated,
            rootPath: dir,
            modifiedAt: latestModified,
            rawMetadata: metadata
        )
    }

    static func fileRef(for url: URL, stats: DiskUsage.FileStats) -> FileRef {
        FileRef(
            path: url,
            logicalSize: stats.logicalSize,
            allocatedSize: stats.allocatedSize,
            inodeKey: stats.inodeKey
        )
    }

    /// One record covering a set of split GGUF parts (`-00001-of-0000N`).
    /// Complete only when every claimed part is present; otherwise partial
    /// with the missing part numbers listed.
    static func splitGGUFRecord(parts: [URL], expected: Int) throws -> ModelRecord {
        guard let first = parts.first else { throw FolderError.notADirectory(URL(fileURLWithPath: "/")) }
        let resolvedFirst = PathResolution.fullyResolved(first)

        // Display name: file name without the -0000X-of-0000Y suffix.
        let baseName = first.deletingPathExtension().lastPathComponent
        let range = NSRange(baseName.startIndex..<baseName.endIndex, in: baseName)
        let displayName = splitBasePattern.firstMatch(in: baseName, range: range)
            .flatMap { match in
                Range(match.range(at: 0), in: baseName)
                    .map { String(baseName[baseName.startIndex..<$0.lowerBound]) }
            } ?? baseName

        var foundIndices = Set<Int>()
        var totalAllocated: Int64 = 0
        var latestModified: Date?
        var files: [FileRef] = []
        for part in parts {
            guard let stats = DiskUsage.stats(for: part) else { continue }
            totalAllocated += stats.allocatedSize
            if let modified = stats.modifiedAt, modified > (latestModified ?? .distantPast) {
                latestModified = modified
            }
            files.append(fileRef(for: part, stats: stats))
            // Extract the part index from -00003-of-….
            let name = part.lastPathComponent
            let nameRange = NSRange(name.startIndex..<name.endIndex, in: name)
            if let match = splitPattern.firstMatch(in: name, range: nameRange),
               let idxRange = Range(match.range(at: 1), in: name),
               let index = Int(name[idxRange]) {
                foundIndices.insert(index)
            }
        }
        let missing = (1...expected).filter { !foundIndices.contains($0) }.map {
            String(format: "part %05d of %05d", $0, expected)
        }
        let status: ModelStatus = missing.isEmpty ? .complete : .partial(missing: missing)

        // Header metadata from the first parseable part.
        var header: GGUFHeader?
        for part in parts.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let resolved = PathResolution.fullyResolved(part)
            if GGUFReader.looksLikeGGUF(at: resolved),
               let parsed = try? GGUFReader.readHeader(at: resolved) {
                header = parsed
                break
            }
        }

        let quant: Quant?
        if let fileType = header?.fileType, let label = GGUFFileType.quantLabel(for: fileType) {
            quant = Quant(label: label)
        } else {
            quant = nil
        }

        return ModelRecord(
            id: "filegroup:\(displayName)",
            source: .folder,
            displayName: displayName,
            publisher: header?.repoURL.flatMap { URL(string: $0)?.host },
            format: .gguf,
            assetKind: AssetClassifier.classify(.init(
                architecture: header?.architecture,
                fileName: first.lastPathComponent,
                pathComponents: AssetClassifier.pathComponents(for: resolvedFirst),
                format: .gguf)),
            quant: quant,
            paramCount: header?.tensorParamCount,
            paramLabel: header?.sizeLabel ?? NameNormalizer.paramLabel(fromName: displayName),
            architecture: header?.architecture,
            contextLength: header?.contextLength,
            baseModelID: header?.repoURL,
            familyKey: NameNormalizer.familyKey(fromName: header?.name ?? displayName),
            status: status,
            files: files,
            exclusiveBytes: totalAllocated,
            totalBytes: totalAllocated,
            rootPath: resolvedFirst.deletingLastPathComponent(),
            modifiedAt: latestModified,
            rawMetadata: header?.allKVs ?? [:]
        )
    }

    static func quantHint(
        dominantDType: String?,
        folderName: String,
        metadata: [String: String],
        format: ModelFormat
    ) -> Quant? {
        let lowered = folderName.lowercased()
        if lowered.contains("4bit") || lowered.contains("4-bit") || lowered.contains("q4") {
            return Quant(label: "4-bit")
        }
        if lowered.contains("8bit") || lowered.contains("8-bit") {
            return Quant(label: "8-bit")
        }
        guard let dtype = dominantDType else { return nil }
        switch dtype.uppercased() {
        case "BF16": return Quant(label: "BF16")
        case "F16", "HALF": return Quant(label: "F16")
        case "F32", "FLOAT": return Quant(label: "F32")
        case "F8_E4M3", "F8_E5M2": return Quant(label: "FP8")
        default: return Quant(label: dtype)
        }
    }
}
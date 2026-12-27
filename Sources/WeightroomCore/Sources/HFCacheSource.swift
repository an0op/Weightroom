import Foundation

/// Scans a Hugging Face hub cache (~/.cache/huggingface/hub) and produces
/// ModelRecords. One record per repo, except GGUF repos holding several
/// quantization files, which get one record per .gguf file.
///
/// Sizing rules:
/// - Snapshot symlinks are resolved through their full chain. Modern caches
///   (Xet storage) link repo blobs into the shared `hub/blobs/<prefix>/<hash>`
///   store, so the real file may live outside the repo folder.
/// - Sizes use *allocated* bytes, deduplicated by (dev, inode) per repo.
/// - `.incomplete` files count as reclaimable partial downloads.
/// - Blobs shared between repos (same inode) are attributed to every repo that
///   references them in `totalBytes`, but excluded from `exclusiveBytes`.
public struct HFCacheSource {

    public let hubRoot: URL

    public init(hubRoot: URL? = nil) {
        self.hubRoot = hubRoot ?? ModelPaths.hfHubRoot
    }

    public func scan() async throws -> [ModelRecord] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: hubRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var records: [ModelRecord] = []
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = entry.lastPathComponent
            guard name.hasPrefix("models--") else { continue } // skip datasets--/spaces--
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            records.append(contentsOf: scanRepo(entry))
        }

        return Self.applyReferenceCounting(records)
    }

    // MARK: - Reference counting

    /// Marks files shared between records and recomputes exclusiveBytes:
    /// the bytes actually freed if every record were removed.
    static func applyReferenceCounting(_ records: [ModelRecord]) -> [ModelRecord] {
        var owners: [String: [String]] = [:] // inodeKey -> record ids
        for record in records {
            for file in record.files {
                if let key = file.inodeKey {
                    owners[key, default: []].append(record.id)
                }
            }
        }
        var result: [ModelRecord] = []
        result.reserveCapacity(records.count)
        for var record in records {
            var exclusive: Int64 = 0
            var updatedFiles: [FileRef] = []
            updatedFiles.reserveCapacity(record.files.count)
            for file in record.files {
                var shared: [String] = []
                if let key = file.inodeKey, let holder = owners[key] {
                    shared = holder.filter { $0 != record.id }
                }
                updatedFiles.append(FileRef(
                    path: file.path,
                    logicalSize: file.logicalSize,
                    allocatedSize: file.allocatedSize,
                    inodeKey: file.inodeKey,
                    sharedWith: shared
                ))
                if shared.isEmpty { exclusive += file.allocatedSize }
            }
            record.files = updatedFiles
            record.exclusiveBytes = exclusive
            result.append(record)
        }
        return result
    }

    // MARK: - Xet shared store

    public struct XetOrphanReport: Sendable {
        public var fileCount = 0
        public var totalBytes: Int64 = 0
        public var paths: [URL] = []
    }

    /// Files in the shared `hub/blobs/` CAS store that no cached repo references.
    /// These are leftovers from deleted/replaced models — reclaimable.
    public static func xetOrphans(hubRoot: URL, referencedPaths: Set<String>) -> XetOrphanReport {
        let casRoot = hubRoot.appendingPathComponent("blobs", isDirectory: true)
        var report = XetOrphanReport()
        guard let enumerator = FileManager.default.enumerator(
            at: casRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return report }

        let referenced = Set(referencedPaths.map { URL(fileURLWithPath: $0).standardized.path })
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            if name.hasSuffix(".lock") || name.hasSuffix(".refs") { continue }
            let key = URL(fileURLWithPath: url.path).standardized.path
            guard !referenced.contains(key) else { continue }
            report.fileCount += 1
            report.totalBytes += DiskUsage.stats(for: url)?.allocatedSize ?? 0
            report.paths.append(url)
        }
        return report
    }

    // MARK: - Per-repo scan

    struct ResolvedSnapFile {
        let relPath: String      // path inside snapshots/, e.g. "<commit>/model.safetensors"
        let finalPath: URL       // fully resolved real path (symlink chain followed)
        let exists: Bool
    }

    private func scanRepo(_ repoDir: URL) -> [ModelRecord] {
        guard let repoID = repoID(fromFolderName: repoDir.lastPathComponent) else { return [] }

        let refsDir = repoDir.appendingPathComponent("refs", isDirectory: true)
        let blobsDir = repoDir.appendingPathComponent("blobs", isDirectory: true)
        // Resolve symlinks: relative-path arithmetic below compares against
        // enumerator URLs, which are always fully resolved (/private/...).
        let snapshotsDir = PathResolution.fullyResolved(
            repoDir.appendingPathComponent("snapshots", isDirectory: true)
        )

        let revision = readRevision(refsDir: refsDir)

        // --- repo-local regular blobs (real files + *.incomplete; repo-local
        // symlinks point into the shared CAS and are handled via snapshots) ---
        var repoLocalBlobs: [URL] = []
        var incomplete: [String] = []
        if let enumerator = FileManager.default.enumerator(
            at: blobsDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
                guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
                repoLocalBlobs.append(url)
                if url.path.hasSuffix(".incomplete") {
                    incomplete.append(url.lastPathComponent)
                }
            }
        }

        // --- snapshot inventory, symlink chains fully resolved ---
        var snapFiles: [ResolvedSnapFile] = []
        var snapshotDirs: [URL] = []
        if let commits = try? FileManager.default.contentsOfDirectory(
            at: snapshotsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for commit in commits.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard (try? commit.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                snapshotDirs.append(commit)
                guard let enumerator = FileManager.default.enumerator(
                    at: commit,
                    includingPropertiesForKeys: [.isSymbolicLinkKey],
                    options: []
                ) else { continue }
                for case let url as URL in enumerator {
                    let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
                    guard isLink else { continue }
                    // realpath resolves the full link chain (repo blobs ->
                    // shared Xet CAS); falls back to the link path when the
                    // target is missing (dangling), which is what we want.
                    let finalPath = PathResolution.fullyResolved(url)
                    var rel = url.path.dropFirst(snapshotsDir.path.count)
                    if rel.hasPrefix("/") { rel = rel.dropFirst() }
                    snapFiles.append(ResolvedSnapFile(
                        relPath: String(rel),
                        finalPath: finalPath,
                        exists: FileManager.default.fileExists(atPath: finalPath.path)
                    ))
                }
            }
        }

        let liveSnapFiles = snapFiles.filter { $0.exists }
        let dangling = snapFiles.filter { !$0.exists }
        let ggufFiles = liveSnapFiles.filter { $0.relPath.hasSuffix(".gguf") }
        let safetensorsFiles = liveSnapFiles.filter { $0.relPath.hasSuffix(".safetensors") }
        let configSnap = liveSnapFiles.first { ($0.relPath as NSString).lastPathComponent == "config.json" }
        let readmeSnap = liveSnapFiles.first { ($0.relPath as NSString).lastPathComponent == "README.md" }

        // --- config + README frontmatter ---
        let config = configSnap.flatMap { HFConfigParser.parse(configURL: $0.finalPath) }
        let frontmatter = readmeSnap.map { HFConfigParser.parseFrontmatter(readmeURL: $0.finalPath) } ?? [:]

        // --- format ---
        var format: ModelFormat = .unknown
        if !ggufFiles.isEmpty {
            format = .gguf
        } else if !safetensorsFiles.isEmpty {
            let nameSaysMLX = repoID.lowercased().contains("mlx")
            let libSaysMLX = frontmatter["library_name"]?.lowercased() == "mlx"
            if config?.looksLikeMLX == true || nameSaysMLX || libSaysMLX {
                format = .mlx
            } else {
                format = .safetensors
            }
        }

        // --- attribute files (snapshot-resolved + repo-local), deduped by inode ---
        var attributedFiles: [FileRef] = []
        var attributedInodes = Set<String>()
        var attributedBytes: Int64 = 0
        var maxAccess: Date?

        func attribute(_ url: URL) {
            guard let stats = DiskUsage.stats(for: url) else { return }
            if let inode = stats.inodeKey {
                if attributedInodes.contains(inode) { return }
                attributedInodes.insert(inode)
            }
            attributedFiles.append(FileRef(
                path: url,
                logicalSize: stats.logicalSize,
                allocatedSize: stats.allocatedSize,
                inodeKey: stats.inodeKey
            ))
            attributedBytes += stats.allocatedSize
            if let at = stats.accessedAt, at > (maxAccess ?? .distantPast) { maxAccess = at }
        }

        for file in liveSnapFiles { attribute(file.finalPath) }
        for url in repoLocalBlobs { attribute(url) }

        // --- status ---
        var missing = incomplete
        missing.append(contentsOf: dangling.map { ($0.relPath as NSString).lastPathComponent })
        missing.append(contentsOf: missingIndexShards(snapFiles: liveSnapFiles))
        missing.append(contentsOf: missingGGUFParts(ggufFiles: ggufFiles))
        missing = Array(Set(missing)).sorted()

        let status: ModelStatus
        if !missing.isEmpty {
            status = .partial(missing: missing)
        } else if ggufFiles.isEmpty && safetensorsFiles.isEmpty && attributedBytes < 1_000_000 {
            status = .empty
        } else {
            status = .complete
        }

        // --- quantization ---
        var quant: Quant?
        switch format {
        case .mlx:
            if let mode = config?.quantMode, !mode.isEmpty {
                quant = Quant(label: mode, bits: config?.quantBits)
            } else if let bits = config?.quantBits {
                if let group = config?.quantGroupSize {
                    quant = Quant(label: "\(Int(bits))-bit (g\(group))", bits: bits)
                } else {
                    quant = Quant(label: "\(Int(bits))-bit", bits: bits)
                }
            }
        case .safetensors:
            if let dtype = config?.torchDtype, !dtype.isEmpty {
                quant = Quant(label: dtype.uppercased())
            }
        default:
            break
        }

        // --- param count (sum across safetensors shards) ---
        var paramCount: Int64?
        var firstShardTensorKeys: [String] = []
        if !safetensorsFiles.isEmpty {
            var sum: Int64 = 0
            var anyParsed = false
            for file in safetensorsFiles {
                if let header = try? SafetensorsHeader.read(at: file.finalPath), let count = header.paramCount {
                    sum += count
                    anyParsed = true
                    if firstShardTensorKeys.isEmpty { firstShardTensorKeys = header.tensorKeys }
                }
            }
            if anyParsed && sum > 0 { paramCount = sum }
        }

        let architecture = config?.modelType ?? config?.architectures.first
        let contextLength = config?.maxPositionEmbeddings
        let baseModelID = frontmatter["base_model"]
        let familyKey = NameNormalizer.familyKey(fromName: repoID.split(separator: "/").last.map(String.init) ?? repoID)
        let modifiedAt = DiskUsage.statInfo(for: repoDir)?.modifiedAt

        var raw: [String: String] = config?.raw ?? [:]
        for key in ["base_model", "library_name", "license", "pipeline_tag"] {
            if let value = frontmatter[key] { raw["hf.\(key)"] = value }
        }
        if !snapshotDirs.isEmpty { raw["snapshots"] = String(snapshotDirs.count) }
        raw["repo_bytes"] = String(attributedBytes)

        let rootPath = snapshotDirs.first ?? repoDir
        let publisher = repoID.split(separator: "/").first.map(String.init)

        // --- record assembly ---
        if format == .gguf && ggufFiles.count > 1 {
            // Split parts (-0000k-of-0000N) form one model; standalone
            // quantization files each get their own record.
            let (groups, standalone) = Self.groupSplitSnapFiles(ggufFiles)
            var records: [ModelRecord] = []

            for (_, group) in groups.sorted(by: { $0.key < $1.key }) where group.expected > 1 {
                let parts = group.parts.sorted {
                    ($0.relPath as NSString).lastPathComponent < ($1.relPath as NSString).lastPathComponent
                }
                let first = parts[0]
                let firstFileName = (first.relPath as NSString).lastPathComponent
                let baseName = Self.stripSplitSuffix(firstFileName) ?? firstFileName

                var fileRefs: [FileRef] = []
                var bytes: Int64 = 0
                var lastAccess: Date?
                var header: GGUFHeader?
                for part in parts {
                    if let stats = DiskUsage.stats(for: part.finalPath) {
                        fileRefs.append(FileRef(path: part.finalPath, logicalSize: stats.logicalSize, allocatedSize: stats.allocatedSize, inodeKey: stats.inodeKey))
                        bytes += stats.allocatedSize
                        if let at = stats.accessedAt, at > (lastAccess ?? .distantPast) { lastAccess = at }
                    }
                    if header == nil,
                       GGUFReader.looksLikeGGUF(at: part.finalPath),
                       let parsed = try? GGUFReader.readHeader(at: part.finalPath) {
                        header = parsed
                    }
                }
                // GGUF architecture dimensions ride along in the record so
                // parameter advice can read them; existing keys win.
                var groupRaw = raw
                if let header {
                    for (key, value) in header.allKVs where groupRaw[key] == nil {
                        groupRaw[key] = value
                    }
                }
                let groupQuant: Quant?
                if let h = header, let ft = h.fileType, let label = GGUFFileType.quantLabel(for: ft) {
                    groupQuant = Quant(label: label)
                } else if let fromName = Self.quantLabelFromFileName(baseName) {
                    groupQuant = Quant(label: fromName)
                } else {
                    groupQuant = nil
                }
                records.append(ModelRecord(
                    id: "hf:\(repoID)#\(baseName)",
                    source: .hfCache,
                    displayName: baseName,
                    publisher: publisher,
                    format: .gguf,
                    assetKind: AssetClassifier.classify(.init(
                        architecture: header?.architecture,
                        fileName: firstFileName,
                        pathComponents: AssetClassifier.pathComponents(for: first.finalPath),
                        format: .gguf)),
                    quant: groupQuant,
                    paramCount: header?.tensorParamCount,
                    paramLabel: header?.sizeLabel ?? NameNormalizer.paramLabel(fromName: baseName),
                    architecture: header?.architecture ?? architecture,
                    contextLength: header?.contextLength ?? contextLength,
                    baseModelID: baseModelID,
                    familyKey: familyKey,
                    status: status,
                    files: fileRefs,
                    exclusiveBytes: bytes,
                    totalBytes: bytes,
                    rootPath: first.finalPath,
                    revision: revision,
                    modifiedAt: modifiedAt,
                    lastAccessHint: lastAccess ?? maxAccess,
                    rawMetadata: groupRaw
                ))
            }

            // One record per standalone quantization file.
            records.append(contentsOf: standalone.map { file in
                let fileName = (file.relPath as NSString).lastPathComponent
                let stats = DiskUsage.stats(for: file.finalPath)
                let header = try? GGUFReader.readHeader(at: file.finalPath)
                // GGUF architecture dimensions ride along in the record so
                // parameter advice can read them; existing keys win.
                var fileRaw = raw
                if let header {
                    for (key, value) in header.allKVs where fileRaw[key] == nil {
                        fileRaw[key] = value
                    }
                }
                let fileQuant: Quant?
                if let h = header, let ft = h.fileType, let label = GGUFFileType.quantLabel(for: ft) {
                    fileQuant = Quant(label: label)
                } else if let quantFromName = Self.quantLabelFromFileName(fileName) {
                    fileQuant = Quant(label: quantFromName)
                } else {
                    fileQuant = nil
                }
                let fileRef = stats.map {
                    FileRef(path: file.finalPath, logicalSize: $0.logicalSize, allocatedSize: $0.allocatedSize, inodeKey: $0.inodeKey)
                }
                let bytes = stats?.allocatedSize ?? 0
                return ModelRecord(
                    id: "hf:\(repoID)#\(fileName)",
                    source: .hfCache,
                    displayName: fileName,
                    publisher: publisher,
                    format: .gguf,
                    assetKind: AssetClassifier.classify(.init(
                        architecture: header?.architecture,
                        fileName: fileName,
                        pathComponents: AssetClassifier.pathComponents(for: file.finalPath),
                        format: .gguf)),
                    quant: fileQuant,
                    paramCount: header?.tensorParamCount,
                    paramLabel: header?.sizeLabel ?? NameNormalizer.paramLabel(fromName: fileName),
                    architecture: header?.architecture ?? architecture,
                    contextLength: header?.contextLength ?? contextLength,
                    baseModelID: baseModelID,
                    familyKey: familyKey,
                    status: status,
                    files: fileRef.map { [$0] } ?? [],
                    exclusiveBytes: bytes,
                    totalBytes: bytes,
                    rootPath: file.finalPath,
                    revision: revision,
                    modifiedAt: modifiedAt,
                    lastAccessHint: stats?.accessedAt ?? maxAccess,
                    rawMetadata: fileRaw
                )
            })
            return records
        }

        // Single-GGUF repos: header dimensions ride along too.
        var repoRaw = raw
        if let only = ggufFiles.first,
           let header = try? GGUFReader.readHeader(at: only.finalPath) {
            for (key, value) in header.allKVs where repoRaw[key] == nil {
                repoRaw[key] = value
            }
        }

        // Repo-level record.
        return [ModelRecord(
            id: "hf:\(repoID)",
            source: .hfCache,
            displayName: repoID,
            publisher: publisher,
            format: format,
            assetKind: AssetClassifier.classify(.init(
                tensorKeys: firstShardTensorKeys,
                architecture: architecture,
                fileName: repoID,
                pathComponents: AssetClassifier.pathComponents(for: rootPath),
                format: format)),
            quant: quant,
            paramCount: paramCount,
            paramLabel: NameNormalizer.paramLabel(fromName: repoID),
            architecture: architecture,
            contextLength: contextLength,
            baseModelID: baseModelID,
            familyKey: familyKey,
            status: status,
            files: attributedFiles,
            exclusiveBytes: attributedBytes,
            totalBytes: attributedBytes,
            rootPath: rootPath,
            revision: revision,
            modifiedAt: modifiedAt,
            lastAccessHint: maxAccess,
            rawMetadata: repoRaw
        )]
    }

    // MARK: - Helpers

    /// "models--org--name" -> "org/name" (split on the first "--" only).
    func repoID(fromFolderName folder: String) -> String? {
        guard folder.hasPrefix("models--") else { return nil }
        let stripped = String(folder.dropFirst("models--".count))
        guard let separator = stripped.range(of: "--") else { return nil }
        let org = String(stripped[..<separator.lowerBound])
        let name = String(stripped[separator.upperBound...])
        guard !org.isEmpty, !name.isEmpty else { return nil }
        return "\(org)/\(name)"
    }

    private func readRevision(refsDir: URL) -> String? {
        let mainFile = refsDir.appendingPathComponent("main")
        if let data = FileManager.default.contents(atPath: mainFile.path),
           let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        if let refs = try? FileManager.default.contentsOfDirectory(at: refsDir, includingPropertiesForKeys: nil),
           let first = refs.first,
           let text = try? String(contentsOf: first, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Check every shard listed in *.safetensors.index.json weight_map exists.
    private func missingIndexShards(snapFiles: [ResolvedSnapFile]) -> [String] {
        guard let indexFile = snapFiles.first(where: { ($0.relPath as NSString).lastPathComponent.hasSuffix(".safetensors.index.json") }),
              let data = FileManager.default.contents(atPath: indexFile.finalPath.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let weightMap = object["weight_map"] as? [String: String]
        else { return [] }

        let present = Set(snapFiles.map { ($0.relPath as NSString).lastPathComponent })
        var missing: [String] = []
        for (_, shard) in weightMap where !present.contains(shard) {
            missing.append(shard)
        }
        return Array(Set(missing)).sorted()
    }

    /// Check multi-part GGUF downloads (-0000k-of-0000N.gguf) are complete.
    private func missingGGUFParts(ggufFiles: [ResolvedSnapFile]) -> [String] {
        var groups: [String: (total: Int, indices: Set<Int>)] = [:]
        let pattern = #"-(\d+)-of-(\d+)\.gguf$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for file in ggufFiles {
            let name = (file.relPath as NSString).lastPathComponent
            guard let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                  match.numberOfRanges >= 3,
                  let indexRange = Range(match.range(at: 1), in: name),
                  let totalRange = Range(match.range(at: 2), in: name),
                  let index = Int(name[indexRange]),
                  let total = Int(name[totalRange])
            else { continue }
            let prefix = String(name.dropLast(match.range.length))
            var group = groups[prefix] ?? (total: total, indices: Set<Int>())
            group.indices.insert(index)
            groups[prefix] = group
        }

        var missing: [String] = []
        for (prefix, group) in groups {
            for index in 1...group.total where !group.indices.contains(index) {
                missing.append("\(prefix)-\(String(format: "%05d", index))-of-\(String(format: "%05d", group.total)).gguf")
            }
        }
        return missing.sorted()
    }

    struct SnapSplitGroup {
        /// Number of parts the naming claims the model has.
        let expected: Int
        /// Snapshot part files found in the cache.
        var parts: [ResolvedSnapFile]
    }

    /// Partition snapshot GGUF files into `-0000k-of-0000N` split groups and
    /// standalone quantization files. Pure function — no disk access — so it
    /// is directly testable.
    static func groupSplitSnapFiles(_ files: [ResolvedSnapFile]) -> (groups: [String: SnapSplitGroup], singles: [ResolvedSnapFile]) {
        var groups: [String: SnapSplitGroup] = [:]
        var singles: [ResolvedSnapFile] = []
        let pattern = #"-(\d+)-of-(\d+)\.gguf$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return ([:], files)
        }
        for file in files {
            let name = (file.relPath as NSString).lastPathComponent
            let range = NSRange(name.startIndex..., in: name)
            guard let match = regex.firstMatch(in: name, range: range),
                  match.numberOfRanges >= 3,
                  let totalRange = Range(match.range(at: 2), in: name),
                  let expected = Int(name[totalRange]), expected > 1,
                  let fullRange = Range(match.range(at: 0), in: name)
            else {
                singles.append(file)
                continue
            }
            let prefix = String(name[name.startIndex..<fullRange.lowerBound])
            let dirPrefix = (file.relPath as NSString).deletingLastPathComponent
            let key = dirPrefix + "|" + prefix
            var group = groups[key] ?? SnapSplitGroup(expected: expected, parts: [])
            group.parts.append(file)
            groups[key] = group
        }
        return (groups, singles)
    }

    /// "model-00001-of-00002.gguf" → "model"; nil when the suffix is absent.
    static func stripSplitSuffix(_ name: String) -> String? {
        let pattern = #"-(\d+)-of-(\d+)\.gguf$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(name.startIndex..., in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let fullRange = Range(match.range(at: 0), in: name)
        else { return nil }
        return String(name[name.startIndex..<fullRange.lowerBound])
    }

    /// Quantization label parsed from a GGUF filename, e.g. "…-Q4_K_M.gguf".
    static func quantLabelFromFileName(_ name: String) -> String? {
        let pattern = #"(IQ\d+_\w+|Q\d+_K_[MSL]|Q\d+_\w+|BF16|F16|F32|NVFP4)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(name.startIndex..., in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let captured = Range(match.range, in: name)
        else { return nil }
        return String(name[captured]).uppercased()
    }
}
import Foundation

/// Scans an Ollama models root (~/.ollama/models or $OLLAMA_MODELS)
/// and produces one ModelRecord per manifest (model:tag).
public struct OllamaSource {

    public let modelsRoot: URL

    public init(modelsRoot: URL? = nil) {
        self.modelsRoot = modelsRoot ?? ModelPaths.ollamaModelsRoot
    }

    public func scan() async throws -> [ModelRecord] {
        let manifestsRoot = modelsRoot.appendingPathComponent("manifests", isDirectory: true)
        guard FileManager.default.fileExists(atPath: manifestsRoot.path) else { return [] }

        let parsed = collectManifests(manifestsRoot: manifestsRoot)
        guard !parsed.isEmpty else { return [] }

        // Reference counting across all manifests: digest -> record ids.
        // Shared blobs (two tags pointing at the same layers) must not be
        // counted as exclusive to either model.
        var refs: [String: [String]] = [:]
        for item in parsed {
            let id = "ollama:" + item.modelID
            refs[item.manifest.config.digest, default: []].append(id)
            for layer in item.manifest.layers {
                refs[layer.digest, default: []].append(id)
            }
        }

        var configCache: [String: OllamaModelConfig] = [:]
        var records: [ModelRecord] = []

        for item in parsed {
            let recordID = "ollama:" + item.modelID
            let manifest = item.manifest

            let config: OllamaModelConfig
            if let cached = configCache[manifest.config.digest] {
                config = cached
            } else if let blobURL = OllamaManifestParser.blobURL(modelsRoot: modelsRoot, digest: manifest.config.digest),
                      let data = FileManager.default.contents(atPath: blobURL.path) {
                config = OllamaManifestParser.parseConfig(data: data)
                configCache[manifest.config.digest] = config
            } else {
                config = OllamaModelConfig()
            }

            let format = OllamaManifestParser.detectFormat(layers: manifest.layers, configFormat: config.modelFormat)

            // Gather blobs, track missing ones, dedupe by inode, reference-count.
            var fileRefs: [FileRef] = []
            var missingDigests: [String] = []
            var seenInodes = Set<String>()
            var totalBytes: Int64 = 0
            var exclusiveBytes: Int64 = 0
            var maxAccess: Date?
            var ggufHeader: GGUFHeader?

            func addBlob(digest: String) {
                guard let blobURL = OllamaManifestParser.blobURL(modelsRoot: modelsRoot, digest: digest) else {
                    missingDigests.append(digest)
                    return
                }
                guard let stats = DiskUsage.stats(for: blobURL) else {
                    missingDigests.append(digest)
                    return
                }
                let shared = (refs[digest] ?? []).filter { $0 != recordID }
                fileRefs.append(FileRef(
                    path: blobURL,
                    logicalSize: stats.logicalSize,
                    allocatedSize: stats.allocatedSize,
                    inodeKey: stats.inodeKey,
                    sharedWith: shared
                ))
                if let inode = stats.inodeKey {
                    if seenInodes.contains(inode) { return }
                    seenInodes.insert(inode)
                }
                totalBytes += stats.allocatedSize
                if shared.isEmpty { exclusiveBytes += stats.allocatedSize }
                if let at = stats.accessedAt, at > (maxAccess ?? .distantPast) { maxAccess = at }
            }

            addBlob(digest: manifest.config.digest)
            for layer in manifest.layers {
                addBlob(digest: layer.digest)
                if ggufHeader == nil, layer.mediaType == OllamaManifestParser.modelLayerType,
                   let blobURL = OllamaManifestParser.blobURL(modelsRoot: modelsRoot, digest: layer.digest) {
                    ggufHeader = try? GGUFReader.readHeader(at: blobURL)
                }
            }

            // Quantization: prefer ollama config file_type, then GGUF header.
            var quant: Quant?
            if let ft = config.fileType, !ft.isEmpty {
                quant = Quant(label: ft)
            } else if let header = ggufHeader, let fileType = header.fileType,
                      let label = GGUFFileType.quantLabel(for: fileType) {
                quant = Quant(label: label)
            }

            let configArch = config.architecture.flatMap { $0.isEmpty ? nil : $0 }
            let architecture = ggufHeader?.architecture ?? configArch

            let status: ModelStatus
            if missingDigests.isEmpty {
                status = .complete
            } else {
                let preview = missingDigests.prefix(2).map { String($0.suffix(12)) }.joined(separator: ", ")
                status = .broken(reason: "missing blob(s): \(preview)\(missingDigests.count > 2 ? " +\(missingDigests.count - 2)" : "")")
            }

            var raw = config.raw
            if !config.capabilities.isEmpty { raw["capabilities"] = config.capabilities.joined(separator: ", ") }
            if !config.families.isEmpty { raw["families"] = config.families.joined(separator: ", ") }
            raw["layers"] = String(manifest.layers.count)
            // GGUF architecture dimensions (block counts, head dims, …) ride
            // along in the record so parameter advice can read them;
            // ollama config keys win on collisions.
            if let header = ggufHeader {
                for (key, value) in header.allKVs where raw[key] == nil {
                    raw[key] = value
                }
            }

            records.append(ModelRecord(
                id: recordID,
                source: .ollama,
                displayName: item.modelID,
                publisher: item.namespace == "library" ? nil : item.namespace,
                format: format,
                assetKind: AssetClassifier.classify(.init(
                    architecture: architecture,
                    fileName: item.modelID,
                    ollamaCapabilities: config.capabilities,
                    ollamaFamilies: config.families,
                    format: format)),
                quant: quant,
                paramCount: ggufHeader?.tensorParamCount,
                paramLabel: ggufHeader?.sizeLabel ?? NameNormalizer.paramLabel(fromName: "\(item.name)-\(item.tag)"),
                architecture: architecture,
                contextLength: ggufHeader?.contextLength,
                baseModelID: nil,
                familyKey: NameNormalizer.familyKey(fromName: "\(item.name)-\(item.tag)"),
                status: status,
                files: fileRefs,
                exclusiveBytes: exclusiveBytes,
                totalBytes: totalBytes,
                rootPath: item.url,
                revision: manifest.config.digest,
                modifiedAt: DiskUsage.statInfo(for: item.url)?.modifiedAt,
                lastAccessHint: maxAccess,
                rawMetadata: raw
            ))
        }

        return records
    }

    // MARK: - Manifest collection

    struct ParsedManifest {
        let url: URL
        let modelID: String
        let namespace: String
        let name: String
        let tag: String
        let manifest: OllamaManifest
    }

    private func collectManifests(manifestsRoot: URL) -> [ParsedManifest] {
        var result: [ParsedManifest] = []
        // Resolve symlinks first: enumerator URLs come back fully resolved
        // (e.g. /private/var/... for /var/...), so prefix-stripping only works
        // against the fully resolved root. (URL.resolvingSymlinksInPath does
        // not resolve leading symlinked components on current macOS.)
        let root = PathResolution.fullyResolved(manifestsRoot)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            var relative = url.path.dropFirst(root.path.count)
            if relative.hasPrefix("/") { relative = relative.dropFirst() }
            let parts = String(relative).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            // Expected layout: <host>/<namespace>/<name>/<tag>; tolerate <ns>/<name>/<tag>.
            let host: String
            let namespace: String
            let name: String
            let tag: String
            if parts.count >= 4 {
                host = parts[0]; namespace = parts[1]; name = parts[2]; tag = parts[3]
            } else if parts.count == 3 {
                host = ""; namespace = parts[0]; name = parts[1]; tag = parts[2]
            } else {
                continue
            }
            guard let manifest = OllamaManifestParser.parseManifest(at: url) else { continue }
            let modelID = (namespace == "library" || namespace == host)
                ? "\(name):\(tag)"
                : "\(namespace)/\(name):\(tag)"
            result.append(ParsedManifest(url: url, modelID: modelID, namespace: namespace, name: name, tag: tag, manifest: manifest))
        }
        return result
    }
}
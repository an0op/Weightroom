import Foundation
import WeightroomCore

@main
struct WR {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            usage()
            return
        }
        switch command {
        case "version":
            print(WeightroomCore.version)
        case "scan":
            await runScan(json: args.contains("--json"))
        case "duplicates":
            await runDuplicates(json: args.contains("--json"))
        case "gguf":
            readGGUF(args: args)
        case "repo":
            await readRepo(args: args)
        case "folder":
            await scanFolder(args: args)
        case "folders":
            await manageFolders(args: Array(args.dropFirst()))
        case "volumes":
            runVolumes(json: args.contains("--json"))
        case "ferry":
            await runFerry(Array(args.dropFirst()))
        default:
            FileHandle.standardError.write("wr: unknown command '\(command)'\n".data(using: .utf8)!)
            usage()
            exit(2)
        }
    }

    static func usage() {
        print("""
        wr — Weightroom CLI (development harness)

        Usage:
          wr scan [--json]         Scan model sources and print inventory
          wr duplicates [--json]   Find byte-identical files across sources
          wr gguf <path>           Parse and print a GGUF header
          wr repo <path>           Scan a single HF cache repo folder
          wr folder <path>         Scan a local folder for models
          wr folders               List registered folder sources
          wr folders add <path>    Register a folder source
          wr folders remove <path> Unregister a folder source
          wr volumes [--json]      List transferable external volumes
          wr ferry [names]         Ferry models to an external volume
                                   (--to <mount|name>, --json)
          wr version               Print version
        """)
    }

    // MARK: - scan

    /// Scans every source. Shared by `scan` and `duplicates`.
    static func scanAll() async -> (records: [ModelRecord], xetOrphans: HFCacheSource.XetOrphanReport?) {
        let ollama = OllamaSource()
        let hf = HFCacheSource()
        async let ollamaTask = ollama.scan()
        async let hfTask = hf.scan()

        var records: [ModelRecord] = []
        var xetOrphans: HFCacheSource.XetOrphanReport?
        do {
            records += try await ollamaTask
        } catch {
            reportError("ollama scan", error)
        }
        do {
            let hfRecords = try await hfTask
            records += hfRecords
            let referenced = Set(hfRecords.flatMap { $0.files.map { $0.path.path } })
            xetOrphans = HFCacheSource.xetOrphans(hubRoot: hf.hubRoot, referencedPaths: referenced)
        } catch {
            reportError("hf scan", error)
        }
        for entry in FolderSourceRegistry.load().entries {
            do {
                records += try FolderSource.scan(folder: entry.path)
            } catch {
                reportError("folder scan (\(entry.path.path))", error)
            }
        }
        records.sort { ($0.source.rawValue, $0.displayName) < ($1.source.rawValue, $1.displayName) }
        return (records, xetOrphans)
    }

    static func runScan(json: Bool) async {
        let (records, xetOrphans) = await scanAll()

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(records) {
                print(String(data: data, encoding: .utf8) ?? "[]")
            }
            return
        }

        printTable(records)
        printTotals(records, xetOrphans: xetOrphans)
    }

    // MARK: - duplicates

    static func runDuplicates(json: Bool) async {
        let (records, _) = await scanAll()
        let groups = await DuplicatesFinder.findDuplicates(in: records) { done, total in
            guard total > 0, !json else { return }
            FileHandle.standardError.write(Data("\r  hashing \(done)/\(total) same-size candidates…".utf8))
        }

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(groups) {
                print(String(data: data, encoding: .utf8) ?? "[]")
            }
            return
        }

        FileHandle.standardError.write(Data("\n".utf8))
        let wasted = groups.reduce(Int64(0)) { $0 + $1.wastedBytes }
        print("DUPLICATES — \(groups.count) group(s), \(byteString(wasted)) wasted (\(records.count) models scanned)")
        print(String(repeating: "-", count: 78))
        for (index, group) in groups.enumerated() {
            print("[\(index + 1)] \(byteString(group.logicalBytes)) each ×\(group.instances.count)   wasted \(byteString(group.wastedBytes))   \(group.hash.prefix(16))…")
            for (position, instance) in group.instances.enumerated() {
                let marker = position == 0 ? "KEEP" : "dup "
                print("    \(marker) [\(instance.source.rawValue)] \(instance.path.path)")
            }
            print("")
        }
    }

    static func printTable(_ records: [ModelRecord]) {
        func pad(_ s: String, _ width: Int) -> String {
            s.count > width ? String(s.prefix(width)) : s + String(repeating: " ", count: width - s.count)
        }
        let header = pad("SOURCE", 8) + pad("NAME", 52) + pad("FORMAT", 14) + pad("QUANT", 14) + pad("SIZE", 10) + "STATUS"
        print(header)
        print(String(repeating: "-", count: header.count))
        for record in records {
            let name = record.displayName.count > 50
                ? String(record.displayName.prefix(47)) + "..."
                : record.displayName
            print(pad(record.source.rawValue, 8)
                + pad(name, 52)
                + pad(record.format.label, 14)
                + pad(record.quant?.label ?? "-", 14)
                + pad(byteString(record.totalBytes), 10)
                + statusString(record.status))
        }
    }

    static func printTotals(_ records: [ModelRecord], xetOrphans: HFCacheSource.XetOrphanReport?) {
        let total = records.reduce(Int64(0)) { $0 + $1.totalBytes }
        let exclusive = records.reduce(Int64(0)) { $0 + $1.exclusiveBytes }
        let complete = records.filter { $0.status.isComplete }.count
        let partial = records.filter { if case .partial = $0.status { true } else { false } }.count
        let broken = records.filter { if case .broken = $0.status { true } else { false } }.count
        let empty = records.filter { if case .empty = $0.status { true } else { false } }.count

        print("")
        print("Models: \(records.count)  (complete: \(complete), partial: \(partial), broken: \(broken), empty: \(empty))")
        print("Attributed storage: \(byteString(total))  |  exclusive (freed if all removed): \(byteString(exclusive))")
        if let orphans = xetOrphans, orphans.fileCount > 0 {
            print("Xet store orphans: \(orphans.fileCount) files, \(byteString(orphans.totalBytes)) not referenced by any repo (reclaimable)")
        }
        if let free = DiskUsage.volumeFreeBytes(for: ModelPaths.home) {
            print("Volume free space: \(byteString(free))")
        }
    }

    static func statusString(_ status: ModelStatus) -> String {
        switch status {
        case .complete: return "complete"
        case .partial(let missing): return "partial (\(missing.count) missing)"
        case .broken(let reason): return "broken: \(reason)"
        case .empty: return "empty"
        }
    }

    static func byteString(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }

    static func reportError(_ context: String, _ error: any Error) {
        FileHandle.standardError.write("\(context) failed: \(error)\n".data(using: .utf8)!)
    }

    // MARK: - folder

    static func scanFolder(args: [String]) async {
        guard let path = args.dropFirst().first else {
            FileHandle.standardError.write("wr folder: missing path\n".data(using: .utf8)!)
            exit(2)
        }
        do {
            let records = try FolderSource.scan(folder: URL(fileURLWithPath: path))
            printTable(records)
            let total = records.reduce(Int64(0)) { $0 + $1.totalBytes }
            print("\nFolder total: \(byteString(total)) across \(records.count) records")
        } catch {
            reportError("folder scan", error)
            exit(1)
        }
    }

    // MARK: - folders

    static func manageFolders(args: [String]) async {
        var registry = FolderSourceRegistry.load()
        switch args.first {
        case "add":
            guard let path = args.dropFirst().first else {
                FileHandle.standardError.write("wr folders add: missing path\n".data(using: .utf8)!)
                exit(2)
            }
            registry.add(path: URL(fileURLWithPath: path))
            print("Added. Registered folders: \(registry.entries.count)")
        case "remove":
            guard let path = args.dropFirst().first else {
                FileHandle.standardError.write("wr folders remove: missing path\n".data(using: .utf8)!)
                exit(2)
            }
            registry.remove(path: URL(fileURLWithPath: path))
            print("Removed. Registered folders: \(registry.entries.count)")
        default:
            if registry.entries.isEmpty {
                print("No folder sources registered.")
            }
            for entry in registry.entries {
                print(entry.path.path)
            }
        }
    }

    // MARK: - gguf

    static func readGGUF(args: [String]) {
        guard let path = args.dropFirst().first else {
            FileHandle.standardError.write("wr gguf: missing path\n".data(using: .utf8)!)
            exit(2)
        }
        do {
            let header = try GGUFReader.readHeader(at: URL(fileURLWithPath: path))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let payload: [String: Any] = [
                "version": header.version,
                "tensorCount": header.tensorCount,
                "kvCount": header.kvCount,
                "name": header.name ?? "",
                "architecture": header.architecture ?? "",
                "sizeLabel": header.sizeLabel ?? "",
                "fileType": header.fileType.map { Int($0) } ?? -1,
                "quantLabel": header.fileType.flatMap { GGUFFileType.quantLabel(for: $0) } ?? "",
                "contextLength": header.contextLength ?? -1,
                "repoURL": header.repoURL ?? "",
                "tensorParamCount": header.tensorParamCount ?? -1,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            print(String(data: data, encoding: .utf8) ?? "{}")
        } catch {
            FileHandle.standardError.write("wr gguf: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }

    // MARK: - repo

    static func readRepo(args: [String]) async {
        guard let path = args.dropFirst().first else {
            FileHandle.standardError.write("wr repo: missing path\n".data(using: .utf8)!)
            exit(2)
        }
        do {
            // Scan the parent hub folder filtered to this repo.
            let repoURL = URL(fileURLWithPath: path)
            let hub = repoURL.deletingLastPathComponent()
            let source = HFCacheSource(hubRoot: hub)
            let all = try await source.scan()
            let name = repoURL.lastPathComponent
            let filtered = all.filter { record in
                record.id.contains("#") ? record.id.contains(name) : record.id.hasSuffix(name) || record.rootPath.path.contains(name)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(filtered) {
                print(String(data: data, encoding: .utf8) ?? "[]")
            }
        } catch {
            reportError("repo scan", error)
            exit(1)
        }
    }

    // MARK: - volumes

    /// Lists transferable external volumes (SD cards, USB drives).
    static func runVolumes(json: Bool) {
        let volumes = ExternalVolumes.scan()
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(volumes) {
                print(String(data: data, encoding: .utf8) ?? "[]")
            }
            return
        }
        if volumes.isEmpty {
            print("No transferable volumes mounted (plug in an SD card or USB drive).")
            return
        }
        for v in volumes {
            let fs = v.fileSystem.isEmpty ? "?" : v.fileSystem
            let limit = v.has4GBLimit ? "  [FAT32: 4 GB file limit]" : ""
            print("\(v.name)  —  \(SizeFormat.string(v.freeBytes)) free of \(SizeFormat.string(v.totalBytes))  (\(fs), \(v.url.path))\(limit)")
        }
    }

    // MARK: - ferry

    /// Headless ferry: `wr ferry [name-substrings...] [--to <mount|name>] [--json]`
    ///
    /// With no names, ferries the whole library. Waits for completion and
    /// prints per-file failures on error.
    static func runFerry(_ args: [String]) async {
        var toPath: String?
        var json = false
        var names: [String] = []
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--to":
                i += 1
                if i < args.count { toPath = args[i] }
            case "--json":
                json = true
            default:
                names.append(args[i])
            }
            i += 1
        }

        let (records, _) = await scanAll()
        let chosen: [ModelRecord]
        if names.isEmpty {
            chosen = records
        } else {
            chosen = records.filter { record in
                names.contains { record.displayName.localizedCaseInsensitiveContains($0) }
            }
            for name in names where !chosen.contains(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                FileHandle.standardError.write(Data("wr ferry: no model matching '\(name)'\n".utf8))
            }
        }
        guard !chosen.isEmpty else {
            print("Nothing to ferry.")
            exit(2)
        }

        let volumes = ExternalVolumes.scan()
        guard !volumes.isEmpty else {
            print("No transferable volumes mounted. Plug in a drive, then retry.")
            exit(2)
        }
        let volume: ExternalVolume
        if let toPath {
            let standardized = URL(fileURLWithPath: toPath).standardizedFileURL.path
            guard let match = volumes.first(where: {
                $0.url.standardizedFileURL.path == standardized || $0.name == toPath
            }) else {
                print("wr ferry: no mounted volume matching '\(toPath)'")
                runVolumes(json: false)
                exit(2)
            }
            volume = match
        } else if volumes.count == 1 {
            volume = volumes[0]
        } else {
            print("Multiple volumes mounted — pick one with --to:")
            runVolumes(json: false)
            exit(2)
        }

        guard let plan = TransferPlanner.plan(records: chosen, volume: volume) else {
            print("Nothing transferable in the selection.")
            exit(2)
        }
        guard plan.fitsOnVolume else {
            print("Not enough space on \(volume.name): need \(SizeFormat.string(plan.shortfallBytes)) more.")
            exit(2)
        }

        FileHandle.standardError.write(Data("Ferrying \(plan.records.count) model(s), \(SizeFormat.string(plan.totalBytes)) → \(volume.name) (\(volume.url.path))\n".utf8))
        do {
            try TransferEngine.shared.enqueue(plan)
        } catch {
            reportError("ferry", error)
            exit(1)
        }

        var lastPct = -1
        while TransferEngine.shared.hasActiveTasks() {
            if let task = TransferEngine.shared.task(id: plan.volume.id) {
                let pct = Int(task.progress * 100)
                if pct != lastPct {
                    lastPct = pct
                    FileHandle.standardError.write(Data("\r  \(pct)%".utf8))
                }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        FileHandle.standardError.write(Data("\n".utf8))

        guard let final = TransferEngine.shared.task(id: plan.volume.id) else { return }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(final) {
                print(String(data: data, encoding: .utf8) ?? "{}")
            }
            return
        }
        switch final.status {
        case .done:
            print("✓ \(final.message ?? "Done")")
        case .failed:
            print("✗ \(final.message ?? "Failed")")
            for file in final.files where file.status == .failed {
                print("   - \(file.name): \(file.error ?? "unknown error")")
            }
            exit(1)
        case .cancelled:
            print("Cancelled.")
        default:
            print("Status: \(final.status.rawValue)")
        }
    }

}
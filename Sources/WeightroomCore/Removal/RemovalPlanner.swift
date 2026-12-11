import Foundation

/// What would be deleted to remove one or more model records.
public struct RemovalPlan: Sendable, Equatable {
    /// Files/folders to remove. Executor removes deepest paths first.
    public var deletePaths: [URL] = []
    /// Allocated bytes expected to be freed (lower bound for folder deletes:
    /// refs/trees metadata is not attributed but goes away with the folder).
    public var bytesFreed: Int64 = 0
    /// Files that belong to the removed records but are kept because other
    /// (non-removed) records still reference them.
    public var sharedFilesKept: [URL] = []
    public var warnings: [String] = []

    public var isEmpty: Bool { deletePaths.isEmpty }

    public init(
        deletePaths: [URL] = [],
        bytesFreed: Int64 = 0,
        sharedFilesKept: [URL] = [],
        warnings: [String] = []
    ) {
        self.deletePaths = deletePaths
        self.bytesFreed = bytesFreed
        self.sharedFilesKept = sharedFilesKept
        self.warnings = warnings
    }
}

/// Computes safe removal plans for model records.
///
/// Rules:
/// - A file is only deleted when no *other* (non-removed) record references it.
/// - HF repo folders are deleted whole, unless another record also uses them.
/// - Ollama manifests are always removed with their model; blobs follow the
///   same shared-file rule.
/// - File-level HF records (`hf:org/repo#file.gguf`) delete only that blob;
///   the snapshot symlink is left dangling and reported as a warning.
public enum RemovalPlanner {

    public static func plan(record: ModelRecord, allRecords: [ModelRecord]) -> RemovalPlan {
        plan(recordsToRemove: [record], allRecords: allRecords)
    }

    public static func plan(recordsToRemove: [ModelRecord], allRecords: [ModelRecord]) -> RemovalPlan {
        guard !recordsToRemove.isEmpty else { return RemovalPlan() }
        let selectedIDs = Set(recordsToRemove.map(\.id))
        let others = allRecords.filter { !selectedIDs.contains($0.id) }

        // Paths kept alive by records that are NOT being removed.
        var keptPaths = Set<String>()
        for record in others {
            for file in record.files { keptPaths.insert(file.path.path) }
        }
        // Repo folders that other records still use.
        var keptRepoFolders = Set<String>()
        for record in others where record.source == .hfCache {
            for file in record.files {
                if let folder = hfRepoFolder(containing: file.path) {
                    keptRepoFolders.insert(folder.path)
                }
            }
        }

        var plan = RemovalPlan()
        var deleteSet = Set<String>()

        func markDelete(_ url: URL) {
            let key = url.path
            guard !deleteSet.contains(key) else { return }
            deleteSet.insert(key)
            plan.deletePaths.append(url)
        }

        for record in recordsToRemove {
            switch record.source {
            case .ollama:
                // Manifest first (it is the model's identity on disk).
                markDelete(record.rootPath)
                for file in record.files {
                    if keptPaths.contains(file.path.path) {
                        plan.sharedFilesKept.append(file.path)
                    } else {
                        markDelete(file.path)
                        plan.bytesFreed += file.allocatedSize
                    }
                }

            case .hfCache:
                if record.id.contains("#") {
                    // File-level record: delete only this blob.
                    for file in record.files {
                        if keptPaths.contains(file.path.path) {
                            plan.sharedFilesKept.append(file.path)
                        } else {
                            markDelete(file.path)
                            plan.bytesFreed += file.allocatedSize
                        }
                    }
                    plan.warnings.append("\(record.displayName): the snapshot link to this file will be left dangling; rescan will show the repo as partial.")
                } else {
                    // Repo-level record: group files by repo folder.
                    var folderFiles: [String: [FileRef]] = [:]
                    var standalone: [FileRef] = []
                    for file in record.files {
                        if let folder = hfRepoFolder(containing: file.path) {
                            folderFiles[folder.path, default: []].append(file)
                        } else {
                            standalone.append(file)
                        }
                    }
                    for (folderPath, files) in folderFiles {
                        if keptRepoFolders.contains(folderPath) {
                            // Another record uses this repo folder: delete files only.
                            for file in files {
                                if keptPaths.contains(file.path.path) {
                                    plan.sharedFilesKept.append(file.path)
                                } else {
                                    markDelete(file.path)
                                    plan.bytesFreed += file.allocatedSize
                                }
                            }
                        } else {
                            let folder = URL(fileURLWithPath: folderPath)
                            markDelete(folder)
                            // Accurate size of everything inside the folder.
                            plan.bytesFreed += DiskUsage.directoryAllocatedSize(folder)
                        }
                    }
                    for file in standalone {
                        if keptPaths.contains(file.path.path) {
                            plan.sharedFilesKept.append(file.path)
                        } else {
                            markDelete(file.path)
                            plan.bytesFreed += file.allocatedSize
                        }
                    }
                }

            case .folder:
                markDelete(record.rootPath)
                plan.bytesFreed += DiskUsage.directoryAllocatedSize(record.rootPath)
            }
        }

        if !plan.sharedFilesKept.isEmpty {
            let n = plan.sharedFilesKept.count
            plan.warnings.insert("\(n) file\(n == 1 ? "" : "s") shared with other models will be kept.", at: 0)
        }
        return plan
    }

    /// Walk up from `url` and return the enclosing `models--*` repo folder,
    /// if any (Hugging Face cache layout).
    public static func hfRepoFolder(containing url: URL) -> URL? {
        var current = url.deletingLastPathComponent()
        while current.path.count > 1 {
            if current.lastPathComponent.hasPrefix("models--") {
                // deletingLastPathComponent keeps a trailing slash; rebuild a
                // clean URL so equality and display behave.
                return URL(fileURLWithPath: current.path)
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }
}
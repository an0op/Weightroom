import Foundation

/// The unified model record: one entry per discoverable model on disk,
/// regardless of which source it came from.
public struct ModelRecord: Identifiable, Codable, Sendable, Hashable {
    /// Stable identifier:
    /// - "ollama:qwen3.8:27b-mlx" / "ollama:user/model:tag"
    /// - "hf:unsloth/Qwen4-35B-A3B-MLX-4bit" (repo level)
    /// - "hf:org/repo#file.gguf" (one record per GGUF file in multi-quant repos)
    /// - "file:/abs/path/model.gguf" or "dir:/abs/path"
    public let id: String

    public var source: SourceKind
    public var displayName: String
    public var publisher: String?

    public var format: ModelFormat
    /// Asset kind (LLM, LoRA, VAE, …) classified from headers, names
    /// and folder layout. Defaults to `.unknown` for legacy records.
    public var assetKind: AssetKind = .unknown
    public var quant: Quant?
    public var paramCount: Int64?
    /// Human label like "35B-A3B" or "27B", parsed from names when headers are silent.
    public var paramLabel: String?
    public var architecture: String?
    public var contextLength: Int?

    /// Grouping key, e.g. HF repo id "Qwen/Qwen4-35B-A3B" from README frontmatter.
    public var baseModelID: String?
    /// Normalized family key used for duplicate grouping, e.g. "qwen4-35b-a3b".
    public var familyKey: String

    public var status: ModelStatus
    public var files: [FileRef]
    /// Bytes actually freed if this record is removed (excludes files shared with others).
    public var exclusiveBytes: Int64
    /// Total allocated bytes attributed to this record (inode-deduplicated).
    public var totalBytes: Int64

    /// What "Reveal in Finder" should open.
    public var rootPath: URL
    /// HF commit hash / ollama manifest config digest.
    public var revision: String?
    public var modifiedAt: Date?
    /// Approximate last access (max file atime). macOS updates atimes loosely.
    public var lastAccessHint: Date?
    /// Flattened GGUF / config.json / ollama config key-values for the detail view.
    public var rawMetadata: [String: String]

    public init(
        id: String,
        source: SourceKind,
        displayName: String,
        publisher: String? = nil,
        format: ModelFormat,
        assetKind: AssetKind = .unknown,
        quant: Quant? = nil,
        paramCount: Int64? = nil,
        paramLabel: String? = nil,
        architecture: String? = nil,
        contextLength: Int? = nil,
        baseModelID: String? = nil,
        familyKey: String,
        status: ModelStatus,
        files: [FileRef],
        exclusiveBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        rootPath: URL,
        revision: String? = nil,
        modifiedAt: Date? = nil,
        lastAccessHint: Date? = nil,
        rawMetadata: [String: String] = [:]
    ) {
        self.id = id
        self.source = source
        self.displayName = displayName
        self.publisher = publisher
        self.format = format
        self.assetKind = assetKind
        self.quant = quant
        self.paramCount = paramCount
        self.paramLabel = paramLabel
        self.architecture = architecture
        self.contextLength = contextLength
        self.baseModelID = baseModelID
        self.familyKey = familyKey
        self.status = status
        self.files = files
        self.exclusiveBytes = exclusiveBytes
        self.totalBytes = totalBytes
        self.rootPath = rootPath
        self.revision = revision
        self.modifiedAt = modifiedAt
        self.lastAccessHint = lastAccessHint
        self.rawMetadata = rawMetadata
    }
}
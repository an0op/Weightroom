import Foundation

public enum GGUFError: Error, CustomStringConvertible {
    case badMagic
    case unsupportedVersion(UInt32)
    case unexpectedEOF
    case io(String)

    public var description: String {
        switch self {
        case .badMagic: return "not a GGUF file (bad magic)"
        case .unsupportedVersion(let v): return "unsupported GGUF version \(v)"
        case .unexpectedEOF: return "unexpected end of GGUF file"
        case .io(let s): return "GGUF I/O error: \(s)"
        }
    }
}

/// Parsed GGUF header metadata (KV section + tensor descriptors).
public struct GGUFHeader: Sendable {
    public var version: UInt32
    public var tensorCount: UInt64
    public var kvCount: UInt64
    public var name: String?             // general.name
    public var basename: String?         // general.basename
    public var architecture: String?     // general.architecture
    public var sizeLabel: String?        // general.size_label ("27B", "35B-A3B")
    public var fileType: UInt32?         // general.file_type enum value
    public var quantizationVersion: UInt32?
    public var contextLength: Int?       // {arch}.context_length
    public var repoURL: String?          // general.base_model.0.repo_url
    /// Sum of all tensor shape products (parameter count).
    public var tensorParamCount: Int64?
    /// Flattened scalar/string KV pairs for the detail view (values truncated).
    public var allKVs: [String: String]

    public init(version: UInt32, tensorCount: UInt64, kvCount: UInt64) {
        self.version = version
        self.tensorCount = tensorCount
        self.kvCount = kvCount
        self.allKVs = [:]
    }
}

/// Mapping of `general.file_type` enum values to quantization labels.
/// Canonical source: llama.cpp `LlamaFileType` (gguf-py/gguf/constants.py,
/// mirroring llama_ftype in llama.h). Values 4–6 and 33–35 were removed
/// upstream; GUESSED (1024) returns nil so callers fall back to filename
/// heuristics. Verified against real files on disk: 17 ↔ Q5_K_M, 20 ↔ IQ2_XS.
public enum GGUFFileType {
    public static func quantLabel(for n: UInt32) -> String? {
        switch n {
        case 0: return "F32"        // ALL_F32
        case 1: return "F16"
        case 2: return "Q4_0"
        case 3: return "Q4_1"
        case 7: return "Q8_0"
        case 8: return "Q5_0"
        case 9: return "Q5_1"
        case 10: return "Q2_K"
        case 11: return "Q3_K_S"
        case 12: return "Q3_K_M"
        case 13: return "Q3_K_L"
        case 14: return "Q4_K_S"
        case 15: return "Q4_K_M"
        case 16: return "Q5_K_S"
        case 17: return "Q5_K_M"
        case 18: return "Q6_K"
        case 19: return "IQ2_XXS"
        case 20: return "IQ2_XS"
        case 21: return "Q2_K_S"
        case 22: return "IQ3_XS"
        case 23: return "IQ3_XXS"
        case 24: return "IQ1_S"
        case 25: return "IQ4_NL"
        case 26: return "IQ3_S"
        case 27: return "IQ3_M"
        case 28: return "IQ2_S"
        case 29: return "IQ2_M"
        case 30: return "IQ4_XS"
        case 31: return "IQ1_M"
        case 32: return "BF16"
        case 36: return "TQ1_0"
        case 37: return "TQ2_0"
        case 38: return "MXFP4_MOE"
        case 39: return "NVFP4"
        case 40: return "Q1_0"
        case 41: return "Q2_0"
        default: return nil // removed types, GUESSED (1024), unknowns
        }
    }
}

public enum GGUFReader {

    /// Read only the header (KV + tensor descriptors). Never touches tensor data,
    /// so a 65 GB file costs a few hundred KB of reading.
    public static func readHeader(at url: URL) throws -> GGUFHeader {
        guard let handle = FileHandle(forReadingAtPath: url.path) else {
            throw GGUFError.io("cannot open \(url.path)")
        }
        defer { try? handle.close() }

        var reader = GGUFStreamReader(handle: handle)
        let magic = try reader.read(4)
        guard magic == Data("GGUF".utf8) else { throw GGUFError.badMagic }

        let version = try reader.readUInt32()
        guard version == 2 || version == 3 else { throw GGUFError.unsupportedVersion(version) }
        let tensorCount = try reader.readUInt64()
        let kvCount = try reader.readUInt64()

        var header = GGUFHeader(version: version, tensorCount: tensorCount, kvCount: kvCount)

        for _ in 0 ..< kvCount {
            let key = try reader.readString()
            let type = try reader.readUInt32()
            try ingest(key: key, type: type, into: &header, reader: &reader)
        }

        if tensorCount > 0 && tensorCount < 1_000_000 {
            header.tensorParamCount = try reader.readTensorDescriptors(count: tensorCount)
        }
        return header
    }

    /// Quick check without full parse: first 4 bytes are "GGUF".
    public static func looksLikeGGUF(at url: URL) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data == Data("GGUF".utf8) else { return false }
        return true
    }

    // MARK: - KV ingestion

    private static let interestingPrefixes = ["general."]
    private static let kvValueTruncation = 240

    private static func ingest(
        key: String,
        type: UInt32,
        into header: inout GGUFHeader,
        reader: inout GGUFStreamReader
    ) throws {
        // Arrays (tokenizer.ggml.tokens, scores, …) are never needed: skip them.
        if type == 9 {
            try reader.skipArray()
            return
        }
        let value = try reader.readScalar(ofType: type)

        // Flattened copy for the detail view (truncate long strings).
        if let text = value.stringValue {
            let clipped = text.count > kvValueTruncation ? String(text.prefix(kvValueTruncation)) + "…" : text
            header.allKVs[key] = clipped
        }

        switch key {
        case "general.name": header.name = value.stringValue
        case "general.basename": header.basename = value.stringValue
        case "general.architecture": header.architecture = value.stringValue
        case "general.size_label": header.sizeLabel = value.stringValue
        case "general.file_type":
            if case .uint32(let n) = value { header.fileType = UInt32(clamping: n) }
        case "general.quantization_version":
            if case .uint32(let n) = value { header.quantizationVersion = UInt32(clamping: n) }
        case "general.repo_url", "general.base_model.0.repo_url":
            header.repoURL = value.stringValue
        default:
            if key == "context_length" || key.hasSuffix(".context_length") {
                if case .uint32(let n) = value { header.contextLength = Int(n) }
            }
        }
    }
}

// MARK: - Scalar value model

enum GGUFScalar: Sendable {
    case uint8(UInt8)
    case int8(Int8)
    case uint16(UInt16)
    case int16(Int16)
    case uint32(UInt32)
    case int32(Int32)
    case float32(Float)
    case bool(Bool)
    case string(String)
    case uint64(UInt64)
    case int64(Int64)
    case float64(Double)

    var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .int32(let n): return String(n)
        case .uint32(let n): return String(n)
        case .int64(let n): return String(n)
        case .uint64(let n): return String(n)
        case .float32(let f): return String(f)
        case .float64(let f): return String(f)
        default: return nil
        }
    }

    var numeric: Int64? {
        switch self {
        case .int32(let n): return Int64(n)
        case .uint32(let n): return Int64(n)
        case .int64(let n): return n
        case .uint64(let n): return Int64(exactly: n)
        default: return nil
        }
    }
}

// MARK: - Streaming reader

/// Buffered sequential reader over a FileHandle with cheap skipping.
struct GGUFStreamReader {
    private let handle: FileHandle
    private var buffer = Data()
    private var offset = 0
    private var eof = false

    private static let chunkSize = 1 << 16
    private static let maxStringValue = 1 << 30       // 1 GB sanity cap
    private static let maxArrayCount: UInt64 = 1_000_000_000

    init(handle: FileHandle) {
        self.handle = handle
    }

    mutating func read(_ n: Int) throws -> Data {
        while buffer.count - offset < n {
            if eof { throw GGUFError.unexpectedEOF }
            let chunk = handle.readData(ofLength: Self.chunkSize)
            if chunk.isEmpty {
                eof = true
                break
            }
            buffer.append(chunk)
        }
        guard buffer.count - offset >= n else { throw GGUFError.unexpectedEOF }
        let out = buffer.subdata(in: offset ..< (offset + n))
        offset += n
        if offset >= 1 << 20 {
            buffer.removeFirst(offset)
            offset = 0
        }
        return out
    }

    mutating func skip(_ n: Int) throws {
        guard n > 0 else { return }
        if buffer.count - offset >= n {
            offset += n
            return
        }
        let remaining = n - (buffer.count - offset)
        buffer.removeAll(keepingCapacity: false)
        offset = 0
        handle.seek(toFileOffset: handle.offsetInFile + UInt64(remaining))
    }

    mutating func readUInt8() throws -> UInt8 { try read(1)[0] }
    mutating func readUInt16() throws -> UInt16 { little(UInt16.self, try read(2)) }
    mutating func readUInt32() throws -> UInt32 { little(UInt32.self, try read(4)) }
    mutating func readUInt64() throws -> UInt64 { little(UInt64.self, try read(8)) }

    mutating func readString() throws -> String {
        let len = try readUInt64()
        guard len <= UInt64(Self.maxStringValue) else { throw GGUFError.io("string length overflow") }
        let data = try read(Int(len))
        return String(decoding: data, as: UTF8.self)
    }

    mutating func readScalar(ofType type: UInt32) throws -> GGUFScalar {
        switch type {
        case 0: return .uint8(try readUInt8())
        case 1: return .int8(Int8(bitPattern: try readUInt8()))
        case 2: return .uint16(try readUInt16())
        case 3: return .int16(Int16(bitPattern: try readUInt16()))
        case 4: return .uint32(try readUInt32())
        case 5: return .int32(Int32(bitPattern: try readUInt32()))
        case 6:
            let bits = try readUInt32()
            return .float32(Float(bitPattern: bits))
        case 7: return .bool(try readUInt8() != 0)
        case 8: return .string(try readString())
        case 10: return .uint64(try readUInt64())
        case 11: return .int64(Int64(bitPattern: try readUInt64()))
        case 12:
            let bits = try readUInt64()
            return .float64(Double(bitPattern: bits))
        default:
            throw GGUFError.io("unknown GGUF KV type \(type)")
        }
    }

    /// Skip an array value (type 9): element type, count, then payload.
    mutating func skipArray() throws {
        let elemType = try readUInt32()
        let count = try readUInt64()
        guard count <= Self.maxArrayCount else { throw GGUFError.io("array count overflow") }
        if elemType == 8 {
            // Strings are length-prefixed; walk them one by one.
            for _ in 0 ..< count {
                let len = try readUInt64()
                guard len <= UInt64(Self.maxStringValue) else { throw GGUFError.io("string length overflow") }
                try skip(Int(len))
            }
        } else {
            let size: Int
            switch elemType {
            case 0, 1, 7: size = 1
            case 2, 3: size = 2
            case 4, 5, 6: size = 4
            case 10, 11, 12: size = 8
            default: throw GGUFError.io("unknown GGUF array element type \(elemType)")
            }
            try skip(Int(count) * size)
        }
    }

    /// Read tensor descriptors after the KV section; returns total parameter count.
    mutating func readTensorDescriptors(count: UInt64) throws -> Int64 {
        var total: Int64 = 0
        for _ in 0 ..< count {
            _ = try readString() // tensor name
            let nDims = try readUInt32()
            guard nDims <= 8 else { throw GGUFError.io("tensor with \(nDims) dimensions") }
            var product: Int64 = 1
            for _ in 0 ..< nDims {
                let d = try readUInt64()
                product = product &* Int64(clamping: d)
            }
            if nDims == 0 { product = 1 }
            _ = try readUInt32()  // tensor type
            _ = try readUInt64()  // data offset
            total = total &+ product
        }
        return total
    }

    private func little<T: FixedWidthInteger>(_ type: T.Type, _ data: Data) -> T {
        var value: T = 0
        for i in 0 ..< MemoryLayout<T>.size {
            value |= T(data[data.startIndex + i]) << T(8 * i)
        }
        return value
    }
}
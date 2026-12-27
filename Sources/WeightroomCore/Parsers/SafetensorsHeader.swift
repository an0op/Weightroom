import Foundation

/// Info extracted from a safetensors file header (8-byte LE length + JSON).
public struct SafetensorsHeaderInfo: Sendable {
    public var paramCount: Int64?
    /// dtype -> number of tensors (e.g. "BF16": 320).
    public var dtypes: [String: Int]
    /// The `__metadata__` block, if present.
    public var metadata: [String: String]
    /// Tensor names in header order, capped at `maxTensorKeys`. Used for
    /// asset-kind classification (LoRA / VAE / diffusion keys, …).
    public var tensorKeys: [String]
}

public enum SafetensorsHeaderError: Error {
    case badLength
    case badJSON
}

public enum SafetensorsHeader {

    /// Cap on captured tensor names (headers can list tens of thousands).
    static let maxTensorKeys = 1000

    public static func read(at url: URL) throws -> SafetensorsHeaderInfo {
        guard let handle = FileHandle(forReadingAtPath: url.path) else {
            throw SafetensorsHeaderError.badLength
        }
        defer { try? handle.close() }

        guard let lenData = try handle.read(upToCount: 8), lenData.count == 8 else {
            throw SafetensorsHeaderError.badLength
        }
        var headerLength: UInt64 = 0
        for i in 0 ..< 8 {
            headerLength |= UInt64(lenData[lenData.startIndex + i]) << UInt64(8 * i)
        }
        // Sanity: headers are JSON and rarely exceed a few MB.
        guard headerLength > 0, headerLength < 64 * 1024 * 1024 else {
            throw SafetensorsHeaderError.badLength
        }
        guard let jsonData = try handle.read(upToCount: Int(headerLength)),
              jsonData.count == Int(headerLength) else {
            throw SafetensorsHeaderError.badLength
        }
        guard let object = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw SafetensorsHeaderError.badJSON
        }

        var info = SafetensorsHeaderInfo(paramCount: nil, dtypes: [:], metadata: [:], tensorKeys: [])
        var total: Int64 = 0

        for (key, value) in object {
            if key == "__metadata__" {
                if let meta = value as? [String: Any] {
                    for (mk, mv) in meta {
                        info.metadata[mk] = String(describing: mv)
                    }
                }
                continue
            }
            guard let tensor = value as? [String: Any] else { continue }
            if info.tensorKeys.count < Self.maxTensorKeys {
                info.tensorKeys.append(key)
            }
            if let dtype = tensor["dtype"] as? String {
                info.dtypes[dtype, default: 0] += 1
            }
            if let shape = tensor["shape"] as? [Any] {
                var product: Int64 = 1
                for dim in shape {
                    if let n = dim as? NSNumber {
                        product = product &* n.int64Value
                    }
                }
                total = total &+ product
            }
        }
        info.paramCount = total
        return info
    }
}
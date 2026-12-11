import Foundation

/// Human-readable byte sizes, shared by the core (reports) and the app UI.
public enum SizeFormat {
    public static func string(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
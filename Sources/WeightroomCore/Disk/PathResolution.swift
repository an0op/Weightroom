import Foundation
import Darwin

/// Path resolution helpers.
///
/// Foundation's `URL.resolvingSymlinksInPath()` does NOT reliably resolve
/// leading symlinked components on current macOS (e.g. `/tmp` and
/// `/var/folders/...` both live under `/private`), while FileManager's
/// enumerator returns fully-resolved URLs. Any string-prefix arithmetic
/// between the two must therefore use `realpath(3)`.
public enum PathResolution {

    /// Fully resolve a filesystem path via realpath(3).
    /// Falls back to the input path if resolution fails (e.g. path missing).
    public static func fullyResolved(_ path: String) -> String {
        var buffer = [Int8](repeating: 0, count: Int(PATH_MAX))
        let resolved = path.withCString { cstr -> String in
            buffer.withUnsafeMutableBufferPointer { ptr in
                guard let base = ptr.baseAddress, let result = realpath(cstr, base) else {
                    return path
                }
                return String(cString: result)
            }
        }
        return resolved
    }

    public static func fullyResolved(_ url: URL) -> URL {
        URL(fileURLWithPath: fullyResolved(url.path))
    }
}
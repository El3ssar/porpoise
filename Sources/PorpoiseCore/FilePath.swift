import Foundation

/// Filesystem identity independent of /tmp and /private/tmp spelling, including a missing leaf.
/// Use an entry identity when a selected symlink must remain distinct from its target.
public struct FilePath: Hashable, Sendable {
    public let path: String
    public var displayPath: String { path }
    package init(resolvedPath: String) { path = resolvedPath }
    public func contains(_ other: FilePath) -> Bool { Self.contains(path: other.path, in: path) }

    /// Component-boundary containment for paths already resolved by their owner (no IO on indexed paths).
    public static func contains(path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }
}

extension URL {
    /// Some Foundation versions interpret a leading U+FEFF in a component as
    /// a byte-order mark. Split the full path at a byte boundary instead.
    public var exactFileName: String {
        if !isFileURL {
            // Leave provider identifiers and escaped separators to Foundation.
            let encoded = FilePath.leaf(path(percentEncoded: true))
            guard encoded.prefix(9).uppercased() == "%EF%BB%BF",
                let decoded = ("/" + encoded).removingPercentEncoding,
                !decoded.utf8.dropFirst().contains(47)
            else { return lastPathComponent }
            return String(decoding: decoded.utf8.dropFirst(), as: UTF8.self)
        }
        return FilePath.leaf(path)
    }
}

extension FilePath {
    package static func leaf(_ path: String) -> String {
        let bytes = path.utf8
        guard let last = bytes.lastIndex(where: { $0 != 47 }) else { return path.isEmpty ? "" : "/" }
        let prefix = bytes[...last]
        guard let slash = prefix.lastIndex(of: 47) else { return String(decoding: prefix, as: UTF8.self) }
        return String(decoding: prefix[prefix.index(after: slash)...], as: UTF8.self)
    }
}

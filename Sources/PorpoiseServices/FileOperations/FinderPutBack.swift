import Darwin
import Foundation
import PorpoiseFileSystem

/// Finder writes ptbL (volume-relative directory) and ptbN (original name)
/// when macOS trashes an item. Read only the home Trash and treat the result
/// as a suggestion. Never edit Finder's database or follow a substituted store.
/// Format reference: dolphin-para-mac, andres/papelera/dsstore.cpp.
public enum FinderPutBack {
    public struct Suggestion: Sendable {
        public let destination: URL
        let identity: ReviewedTrash.TrashIdentity
        let parentIdentity: ReviewedTrash.TrashIdentity

        func stillValid(_ item: URL) -> Bool {
            ReviewedTrash.TrashIdentity(item) == identity && FinderPutBack.parent(destination) == parentIdentity
        }
    }

    private static func parent(_ destination: URL) -> ReviewedTrash.TrashIdentity? {
        let url = destination.deletingLastPathComponent()
        guard let id = ReviewedTrash.TrashIdentity(url), id.type == S_IFDIR,
            url.resolvingSymlinksInPath().path == url.path
        else { return nil }
        return id
    }

    public static func suggestions(for items: [URL]) -> [URL: Suggestion] {
        suggestions(for: items, trash: TrashInfo.folder)
    }

    static func suggestions(for items: [URL], trash: URL) -> [URL: Suggestion] {
        let local = items.filter { $0.isFileURL && $0.deletingLastPathComponent().path == trash.path }
        guard !local.isEmpty else { return [:] }
        let directory = open(trash.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return [:] }
        defer { close(directory) }
        let fd = openat(directory, ".DS_Store", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size <= 32 * 1024 * 1024 else { return [:] }
        let count = Int(st.st_size)
        var data = Data(count: count)
        guard data.withUnsafeMutableBytes({ read(fd, $0.baseAddress, count) }) == count else { return [:] }
        let records = decode(data, wanted: Set(local.map(\.lastPathComponent)))
        let home = trash.deletingLastPathComponent()
        var matches: [URL: Suggestion] = [:]
        for item in local {
            guard let url = records[item.lastPathComponent], url.path != trash.path, !url.path.hasPrefix(trash.path + "/"),
                url.path.hasPrefix(home.path + "/"), !MountTable.isNetwork(url.path),
                MountTable.mountPoint(of: url.path) == MountTable.mountPoint(of: trash.path),
                let source = ReviewedTrash.TrashIdentity(item), let parent = parent(url)
            else { continue }
            matches[item] = Suggestion(destination: url, identity: source, parentIdentity: parent)
        }
        return matches
    }

    private enum Damage: Error { case invalid }
    private struct Cursor {
        var bytes: Data.SubSequence
        mutating func take(_ n: Int) throws -> Data.SubSequence {
            guard n >= 0, n <= bytes.count else { throw Damage.invalid }
            defer { bytes = bytes.dropFirst(n) }
            return bytes.prefix(n)
        }
        mutating func number(_ width: Int = 4) throws -> Int {
            try take(width).reduce(0) { ($0 << 8) | Int($1) }
        }
        mutating func code() throws -> String {
            String(decoding: try take(4), as: UTF8.self)
        }
        mutating func text() throws -> String {
            let length = try number()
            guard length <= 32768, let value = try String(data: take(length * 2), encoding: .utf16BigEndian) else { throw Damage.invalid }
            return value.precomposedStringWithCanonicalMapping
        }
    }

    static func decode(_ data: Data, wanted: Set<String>) -> [String: URL] {
        do {
            var header = Cursor(bytes: data)
            guard try header.number() == 1, try header.take(4) == Data("Bud1".utf8) else { return [:] }
            let offset = try header.number() + 4
            var directory = Cursor(bytes: data.dropFirst(offset))
            var info = Cursor(bytes: try directory.take(header.number()))
            let count = try info.number()
            guard (1...65536).contains(count) else { return [:] }
            _ = try info.take(4)
            let blocks = try (0..<count).map { _ in try info.number() }
            _ = try info.take(((256 - count % 256) % 256) * 4)
            func block(_ index: Int) throws -> Cursor {
                guard index < count else { throw Damage.invalid }
                let address = blocks[index]
                let start = (address & ~31) + 4
                let size = 1 << (address & 31)
                guard size >= 8, start <= data.count - 8 else { throw Damage.invalid }
                return Cursor(bytes: data.dropFirst(start).prefix(size))
            }
            var root: Int?
            let entries = try info.number()
            guard entries <= 4096 else { return [:] }
            for _ in 0..<entries {
                let length = try info.number(1)
                let key = try info.take(length)
                let index = try info.number()
                if key == Data("DSDB".utf8) {
                    guard root == nil else { return [:] }
                    var tree = try block(index)
                    root = try tree.number()
                }
            }
            guard let root else { return [:] }
            var pending = [(root, 0)], visited = Set<Int>()
            var folders: [String: String] = [:], names: [String: String] = [:]
            var budget = data.count
            while let (id, depth) = pending.popLast() {
                guard depth <= 16, visited.insert(id).inserted else { return [:] }
                var node = try block(id)
                budget -= node.bytes.count
                guard budget >= 0 else { return [:] }
                let last = try node.number(), records = try node.number()
                if last != 0 { pending.append((last, depth + 1)) }
                for _ in 0..<records {
                    if last != 0 { pending.append((try node.number(), depth + 1)) }
                    guard pending.count <= count else { return [:] }
                    let item = try node.text()
                    let key = try node.code()
                    switch try node.code() {
                    case "ustr":
                        let value = try node.text()
                        guard wanted.contains(item) else { continue }
                        if key == "ptbL", folders.updateValue(value, forKey: item) != nil { return [:] }
                        if key == "ptbN", names.updateValue(value, forKey: item) != nil { return [:] }
                    case "bool": _ = try node.take(1)
                    case "long", "shor", "type": _ = try node.take(4)
                    case "comp", "dutc": _ = try node.take(8)
                    case "blob":
                        let size = try node.number()
                        _ = try node.take(size)
                    default: return [:]
                    }
                }
            }
            var results: [String: URL] = [:]
            for (item, folder) in folders {
                guard let name = names[item], !folder.isEmpty, !name.contains("/") else { continue }
                let parts = folder.split(separator: "/").map(String.init) + [name]
                guard
                    parts.allSatisfy({ part in
                        !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 255
                            && !part.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
                    })
                else { continue }
                let path = "/" + parts.joined(separator: "/")
                guard path.utf8.count < PATH_MAX else { continue }
                results[item] = URL(fileURLWithPath: path, isDirectory: false)
            }
            return results
        } catch { return [:] }
    }
}

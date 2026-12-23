import Darwin
import Foundation
import PorpoiseCore

struct ContentScanResult: Sendable {
    let snippet: String?
    let skipReason: String?
    var version: ContentVersion? = nil

    static let empty = Self(snippet: nil, skipReason: nil)
    static func skipped(_ reason: String) -> Self { Self(snippet: nil, skipReason: reason) }
}

enum ContentScanner {
    static func physicalPath(_ path: String) -> String {
        path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    // Called only for regular text files on workers with materialization disabled.
    struct SmallText {
        let query: String
        let pattern: Bool
        let lower: UInt8?
        init(query: String, pattern: Bool) {
            self.query = query
            self.pattern = pattern
            let prefix = pattern ? ContentSearch.requiredLiteral(query) : query
            lower = prefix.utf8.first.flatMap { (97...122).contains($0 | 32) ? $0 | 32 : nil }
        }

        static func openFile(directory: Int32, name: String) -> Int32 {
            openat(directory, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }

        func scan(
            directory: Int32, name: String, path: String, info: stat,
            buffer: UnsafeMutableRawBufferPointer, cancelled: () -> Bool
        ) -> ContentScanResult {
            let fd = Self.openFile(directory: directory, name: name)
            guard fd >= 0 else { return .skipped("Cannot open file") }
            defer { close(fd) }
            var current = stat()
            guard fstat(fd, &current) == 0, ContentVersion(info).matches(current) else {
                return .skipped("File changed before reading")
            }
            return scan(fd: fd, path: path, info: current, buffer: buffer, cancelled: cancelled)
        }

        // info is from this open descriptor. The caller owns its lifetime.
        func scan(
            fd: Int32, path: @autoclosure () -> String, info: stat,
            buffer: UnsafeMutableRawBufferPointer, direct: Bool = false,
            cancelled: () -> Bool
        ) -> ContentScanResult {
            var current = stat()
            let size = Int(info.st_size)
            let version = ContentVersion(info)
            var n: Int
            // For a direct search a single read through EOF can establish a
            // miss without a second metadata lookup. Request one extra byte
            // to detect growth. Indexed reads still validate the posting stamp.
            let checkEOF = direct && size < buffer.count
            let count = checkEOF ? size + 1 : size
            repeat { n = Darwin.read(fd, buffer.baseAddress!, count) } while n < 0 && errno == EINTR && !cancelled()
            guard n >= 0 else { return .skipped("Short or failed read") }
            guard n <= size else { return .skipped("File changed while reading") }
            let result: ContentScanResult
            if n == size && excludes(buffer, size: size) {
                if checkEOF { return .empty }
                result = .empty
            } else {
                // Replay the prefix already read, including on short reads.
                result = StreamingText.scan(size: info.st_size, query: query, regex: pattern, cancelled: cancelled) { offset, dest in
                    if offset < n {
                        let count = min(n - Int(offset), dest.count)
                        dest.baseAddress!.copyMemory(from: buffer.baseAddress! + Int(offset), byteCount: count)
                        return count
                    }
                    var count: Int
                    repeat { count = pread(fd, dest.baseAddress!, dest.count, offset) } while count < 0 && errno == EINTR && !cancelled()
                    return count
                }
            }
            guard fstat(fd, &current) == 0, version.matches(current) else { return .skipped("File changed while reading") }
            guard result.snippet != nil else { return result }
            guard !cancelled(), version.isCurrent(path()) else { return .skipped("File changed while reading") }
            return ContentScanResult(snippet: result.snippet, skipReason: nil, version: version)
        }

        private func excludes(_ buffer: UnsafeMutableRawBufferPointer, size: Int) -> Bool {
            guard let lower, let base = buffer.baseAddress,
                memchr(base, Int32(lower), size) == nil,
                memchr(base, Int32(lower - 32), size) == nil
            else { return false }
            // Skip words of printable ASCII together. Check control bytes
            // against StreamingText's binary rule, including CR/LF records.
            var offset = 0
            while offset + 8 <= size {
                let word = buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                if (word | (word &- 0x2020202020202020)) & 0x8080808080808080 != 0 { break }
                offset += 8
            }
            for byte in buffer[offset..<size] where byte >= 128 || byte < 9 || (14...26).contains(byte) { return false }
            return true
        }
    }

    static func scan(_ url: URL, query: String, regex: Bool, reader: DocumentReader.Selection = .installed, cancelled: () -> Bool)
        -> ContentScanResult
    {
        guard !cancelled() else { return .empty }
        guard !Thread.isMainThread, url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
            !url.path.utf8.contains(0), !url.lastPathComponent.hasSuffix(".icloud")
        else { return .skipped("Requires a local file on a worker thread") }

        // Cover the race between checking SF_DATALESS and opening or reading a placeholder.
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(policy, scope)
        guard previous >= 0, setiopolicy_np(policy, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { return .skipped("Cannot disable cloud downloads") }
        defer { _ = setiopolicy_np(policy, scope, previous & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK) }

        // Foundation can retain Darwin's /var and /tmp aliases even after
        // resolving a temporary URL. Use their physical spellings as SearchIndex
        // does, without resolving any caller-controlled symlink in the path.
        let physical = physicalPath(url.path)
        let result = read(physical, query: query, regex: regex, reader: reader, cancelled: cancelled)
        // Keep the generation check after the last caller callback on success.
        return result.skipReason != nil && cancelled() ? .empty : result
    }

    private static func read(_ path: String, query: String, regex: Bool, reader: DocumentReader.Selection, cancelled: () -> Bool) -> ContentScanResult
    {
        var original = stat()
        guard fstatat(AT_FDCWD, path, &original, AT_SYMLINK_NOFOLLOW_ANY) == 0,
            original.st_mode & S_IFMT == S_IFREG, original.st_flags & LocalIndexPolicy.dataless == 0,
            original.st_size >= 0
        else { return .skipped("Unavailable or unsafe file") }

        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return .skipped("Cannot open file") }
        defer { close(fd) }
        let version = ContentVersion(original)
        var current = stat()
        guard fstat(fd, &current) == 0, version.matches(current) else { return .skipped("File changed before reading") }

        func readBytes(_ offset: Int64, _ buffer: UnsafeMutableRawBufferPointer) -> Int {
            while true {
                let count = pread(fd, buffer.baseAddress!, buffer.count, offset)
                if count >= 0 || errno != EINTR || cancelled() { return count }
            }
        }
        let result: ContentScanResult
        let ext = (path as NSString).pathExtension.lowercased()
        if DocumentText.extensions.contains(ext) {
            result = DocumentText.scan(
                fd: fd, size: original.st_size, ext: ext, reader: reader,
                query: query, regex: regex, cancelled: cancelled, read: readBytes)
        } else {
            result = StreamingText.scan(
                size: original.st_size, query: query, regex: regex,
                cancelled: cancelled, read: readBytes)
        }
        guard !cancelled() else { return .empty }
        guard fstat(fd, &current) == 0, version.matches(current),
            fstatat(AT_FDCWD, path, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0, version.matches(current)
        else { return .skipped("File changed while reading") }
        var checked = result
        if result.snippet != nil { checked.version = version }
        return checked
    }
}

typealias ContentVersion = NameIndex.BodyStamp

extension NameIndex.BodyStamp {
    func isCurrent(_ path: String) -> Bool {
        var current = stat()
        return fstatat(AT_FDCWD, path, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0 && matches(current)
    }

    func matches(_ current: stat) -> Bool { self == Self(current) }
}

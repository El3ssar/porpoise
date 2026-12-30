import Foundation

/// One durable operation owner for a content-store partial. Reads the old provider UUID-only sidecars.
struct CloudOperationSidecar {
    private struct Record: Codable {
        var version = 1
        var operation: UUID
        var partial: URL
        var account: String
        var item: String?
        var revision: String?
    }
    private static let lock = NSLock()
    let partial: URL
    let account: String
    let legacy: URL
    var item: CloudRemoteItem?
    private var url: URL { partial.appendingPathExtension("cloud-operation") }
    private static func canonicalPath(_ url: URL) -> String {
        let normalized = url.standardizedFileURL
        // The partial itself may not exist yet (or may already have moved into the store).
        return normalized.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(normalized.lastPathComponent).path
    }
    func existing() throws -> UUID? { try Self.lock.withLock { try read() } }
    private func read() throws -> UUID? {
        let old = try legacyOwner()
        if try exists(url) {
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
            // Directory enumeration can resolve the staging root's aliases (/var becomes /private/var).
            // Bind to the same canonical path while accepting both current and legacy URL spellings.
            guard record.version == 1, old == nil || old == record.operation,
                Self.canonicalPath(record.partial) == Self.canonicalPath(partial),
                record.account == account,
                item == nil || (record.item == item?.ref.item && record.revision == item?.revision)
            else { throw CloudContentError.changed }
            return record.operation
        }
        return old
    }
    private func exists(_ path: URL) throws -> Bool {
        var info = stat()
        if lstat(path.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw CloudContentError.changed }
        return true
    }
    private func legacyOwner() throws -> UUID? {
        guard try exists(legacy) else { return nil }
        return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: legacy))
    }
    func operation() throws -> UUID {
        try Self.lock.withLock {
            let id = try read() ?? UUID()
            if try exists(url) { return id }
            let record = Record(operation: id, partial: partial, account: account, item: item?.ref.item, revision: item?.revision)
            let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try JSONEncoder().encode(record).write(to: temporary, options: .withoutOverwriting)
            defer { _ = unlink(temporary.path) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            let handle = try FileHandle(forWritingTo: temporary); try handle.synchronize(); try handle.close()
            guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw CloudContentError.changed }
            let fd = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY)
            guard fd >= 0 else { throw POSIXError(.EIO) }; defer { close(fd) }
            guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
            if try legacyOwner() == id { try removeFile(legacy) }
            return id
        }
    }
    private func removeFile(_ path: URL) throws {
        guard unlink(path.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    func remove(expected: UUID? = nil) throws {
        try Self.lock.withLock {
            let current = try read()
            if let expected, current != expected { throw CloudContentError.changed }
            guard current != nil else { return }
            if try exists(legacy) { try removeFile(legacy) }
            if try exists(url) { try removeFile(url) }
        }
    }
}

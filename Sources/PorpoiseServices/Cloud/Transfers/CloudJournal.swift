import Darwin
import Foundation

public enum CloudJournalError: Error { case busy, invalidRecord }
public protocol CloudJournalRecord: Codable, Sendable {
    var operationID: UUID { get }
    var version: Int { get }
}

/// Provider-independent operation ownership and atomic, fsynced recovery records. Secrets never belong in a record.
public final class CloudJournal<Record: CloudJournalRecord>: @unchecked Sendable {
    #if DEBUG
    var afterReplace: ((Record, URL) throws -> Void)?
    #endif
    public let folder: URL
    private let lock = NSLock()
    private var active: Set<UUID> = []
    public init(folder: URL) { self.folder = folder }
    public func claim(_ id: UUID) throws {
        try lock.withLock { guard active.insert(id).inserted else { throw CloudJournalError.busy } }
    }
    public func release(_ id: UUID) { _ = lock.withLock { active.remove(id) } }
    public func partial(_ id: UUID) -> URL {
        folder.appendingPathComponent("Downloads").appendingPathComponent(id.uuidString + ".part")
    }
    private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
    /// One review is tied to both the contents and the file that supplied them.
    struct Snapshot: Sendable {
        let record: Record
        fileprivate let owner: ObjectIdentifier
        fileprivate let bytes: Data
        fileprivate let generation: String
    }

    private func read(_ id: UUID) throws -> Snapshot? {
        let path = url(id).path
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        func stamp(_ info: stat) -> String {
            String(info.st_dev) + ":" + JobJournal.Fingerprint.metadata(info)
        }
        var before = stat(), after = stat(), current = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
            let bytes = try file.readToEnd(), bytes.count == before.st_size,
            fstat(fd, &after) == 0, lstat(path, &current) == 0,
            stamp(before) == stamp(after), stamp(after) == stamp(current)
        else { throw CloudJournalError.invalidRecord }
        let record = try JSONDecoder().decode(Record.self, from: bytes)
        guard record.version == 1, record.operationID == id else { throw CloudJournalError.invalidRecord }
        // The API permits untagged typed responses. A durable completion must
        // retain the explicit tag written by our encoder, never infer it.
        if let job = record as? DropboxOperation, job.phase == "done",
            job.kind == "upload" || job.kind == "files/move_v2"
        {
            let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            guard let tag = (raw?["result"] as? [String: Any])?[".tag"] as? String,
                tag == "file" || (job.kind == "files/move_v2" && tag == "folder")
            else { throw CloudJournalError.invalidRecord }
        }
        return Snapshot(record: record, owner: ObjectIdentifier(self), bytes: bytes, generation: stamp(before))
    }

    func snapshot(_ id: UUID) throws -> Snapshot? {
        try lock.withLock { try read(id) }
    }

    public func load(_ id: UUID) throws -> Record? {
        try snapshot(id)?.record
    }

    private func matches(_ snapshot: Snapshot) throws -> Bool {
        guard snapshot.owner == ObjectIdentifier(self),
            let current = try read(snapshot.record.operationID)
        else { return false }
        return snapshot.generation == current.generation && snapshot.bytes == current.bytes
    }

    func unchanged(_ snapshot: Snapshot) throws -> Bool {
        try lock.withLock { try matches(snapshot) }
    }

    func replace(_ snapshot: Snapshot, with record: Record) throws {
        let bytes = try JSONEncoder().encode(record)
        try lock.withLock {
            let id = record.operationID
            guard !active.contains(id) else { throw CloudJournalError.busy }
            guard snapshot.record.operationID == id, try matches(snapshot) else { throw CloudJournalError.invalidRecord }
            try write(record, bytes: bytes)
        }
    }

    public func save(_ record: Record) throws {
        try lock.withLock { try write(record, bytes: JSONEncoder().encode(record)) }
    }

    private func write(_ record: Record, bytes: Data) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: url(record.operationID), options: .atomic)
        #if DEBUG
        try afterReplace?(record, url(record.operationID))
        #endif
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url(record.operationID).path)
        let handle = try FileHandle(forWritingTo: url(record.operationID))
        defer { try? handle.close() }
        try handle.synchronize()
        let fd = open(folder.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
    }

    /// Forgets a record (sign-out: nothing of the account stays).
    public func remove(_ id: UUID) throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url(id).path) else { return }
            try FileManager.default.removeItem(at: url(id))
            let fd = open(folder.path, O_RDONLY)
            guard fd >= 0 else { throw POSIXError(.EIO) }; defer { close(fd) }
            guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
        }
    }
    func snapshots() throws -> [Snapshot] {
        try lock.withLock {
            let files: [URL]
            do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } catch
                where CloudMetadataOwnership.missing(error)
            { return [] }
            return try files.filter { $0.pathExtension == "json" }.map { file in
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                    file.lastPathComponent == url(id).lastPathComponent,
                    let item = try read(id)
                else { throw CloudJournalError.invalidRecord }
                return item
            }
        }
    }

    public func all() throws -> [Record] {
        try snapshots().map(\.record)
    }
}

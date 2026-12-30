import Foundation
import PorpoiseCore

protocol CloudStagedDownloadRecord: CloudRangeDownloadRecord {
    var stagedURL: URL? { get set }
    var stagedComplete: Bool { get set }
    mutating func beginDownload()
}
protocol CloudStagedDownloadJournal: Sendable {
    associatedtype Record: CloudStagedDownloadRecord
    var folder: URL { get }
    func claim(_ id: UUID) throws
    func release(_ id: UUID)
    func load(_ id: UUID) throws -> Record?
    func save(_ record: Record) throws
    func partial(_ id: UUID) -> URL
    func remove(_ id: UUID) throws
}

/// Owns private bytes and durable checkpoints; providers supply identity, transport and final revision checks.
enum CloudStagedDownload {
    /// A transport interruption can leave durable ranges worth resuming. A complete
    /// but unverified response must be fetched again, even if its length matches.
    static func canResume<J: CloudStagedDownloadJournal>(
        _ operation: UUID, journal: J, total: Int64?, after error: Error
    ) -> Bool {
        guard
            error is URLError || (error as? DriveError) == .offline || (error as? DropboxError) == .offline
                || (error as? CloudContentError) == .offline || (error as? OneDriveError) == .offline,
            let total, let record = try? journal.load(operation), !record.stagedComplete,
            record.offset > 0, record.offset < total
        else { return false }
        return true
    }

    /// A caller with no recovery contract owns its temporary operation until the consumed copy is published.
    static func consume<J: CloudStagedDownloadJournal, Value>(
        journal: J, download: (UUID) async throws -> URL, using consume: (URL) throws -> Value
    ) async throws -> Value {
        let operation = UUID()

        do {
            let partial = try await download(operation)
            let value = try consume(partial)
            try discard(operation, journal: journal); return value
        } catch {
            try? discard(operation, journal: journal); throw error
        }
    }
    static func discard<J: CloudStagedDownloadJournal>(_ operation: UUID, journal: J) throws {
        try journal.claim(operation); defer { journal.release(operation) }
        guard let record = try journal.load(operation) else { return }
        let partial = journal.partial(operation)
        guard record.stagedURL == nil || record.stagedURL == partial else { throw CloudTransferError.sourceChanged }
        try removeOwned(partial, fingerprint: record.fingerprint)
        try journal.remove(operation)
    }
    /// A crash after publication into the offline store's partial must not cause another media request.
    static func reuseVerified(
        _ item: CloudRemoteItem, sidecar: CloudOperationSidecar, changed: Error,
        refresh: () async throws -> CloudRemoteItem
    ) async throws -> Bool {
        let partial = sidecar.partial
        guard let prior = JobJournal.Fingerprint(partial) else { return false }
        let owner = try sidecar.existing()
        guard item.export == nil, let checksum = item.checksum, let size = item.size,
            prior.size == size, isPrivateFile(partial), try checksum.verify(partial)
        else { throw changed }
        let fresh = try await refresh()
        guard fresh.ref == item.ref, fresh.revision == item.revision, fresh.checksum == item.checksum, fresh.size == size else {
            throw CloudContentError.changed
        }
        guard isPrivateFile(partial), JobJournal.Fingerprint(partial) == prior, try sidecar.existing() == owner else { throw changed }
        if let owner { try sidecar.remove(expected: owner) }
        return true
    }

    /// The transfer released its journal claim before the caller's final checkpoint.
    /// Reclaim it, bind both ends to this operation and publish without replacing a late arrival.
    static func publish<J: CloudStagedDownloadJournal>(
        _ staging: URL, operation: UUID, sidecar: CloudOperationSidecar, journal: J, changed: Error,
        matches: (J.Record) -> Bool
    ) throws {
        try journal.claim(operation); defer { journal.release(operation) }
        guard try sidecar.existing() == operation, let record = try journal.load(operation), matches(record), record.stagedComplete,
            staging == journal.partial(operation), record.stagedURL == staging, let expected = record.fingerprint,
            isPrivateFile(staging), JobJournal.Fingerprint(staging) == expected
        else { throw changed }
        guard renamex_np(staging.path, sidecar.partial.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw changed }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try sidecar.remove(expected: operation)
        try journal.remove(operation)
    }

    static func isPrivateFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
    }
    static func removeOwned(_ partial: URL, fingerprint: JobJournal.Fingerprint?) throws {
        if !isPrivateFile(partial) {
            var info = stat()
            if lstat(partial.path, &info) != 0 && errno == ENOENT { return }
            throw CloudTransferError.sourceChanged
        }
        guard let fingerprint, JobJournal.Fingerprint(partial) == fingerprint else { throw CloudTransferError.sourceChanged }
        guard unlink(partial.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    enum Transfer {
        case binary(total: Int64, connections: Int, ranges: Bool)
        case data(load: () async throws -> Data)
    }
    typealias Fetch = (Range<Int64>?, @escaping CloudRangeDownload.Receive) async throws -> HTTPURLResponse
    static func run<J: CloudStagedDownloadJournal, File>(
        journal: J, operationID: UUID, context: CloudTransferContext, transfer: Transfer, checksum: CloudChecksum?,
        exactFingerprint: Bool = true,
        prepare: (J.Record?) throws -> J.Record, fetch: @escaping Fetch,
        verify: () async throws -> File, finish: (inout J.Record, File) -> Void
    ) async throws -> (URL, File) {
        try journal.claim(operationID); defer { journal.release(operationID) }
        let partial = journal.partial(operationID)
        var record = try prepare(journal.load(operationID))
        if record.stagedComplete {
            guard record.stagedURL == partial, isPrivateFile(partial), let expected = record.fingerprint, JobJournal.Fingerprint(partial) == expected
            else { throw CloudTransferError.sourceChanged }
            if let checksum, try !checksum.verify(partial) { throw CloudContentError.checksum }
            context.nonTransferred(record.offset)
            let file = try await verify()
            guard isPrivateFile(partial), JobJournal.Fingerprint(partial) == expected else { throw CloudTransferError.sourceChanged }
            return (partial, file)
        }
        try await context.checkpoint()
        try FileManager.default.createDirectory(
            at: partial.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: partial.path) {
            guard record.offset == 0, record.downloadRanges == nil, record.fingerprint == nil else { throw CloudTransferError.sourceChanged }
            let fd = Darwin.open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CloudTransferError.sourceChanged }
            defer { close(fd) }
            record.fingerprint = try checkedFingerprint(partial, fd: fd)
        } else if let expected = record.fingerprint {
            guard isPrivateFile(partial), let actual = JobJournal.Fingerprint(partial),
                exactFingerprint ? actual == expected : actual.inode == expected.inode
            else {
                throw CloudTransferError.sourceChanged
            }
            record.fingerprint = actual
        } else {
            throw CloudTransferError.sourceChanged
        }
        record.stagedURL = partial; record.beginDownload()
        try journal.save(record)
        switch transfer {
        case .binary(let total, let connections, let ranges):
            guard total >= 0 else { throw CloudTransferError.invalidResponse }
            if ranges || record.downloadRanges != nil {
                do {
                    record = try await CloudRangeDownload.run(
                        total: total, partial: partial, record: record, context: context,
                        maximumConnections: connections, save: { try journal.save($0) }, fetch: { range, receive in try await fetch(range, receive) })
                } catch is CloudSignedRange.IgnoredRange where checksum != nil {
                    // Range workers have joined and saved their last checkpoint. A 200 response cannot
                    // fill a slice. Retry once from zero under the same claim and full verification.
                    try await context.checkpoint()
                    guard let expected = record.fingerprint, let latest = try journal.load(operationID)?.fingerprint,
                        expected.inode == latest.inode, JobJournal.Fingerprint(partial) == latest
                    else { throw CloudTransferError.sourceChanged }
                    record.downloadRanges = nil; record.offset = 0; record.fingerprint = latest
                    try journal.save(record)
                    record = try await serial(
                        total: total, partial: partial, record: record, journal: journal, context: context, wholeFile: true, fetch: fetch)
                }
            } else {
                record = try await serial(total: total, partial: partial, record: record, journal: journal, context: context, fetch: fetch)
            }
        case .data(let load):
            let bytes = try await load()
            // The path could have been replaced while awaiting the export. Never truncate a substitute.
            guard let expected = record.fingerprint else { throw CloudTransferError.sourceChanged }
            let output = try openPartial(partial, expected: expected)
            defer { try? output.close() }
            try output.truncate(atOffset: 0); try output.write(contentsOf: bytes); try output.synchronize()
            // A failed remote revision check must leave an identifiable, unverified partial for cleanup.
            let staged = try checkedFingerprint(partial, fd: output.fileDescriptor)
            guard staged.size == Int64(bytes.count)
            else { throw CloudTransferError.sourceChanged }
            record.offset = staged.size; record.fingerprint = staged
            try journal.save(record)
        }
        guard let staged = record.fingerprint, isPrivateFile(partial), JobJournal.Fingerprint(partial) == staged else {
            throw CloudTransferError.sourceChanged
        }
        if let checksum, try !checksum.verify(partial) { throw CloudContentError.checksum }
        let file = try await verify()
        guard isPrivateFile(partial), JobJournal.Fingerprint(partial) == staged else { throw CloudTransferError.sourceChanged }
        record.stagedComplete = true
        finish(&record, file); try journal.save(record); context.progress(record.offset, record.offset)
        return (partial, file)
    }

    /// Never rebind a journal to a path substituted while the descriptor was open.
    static func checkedFingerprint(_ partial: URL, fd: Int32) throws -> JobJournal.Fingerprint {
        var opened = stat(), path = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, opened.st_nlink == 1,
            lstat(partial.path, &path) == 0, path.st_dev == opened.st_dev, path.st_ino == opened.st_ino,
            let result = JobJournal.Fingerprint(partial), result.inode == opened.st_ino, result.size == opened.st_size
        else { throw CloudTransferError.sourceChanged }
        return result
    }

    static func openPartial(_ partial: URL, expected: JobJournal.Fingerprint?) throws -> FileHandle {
        let fd = Darwin.open(partial.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let actual = try? checkedFingerprint(partial, fd: fd), expected == nil || actual == expected else {
            close(fd); throw CloudTransferError.sourceChanged
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func serial<J: CloudStagedDownloadJournal>(
        total: Int64, partial: URL, record: J.Record, journal: J, context: CloudTransferContext, wholeFile: Bool = false, fetch: @escaping Fetch
    ) async throws -> J.Record {
        var record = record
        guard let expected = record.fingerprint, expected.size >= record.offset else { throw CloudTransferError.sourceChanged }
        let output = try openPartial(partial, expected: expected); defer { try? output.close() }
        try output.truncate(atOffset: UInt64(record.offset)); try output.seek(toOffset: UInt64(record.offset))
        let start = record.offset, ranged = !wholeFile && (total >= 8 << 20 || record.offset > 0)
        var received = start, buffered = Data(), checkpointAt = Date(), progressAt = Date.distantPast
        context.nonTransferred(start)
        context.progress(received, total)
        do {
            if received < total {
                let response = try await fetch(ranged ? start..<total : nil) { data, response in
                    guard
                        ranged
                            ? response.statusCode == 206
                                && response.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(total - 1)/\(total)"
                            : response.statusCode == 200,
                        received + Int64(data.count) <= total
                    else { throw CloudTransferError.invalidResponse }
                    try await context.checkpoint(); buffered.append(data); received += Int64(data.count)
                    if buffered.count >= 1 << 20 { try output.write(contentsOf: buffered); buffered.removeAll(keepingCapacity: true) }
                    if received - record.offset >= 8 << 20 || Date().timeIntervalSince(checkpointAt) >= 2 {
                        try output.write(contentsOf: buffered); buffered.removeAll(keepingCapacity: true); try output.synchronize()
                        record.offset = received; record.fingerprint = try checkedFingerprint(partial, fd: output.fileDescriptor);
                        try journal.save(record);
                        checkpointAt = Date()
                    }
                    if received == total || Date().timeIntervalSince(progressAt) >= 0.1 { context.progress(received, total); progressAt = Date() }
                }
                guard response.statusCode == (ranged ? 206 : 200), received == total else { throw CloudTransferError.invalidResponse }
            }
        } catch {
            try output.truncate(atOffset: UInt64(record.offset)); try output.synchronize()
            record.fingerprint = try checkedFingerprint(partial, fd: output.fileDescriptor); try journal.save(record); throw error
        }
        try output.write(contentsOf: buffered); try output.synchronize()
        record.offset = received; record.fingerprint = try checkedFingerprint(partial, fd: output.fileDescriptor); try journal.save(record)
        return record
    }
}

extension CloudJournal: CloudStagedDownloadJournal where Record: CloudStagedDownloadRecord {}

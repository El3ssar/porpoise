import CryptoKit
import Foundation
import PorpoiseCore

struct DropboxRejection: Error {
    let subtype: String
}

public struct DropboxOperation: CloudRangeDownloadRecord {
    public var rejectionEvidence: String?
    var editIntent: CloudUploadIntent?
    public var version = 1
    public var operationID: UUID
    public var kind: String
    public var path: String
    public var destination: String?
    public var revision: String?
    public var hash: String?
    public var total: Int64 = 0
    public var offset: Int64 = 0
    public var proposedOffset: Int64?
    public var phase = "prepared"
    public var hasSession = false
    public var localURL: URL?
    public var fingerprint: JobJournal.Fingerprint?
    public var downloadRanges: [CloudDownloadRange]?
    public var result: DropboxItem?
    public init(operationID: UUID, kind: String, path: String) { self.operationID = operationID; self.kind = kind; self.path = path }
}

extension DropboxOperation {
    func validateUpload(local: URL, target: String, expected: String?) throws {
        guard kind == "upload", path == target, revision == expected, localURL == local,
            let actual = JobJournal.Fingerprint(local), fingerprint == actual, total == actual.size,
            hash == (try DropboxContentHash.hash(local)), offset >= 0, offset <= total,
            hasSession || (offset == 0 && proposedOffset == nil),
            phase == "done" || result == nil, phase == "conflict" || rejectionEvidence == nil
        else { throw CloudJournalError.invalidRecord }
        if let intent = editIntent {
            guard intent.snapshot == local, intent.destination == path, intent.expectedRevision == revision,
                intent.hash == hash
            else { throw CloudJournalError.invalidRecord }
        }
        switch phase {
        case "prepared":
            guard proposedOffset == nil else { throw CloudJournalError.invalidRecord }
        case "appending":
            guard hasSession, let proposal = proposedOffset, proposal > offset, proposal <= total else { throw CloudJournalError.invalidRecord }
        case "conflict", "done":
            guard hasSession, offset == total, proposedOffset == nil else { throw CloudJournalError.invalidRecord }
            if phase == "conflict" {
                guard let proof = rejectionEvidence,
                    ["file", "folder", "file_ancestor"].contains(where: { proof == "409:path:conflict:" + $0 })
                else { throw DropboxError.uncertain }
            } else {
                guard let result else { throw CloudJournalError.invalidRecord }
                try validateResult(result)
            }
        default: throw DropboxError.uncertain
        }
    }

    func validateResult(_ file: DropboxItem) throws {
        guard file.tag == "file", file.pathLower == path.lowercased(), file.pathDisplay == path,
            file.name == (path as NSString).lastPathComponent, file.size == total, file.contentHash == hash,
            file.rev?.isEmpty == false, !file.id.isEmpty
        else { throw DropboxError.invalidResponse }
        if let intent = editIntent {
            guard (file.id == intent.originalID) == (revision != nil) else { throw DropboxError.invalidResponse }
        }
    }
}

/// Provider convenience API; the neutral checksum implementation is also used by CloudOfflineStore.
public enum DropboxContentHash {
    public static func hash(_ url: URL) throws -> String { try CloudContentHash.dropbox(url) }
    static func hash(_ bytes: Data) -> String { CloudContentHash.dropbox(bytes) }
}

extension DropboxClient {
    /// Exact revision reads for both the shared range engine and the selection-owned streaming proxy.
    func stream(_ item: DropboxItem, range: Range<Int64>, receive: @escaping CloudRangeDownload.Receive) async throws -> HTTPURLResponse {
        guard item.tag == "file", item.isDownloadable != false, !item.id.isEmpty,
            let rev = item.rev, !rev.isEmpty, let total = item.size,
            !range.isEmpty, range.lowerBound >= 0, range.upperBound <= total
        else {
            throw DropboxError.invalidResponse
        }
        let request = try request("files/download", arguments: ["path": "rev:" + rev], content: true, range: range)
        do {
            let (_, response) = try await authorized.send(request, idempotent: true) { bytes, response in
                guard response.statusCode == 206, let header = response.value(forHTTPHeaderField: "Dropbox-API-Result"),
                    let data = header.data(using: .utf8), let actual = try? JSONDecoder().decode(DropboxItem.self, from: data),
                    actual.tag == "file", actual.id.utf8.elementsEqual(item.id.utf8),
                    actual.rev == rev, actual.contentHash == item.contentHash, actual.size == total
                else { throw DropboxError.sourceChanged }
                try await receive(bytes, response)
            }
            reached(nil); return response
        } catch { reached(error); throw error }
    }
    public func readRange(_ item: DropboxItem, range: Range<Int64>) async throws -> Data {
        guard range.count <= 1 << 20 else { throw DropboxError.invalidResponse }
        var output = Data()
        let response = try await stream(item, range: range) { bytes, response in
            guard response.value(forHTTPHeaderField: "Content-Range") == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(item.size!)",
                output.count + bytes.count <= range.count
            else { throw DropboxError.invalidResponse }
            output.append(bytes)
        }
        guard response.statusCode == 206, output.count == range.count else { throw DropboxError.invalidResponse }; return output
    }
    public func streamingPreview(_ item: DropboxItem, contentType: String) throws -> CloudStreamingPreview {
        guard item.tag == "file", item.isDownloadable != false, !item.id.isEmpty,
            let size = item.size, size >= 0, item.rev?.isEmpty == false
        else { throw DropboxError.invalidLocation }
        return try CloudStreamingPreview(size: size, contentType: contentType) { [weak self] range in
            guard let self else { throw CancellationError() }; return try await self.readRange(item, range: range)
        }
    }
    /// The caller publishes these verified staging bytes with its own no-overwrite destination policy.
    public func download(
        _ item: DropboxItem, operationID: UUID = UUID(), maximumConnections: Int = 8,
        context: CloudTransferContext = .init()
    ) async throws -> URL {
        guard item.tag == "file", item.isDownloadable != false, !item.id.isEmpty, let total = item.size, total >= 0,
            let rev = item.rev, !rev.isEmpty, let hash = item.contentHash, !hash.isEmpty
        else { throw DropboxError.invalidResponse }
        do {
            let (partial, _) = try await CloudStagedDownload.run(
                journal: journal, operationID: operationID, context: context,
                transfer: .binary(total: total, connections: total < 32 << 20 ? 1 : maximumConnections, ranges: true), checksum: .dropbox(hash),
                prepare: { existing in
                    var record = existing ?? DropboxOperation(operationID: operationID, kind: "download", path: item.id)
                    guard record.kind == "download", record.phase != "cancelled", record.path == item.id,
                        record.revision == nil || record.revision == rev, record.hash == nil || record.hash == hash
                    else { throw DropboxError.sourceChanged }
                    record.revision = rev; record.hash = hash; record.total = total; return record
                },
                fetch: { range, receive in
                    guard let range else { throw DropboxError.invalidResponse }
                    return try await self.stream(item, range: range, receive: receive)
                },
                verify: {
                    let fresh = try await self.metadata(item.id)
                    guard fresh.tag == "file", fresh.id.utf8.elementsEqual(item.id.utf8),
                        fresh.rev == rev, fresh.contentHash == hash, fresh.size == total
                    else { throw DropboxError.sourceChanged }
                    return fresh
                }, finish: { $0.result = $1 })
            return partial
        } catch CloudTransferError.sourceChanged { throw DropboxError.sourceChanged } catch CloudTransferError.invalidResponse {
            throw DropboxError.invalidResponse
        }
    }
    /// Session IDs stay in the credential store. No unconditional overwrite or autorename is ever attempted.
    public func upload(
        _ local: URL, to path: String, expectedRevision: String? = nil, operationID: UUID = UUID(),
        context: CloudTransferContext = .init()
    ) async throws -> DropboxItem {
        try await uploadSnapshot(local, to: path, expectedRevision: expectedRevision, operationID: operationID, context: context, intent: nil)
    }

    func uploadSnapshot(
        _ local: URL, to path: String, expectedRevision: String?, operationID: UUID,
        context: CloudTransferContext, intent: CloudUploadIntent?
    ) async throws -> DropboxItem {
        guard eligible() else { throw DropboxError.reconnect }
        try validateTarget(path)
        guard path.hasPrefix("/"), !path.contains("\0"), let fingerprint = JobJournal.Fingerprint(local),
            (try? local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else {
            throw DropboxError.invalidLocation
        }
        try journal.claim(operationID); defer { journal.release(operationID) }
        let hash = try DropboxContentHash.hash(local)
        let previous = try journal.load(operationID)
        var record = previous ?? DropboxOperation(operationID: operationID, kind: "upload", path: path)
        if previous == nil {
            record.revision = expectedRevision
        } else {
            try record.validateUpload(local: local, target: path, expected: expectedRevision)
            if let existing = record.editIntent {
                let engine = DropboxEditEngine(client: self)
                guard local == engine.snapshot(operationID) else { throw CloudJournalError.invalidRecord }
                // A caller and a modified journal can agree on the wrong file. The edit
                // owns the snapshot and destination independently of the transfer.
                let url = engine.directory.appendingPathComponent(existing.editID.uuidString + ".json")
                let edit = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: url))
                let pending = edit.uploadOperation == operationID && edit.uploadIntent == existing && edit.file.id == existing.originalID
                let confirmed = record.phase == "done" && edit.uploadOperation == nil && edit.file == record.result && edit.sentHash == existing.hash
                guard edit.id == existing.editID, pending || confirmed, intent == nil || intent == existing
                else { throw CloudJournalError.invalidRecord }
            }
        }
        if let intent { record.editIntent = intent }
        guard record.kind == "upload", record.path == path, record.revision == expectedRevision,
            record.fingerprint == nil || record.fingerprint == fingerprint, record.hash == nil || record.hash == hash
        else {
            throw DropboxError.sourceChanged
        }
        if record.phase == "done", let result = record.result {
            // A crash after journal replacement or a failed local cleanup leaves a
            // confirmed upload. Only the validated operation may retire its session.
            try? await tokens.removeSecret(operationID)
            context.nonTransferred(record.total)
            return result
        }
        if record.phase == "conflict" { throw DropboxError.conflict }
        guard record.phase != "committing", record.phase != "uncertain" else { throw DropboxError.uncertain }
        record.revision = expectedRevision; record.localURL = local; record.fingerprint = fingerprint
        record.total = fingerprint.size; record.hash = hash
        try journal.save(record); try await context.checkpoint()
        #if DEBUG
        if previous == nil { try interruptUpload?(self, operationID) }
        #endif
        if !record.hasSession {
            struct Started: Decodable { var session_id: String }
            let bytes = try await data("files/upload_session/start", arguments: ["close": false], content: true, body: Data())
            let started = try JSONDecoder().decode(Started.self, from: bytes)
            guard !started.session_id.isEmpty else { throw DropboxError.invalidResponse }
            try await tokens.saveSecret(started.session_id, id: operationID)
            record.hasSession = true; try journal.save(record)
        }
        guard let session = try await tokens.secret(operationID) else { throw DropboxError.uncertain }
        if record.phase == "appending" {
            do {
                _ = try await data(
                    "files/upload_session/append_v2", arguments: ["cursor": ["session_id": session, "offset": record.offset]], content: true,
                    body: Data())
            } catch DropboxError.offset(let offset) {
                guard offset >= record.offset, offset <= (record.proposedOffset ?? record.offset), offset <= record.total else {
                    throw DropboxError.invalidResponse
                }
                record.offset = offset
            }
            record.phase = "prepared"; record.proposedOffset = nil; try journal.save(record)
        }
        let input = try FileHandle(forReadingFrom: local); defer { try? input.close() }
        context.nonTransferred(record.offset)
        while record.offset < record.total {
            try await context.checkpoint()
            guard JobJournal.Fingerprint(local) == fingerprint else { throw DropboxError.sourceChanged }
            try input.seek(toOffset: UInt64(record.offset))
            let bytes = try input.read(upToCount: Int(min(8 << 20, record.total - record.offset))) ?? Data()
            guard !bytes.isEmpty else { throw DropboxError.sourceChanged }
            record.phase = "appending"; record.proposedOffset = record.offset + Int64(bytes.count); try journal.save(record)
            _ = try await data(
                "files/upload_session/append_v2",
                arguments: [
                    "cursor": ["session_id": session, "offset": record.offset],
                    "content_hash": DropboxContentHash.hash(bytes),
                ], content: true, body: bytes)
            record.offset += Int64(bytes.count); record.phase = "prepared"; record.proposedOffset = nil
            try journal.save(record); context.progress(record.offset, record.total)
        }
        try await context.checkpoint()
        guard JobJournal.Fingerprint(local) == fingerprint, try DropboxContentHash.hash(local) == hash else { throw DropboxError.sourceChanged }
        var commit: [String: Any] = ["path": path, "autorename": false, "strict_conflict": true]
        commit["mode"] = expectedRevision.map { [".tag": "update", "update": $0] } ?? [".tag": "add"]
        record.phase = "committing"; try journal.save(record)
        let result: DropboxItem
        do {
            let bytes = try await Self.$uploading.withValue(operationID) {
                try await data(
                    "files/upload_session/finish",
                    arguments: [
                        "cursor": ["session_id": session, "offset": record.offset],
                        "commit": commit, "content_hash": DropboxContentHash.hash(Data()),
                    ], content: true, body: Data())
            }
            result = try JSONDecoder().decode(DropboxItem.self, from: bytes)
            try record.validateResult(result)
        } catch let rejection as DropboxRejection {
            record.phase = "conflict"
            record.rejectionEvidence = "409:path:conflict:" + rejection.subtype
            try journal.save(record)
            throw DropboxError.conflict
        } catch {
            record.phase = "uncertain"
            try journal.save(record); throw error
        }
        // The commit has succeeded. Neither persistence nor session cleanup
        // can turn its evidence into a rejection or an uncertain response.
        record.phase = "done"
        record.result = result
        try journal.save(record)
        try? await tokens.removeSecret(operationID)
        metadataCache.remember([result]); metadataCache.invalidate()
        return result
    }
}

extension DropboxOperation: CloudStagedDownloadRecord {
    var stagedURL: URL? {
        get { localURL }
        set { localURL = newValue }
    }
    var stagedComplete: Bool {
        get { phase == "done" }
        set { if newValue { phase = "done" } }
    }
    mutating func beginDownload() {}
}

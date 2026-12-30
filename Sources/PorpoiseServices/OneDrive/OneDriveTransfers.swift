import Foundation
import PorpoiseCore

public struct OneDriveOperation: CloudRangeDownloadRecord {
    public var version = 1
    public var operationID: UUID
    public var kind: String
    /// The item (download, replace, mutations) or the parent folder (a new upload, a new folder).
    public var path: String
    /// The new name, for operations that create or rename.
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
    public var result: OneDriveItem?
    /// Upload receipts can authorize a subsequent move-source deletion. Never accept size alone.
    func verifiedUpload(_ item: OneDriveItem, driveID: String) -> Bool {
        guard item.canDownload, !item.id.isEmpty, item.driveID == driveID, item.name == destination, item.size == total,
            let hash, !hash.isEmpty, item.quickXorHash == hash, item.revision?.isEmpty == false
        else { return false }
        switch kind {
        case "upload": return path.isEmpty ? item.parentID != nil : item.parentID == path
        case "replace": return item.id == path
        default: return false
        }
    }

    public init(operationID: UUID, kind: String, path: String) { self.operationID = operationID; self.kind = kind; self.path = path }
}

public enum OneDriveContentHash {
    public static func hash(_ url: URL) throws -> String { try CloudContentHash.quickXor(url) }
    static func hash(_ bytes: Data) -> String { CloudContentHash.quickXor(bytes) }
}

/// Upload-session chunks: a multiple of 320 KiB, as Graph requires, and well under its 60 MiB limit.
/// https://learn.microsoft.com/graph/api/driveitem-createuploadsession
let oneDriveChunk = 32 * 320 * 1024

extension OneDriveClient {
    /// A pre-authenticated download URL for `item` at its revision. It's a bearer capability: kept in memory only.
    func downloadLink(_ item: OneDriveItem, renew: Bool = false) async throws -> URL {
        try requireRegistration()
        let key = CloudDownloadLinks.Key(id: item.id, revision: item.revision, size: item.size, checksum: item.quickXorHash)
        if !renew, let cached = links.url(key) { return cached }
        struct Linked: Decodable {
            var url: String?
            enum CodingKeys: String, CodingKey { case url = "@microsoft.graph.downloadUrl" }
        }
        let (data, _) = try await send(request(graph(itemPath(item.id))), idempotent: true)
        let fresh = try JSONDecoder().decode(OneDriveItem.self, from: data)
        guard fresh.id == item.id, fresh.revision == item.revision, fresh.size == item.size, fresh.quickXorHash == item.quickXorHash else {
            throw OneDriveError.sourceChanged
        }
        guard let raw = try JSONDecoder().decode(Linked.self, from: data).url, let url = URL(string: raw),
            configuration.permitsCapability(url)
        else { throw OneDriveError.invalidResponse }
        links.keep(url, for: key); return url
    }

    private func signedRange(_ item: OneDriveItem) -> CloudSignedRange {
        CloudSignedRange(
            http: http, total: item.canDownload ? item.size : nil,
            invalidResponse: OneDriveError.invalidResponse, httpError: { OneDriveError.http($0) },
            resolve: { try await self.downloadLink(item, renew: $0) }, wait: retryWait, reached: { self.reached($0) })
    }

    public func readRange(_ item: OneDriveItem, range: Range<Int64>) async throws -> Data {
        try await signedRange(item).read(range)
    }

    public func streamingPreview(_ item: OneDriveItem, contentType: String) throws -> CloudStreamingPreview {
        guard item.canDownload, let size = item.size, item.revision != nil else { throw OneDriveError.invalidLocation }
        return try CloudStreamingPreview(size: size, contentType: contentType) { [weak self] range in
            guard let self else { throw CancellationError() }; return try await self.readRange(item, range: range)
        }
    }
    /// The caller publishes these verified staging bytes with its own no-overwrite destination policy.
    public func download(
        _ item: OneDriveItem, operationID: UUID = UUID(), maximumConnections: Int = 8, context: CloudTransferContext = .init()
    ) async throws -> URL {
        guard item.canDownload, let total = item.size, total >= 0, let revision = item.revision, let hash = item.quickXorHash else {
            throw OneDriveError.invalidResponse
        }
        do {
            let (partial, _) = try await CloudStagedDownload.run(
                journal: journal, operationID: operationID, context: context,
                transfer: .binary(total: total, connections: total < 32 << 20 ? 1 : maximumConnections, ranges: true),
                checksum: .quickXor(hash),
                prepare: { existing in
                    var record = existing ?? OneDriveOperation(operationID: operationID, kind: "download", path: item.id)
                    guard record.kind == "download", record.phase != "cancelled", record.path == item.id,
                        record.revision == nil || record.revision == revision, record.hash == nil || record.hash == hash
                    else { throw OneDriveError.sourceChanged }
                    record.revision = revision; record.hash = hash; record.total = total; return record
                },
                fetch: { range, receive in
                    try await self.signedRange(item).stream(range, allowWholeFile: true, receive: receive)
                },
                verify: {
                    let fresh = try await self.metadata(item.id)
                    guard fresh.revision == revision, fresh.quickXorHash == hash, fresh.size == total else { throw OneDriveError.sourceChanged }
                    return fresh
                }, finish: { $0.result = $1 })
            return partial
        } catch CloudTransferError.sourceChanged { throw OneDriveError.sourceChanged } catch CloudTransferError.invalidResponse {
            throw OneDriveError.invalidResponse
        }
    }

    /// Uploads `local` as a new item `name` in `parentID`, or over `replacing` at its revision (If-Match). The session's
    /// upload URL is a secret: it stays in the credential store. A new name never replaces what's there
    /// (conflictBehavior=fail), and a lost final response is never sent again.
    public func upload(
        _ local: URL, to parentID: String, named name: String, replacing: OneDriveItem? = nil, operationID: UUID = UUID(),
        context: CloudTransferContext = .init()
    ) async throws -> OneDriveItem {
        try Self.validateName(name)
        guard let fingerprint = JobJournal.Fingerprint(local), (try? local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw OneDriveError.invalidLocation }
        let tag = try replacing.map { try mutationTag($0) }
        if let replacing {
            guard replacing.canDownload, replacing.name == name else { throw OneDriveError.invalidLocation }
            if parentID.isEmpty && rootID == nil { _ = try await metadata("") }
            guard replacing.parentID == (parentID.isEmpty ? rootID : parentID) else { throw OneDriveError.sourceChanged }
        }
        try journal.claim(operationID); defer { journal.release(operationID) }
        let hash = try OneDriveContentHash.hash(local)
        let target = replacing?.id ?? parentID
        let previous = try journal.load(operationID)
        var record = previous ?? OneDriveOperation(operationID: operationID, kind: replacing == nil ? "upload" : "replace", path: target)
        if previous == nil { record.revision = tag; record.destination = name }
        guard record.kind == (replacing == nil ? "upload" : "replace"), record.path == target, record.destination == name,
            record.revision == tag, record.fingerprint == nil || record.fingerprint == fingerprint,
            record.hash == nil || record.hash == hash
        else { throw OneDriveError.sourceChanged }
        if record.phase == "done" {
            guard let result = record.result, record.verifiedUpload(result, driveID: driveID) else { throw OneDriveError.uncertain }
            context.nonTransferred(record.total); return result
        }
        if record.phase == "conflict" { throw OneDriveError.conflict }
        guard record.phase != "committing", record.phase != "uncertain" else { throw OneDriveError.uncertain }
        record.localURL = local; record.fingerprint = fingerprint; record.total = fingerprint.size; record.hash = hash
        try journal.save(record); try await context.checkpoint()
        let conflict = ["@microsoft.graph.conflictBehavior": replacing == nil ? "fail" : "replace"]
        let precondition = tag.map { ["If-Match": $0] } ?? [:]

        func finish(_ attempt: () async throws -> (Data, HTTPURLResponse)) async throws -> OneDriveItem {
            record.phase = "committing"; try journal.save(record)
            do {
                let (data, response) = try await attempt()
                try Self.check(data, response)
                guard [200, 201].contains(response.statusCode) else { throw OneDriveError.invalidResponse }
                var result = try JSONDecoder().decode(OneDriveItem.self, from: data)
                if result.driveID == nil { result.driveID = driveID }
                guard !result.id.isEmpty, result.driveID == driveID, !result.isShortcut else { throw OneDriveError.invalidResponse }
                // Graph can omit hashes from the commit response. Read metadata once before failing closed.
                if result.quickXorHash == nil || result.revision == nil || result.parentID == nil {
                    let committedID = result.id
                    result = try await metadata(committedID)
                    guard result.id == committedID else { throw OneDriveError.invalidResponse }
                }
                if parentID.isEmpty && rootID == nil { _ = try await metadata("") }
                guard record.verifiedUpload(result, driveID: driveID), result.parentID == (parentID.isEmpty ? rootID : parentID)
                else { throw OneDriveError.invalidResponse }
                record.result = result; record.phase = "done"; try journal.save(record)
                if record.hasSession { try await tokens.removeSecret(operationID) }
                metadataCache.remember([result]); metadataCache.invalidate(); return result
            } catch {
                record.phase = (error as? OneDriveError) == .conflict ? "conflict" : "uncertain"
                try journal.save(record); throw error
            }
        }
        // Graph refuses empty upload sessions: an empty file is one PUT.
        if record.total == 0 {
            let path = replacing.map { itemPath($0.id) + "/content" } ?? itemPath(parentID) + ":/" + oneDriveEscape(name) + ":/content"
            var put = try request(
                graph(path, query: replacing == nil ? [.init(name: "@microsoft.graph.conflictBehavior", value: "fail")] : []), method: "PUT",
                headers: precondition)
            put.httpBody = Data(); put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return try await finish { try await send(put, idempotent: false) }
        }
        for _ in 0..<2 {
            if !record.hasSession {
                struct Session: Decodable { var uploadUrl: String }
                let path =
                    replacing.map { itemPath($0.id) + "/createUploadSession" }
                    ?? itemPath(parentID) + ":/" + oneDriveEscape(name) + ":/createUploadSession"
                let (data, _) = try await send(
                    request(graph(path), method: "POST", json: ["item": conflict], headers: precondition), idempotent: false)
                let session = try JSONDecoder().decode(Session.self, from: data)
                guard let url = URL(string: session.uploadUrl), configuration.permitsCapability(url) else {
                    throw OneDriveError.invalidResponse
                }
                try await tokens.saveSecret(session.uploadUrl, id: operationID)
                record.hasSession = true; record.offset = 0; record.proposedOffset = nil; record.phase = "prepared"; try journal.save(record)
            }
            guard let raw = try await tokens.secret(operationID), let session = URL(string: raw), configuration.permitsCapability(session) else {
                throw OneDriveError.uncertain
            }
            if record.phase == "appending" {
                // A chunk's answer was lost: the session says what it has.
                struct Status: Decodable { var nextExpectedRanges: [String]? }
                try requireRegistration()
                let (data, response) = try await http.withoutRedirects.response(URLRequest(url: session))
                if response.statusCode == 404 {
                    try await tokens.removeSecret(operationID); record.hasSession = false; continue
                }
                try Self.check(data, response)
                let next = try JSONDecoder().decode(Status.self, from: data).nextExpectedRanges?.first
                guard let start = next?.split(separator: "-").first.flatMap({ Int64($0) }), start >= record.offset,
                    start <= (record.proposedOffset ?? record.offset), start < record.total
                else { throw OneDriveError.invalidResponse }
                record.offset = start; record.phase = "prepared"; record.proposedOffset = nil; try journal.save(record)
            }
            let input = try FileHandle(forReadingFrom: local); defer { try? input.close() }
            context.nonTransferred(record.offset)
            while true {
                try await context.checkpoint()
                guard JobJournal.Fingerprint(local) == fingerprint else { throw OneDriveError.sourceChanged }
                try input.seek(toOffset: UInt64(record.offset))
                let bytes = try input.read(upToCount: Int(min(Int64(oneDriveChunk), record.total - record.offset))) ?? Data()
                guard !bytes.isEmpty else { throw OneDriveError.sourceChanged }
                let end = record.offset + Int64(bytes.count)
                try requireRegistration()
                var put = URLRequest(url: session); put.httpMethod = "PUT"; put.httpBody = bytes
                put.setValue("bytes \(record.offset)-\(end - 1)/\(record.total)", forHTTPHeaderField: "Content-Range")
                if end == record.total {
                    guard try OneDriveContentHash.hash(local) == hash else { throw OneDriveError.sourceChanged }
                    return try await finish { try await http.withoutRedirects.response(put) }
                }
                record.phase = "appending"; record.proposedOffset = end; try journal.save(record)
                let (data, response) = try await http.withoutRedirects.response(put)
                if response.statusCode == 404 { break }  // the session expired: a new one, from the start
                try Self.check(data, response)
                guard response.statusCode == 202 else { throw OneDriveError.invalidResponse }
                record.offset = end; record.phase = "prepared"; record.proposedOffset = nil
                try journal.save(record); context.progress(record.offset, record.total)
            }
            try await tokens.removeSecret(operationID); record.hasSession = false; record.offset = 0; record.phase = "prepared"
            try journal.save(record)
        }
        throw OneDriveError.uncertain
    }
}

extension OneDriveOperation: CloudStagedDownloadRecord {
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

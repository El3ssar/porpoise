import CryptoKit
import Foundation
import PorpoiseCore

/// One uploaded part of a chunked session, as Box returns it and as the commit must name it.
public struct BoxPart: Codable, Equatable, Sendable {
    public var part_id: String
    public var offset: Int64
    public var size: Int64
    public var sha1: String?
}

public struct BoxOperation: CloudRangeDownloadRecord {
    public var version = 1
    public var operationID: UUID
    public var kind: String
    /// The item (download, replace, mutations) or the parent folder (a new upload, a new folder).
    public var path: String
    /// The new name (or parent and name), for operations that create, rename or move.
    public var destination: String?
    /// The precondition (the etag) for operations that change an existing item.
    public var revision: String?
    public var hash: String?
    public var total: Int64 = 0
    public var offset: Int64 = 0
    public var proposedOffset: Int64?
    public var phase = "prepared"
    /// A chunked session exists; its ID is in the credential store, never here.
    public var hasSession = false
    public var partSize: Int64?
    public var parts: [BoxPart]?
    public var localURL: URL?
    public var fingerprint: JobJournal.Fingerprint?
    public var downloadRanges: [CloudDownloadRange]?
    public var result: BoxItem?
    /// A recovered upload can authorize move-source deletion. Check it as strictly as the initial response.
    func verifiedUpload(_ item: BoxItem, parentID: String) -> Bool {
        guard item.canDownload, !item.id.isEmpty, item.parentID == parentID, item.name == destination, item.size == total,
            let hash, !hash.isEmpty, item.sha1 == hash, item.revision?.isEmpty == false
        else { return false }
        switch kind {
        case "upload": return path == parentID
        case "replace": return path == item.id
        default: return false
        }
    }

    public init(operationID: UUID, kind: String, path: String) { self.operationID = operationID; self.kind = kind; self.path = path }
}

public enum BoxContentHash {
    public static func hash(_ url: URL) throws -> String { try CloudContentHash.sha1(url) }
    static func hash(_ bytes: Data) -> String { CloudContentHash.sha1(bytes) }
    /// The Digest header's value: base64 of the raw SHA-1. https://developer.box.com/guides/uploads/chunked/
    static func digest(hex: String) -> String? {
        var bytes = Data(); var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte); index = next
        }
        return bytes.count == 20 ? "sha=" + bytes.base64EncodedString() : nil
    }
    static func digest(_ bytes: Data) -> String { "sha=" + Data(Insecure.SHA1.hash(data: bytes)).base64EncodedString() }
}

extension BoxConfiguration {
    /// Box sends authenticated downloads to regional *.boxcloud.com hosts. A local fixture may
    /// return a capability on its own loopback origin. Apply the same rule to every redirect.
    func permitsDownload(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if host == "127.0.0.1" { return isAPI(url) }
        return url.scheme == "https" && (url.port == nil || url.port == 443) && host.hasSuffix(".boxcloud.com")
    }
}

extension BoxClient {
    /// The pre-authenticated download URL for `item` at its revision (the API answers with a redirect to it, which is
    /// read, not followed). It's a bearer capability: kept in memory only. https://developer.box.com/reference/get-files-id-content/
    func downloadLink(_ item: BoxItem, renew: Bool = false) async throws -> URL {
        try requireRegistration()
        let key = CloudDownloadLinks.Key(id: item.id, revision: item.revision, size: item.size, checksum: item.sha1)
        if !renew, let cached = links.url(key) { return cached }
        for attempt in 0..<4 {
            let (_, response) = try await send(request(api(itemPath(item.id, .file) + "/content")), idempotent: true, client: unredirected)
            if response.statusCode == 202 {
                // Not ready to download yet (a file still being processed): Box says when to ask again.
                try await retryWait(CloudAuthorizedClient.delay(response, attempt: attempt)); continue
            }
            guard response.statusCode == 302, let raw = response.value(forHTTPHeaderField: "Location"), let url = URL(string: raw),
                configuration.permitsDownload(url)
            else { throw BoxError.invalidResponse }
            // Box resolves /content against the latest version, including after a
            // 202 wait. Check the revision after resolution, before caching the
            // redirect or delivering preview bytes. This still costs one lookup.
            let fresh = try await metadata(item.id, kind: .file)
            guard fresh.revision == item.revision, fresh.size == item.size, fresh.sha1 == item.sha1 else { throw BoxError.sourceChanged }
            links.keep(url, for: key); return url
        }
        throw BoxError.http(202)
    }

    private func signedRange(_ item: BoxItem) -> CloudSignedRange {
        CloudSignedRange(
            http: http, total: item.canDownload ? item.size : nil,
            invalidResponse: BoxError.invalidResponse, httpError: { BoxError.http($0) },
            resolve: { try await self.downloadLink(item, renew: $0) }, wait: retryWait, reached: { self.reached($0) },
            permitsRedirect: { [configuration] in configuration.permitsDownload($0) }, checkRegistration: { try self.requireRegistration() })
    }

    public func readRange(_ item: BoxItem, range: Range<Int64>) async throws -> Data {
        try await signedRange(item).read(range)
    }

    public func streamingPreview(_ item: BoxItem, contentType: String) throws -> CloudStreamingPreview {
        guard item.canDownload, let size = item.size, item.revision != nil else { throw BoxError.invalidLocation }
        return try CloudStreamingPreview(size: size, contentType: contentType) { [weak self] range in
            guard let self else { throw CancellationError() }; return try await self.readRange(item, range: range)
        }
    }
    /// The caller publishes these verified staging bytes with its own no-overwrite destination policy.
    public func download(
        _ item: BoxItem, operationID: UUID = UUID(), maximumConnections: Int = 8, context: CloudTransferContext = .init()
    ) async throws -> URL {
        try requireRegistration()
        guard item.canDownload, let total = item.size, total >= 0, let revision = item.revision, let hash = item.sha1 else {
            throw BoxError.invalidResponse
        }
        do {
            let (partial, _) = try await CloudStagedDownload.run(
                journal: journal, operationID: operationID, context: context,
                transfer: .binary(total: total, connections: total < 32 << 20 ? 1 : maximumConnections, ranges: true),
                checksum: .sha1(hash),
                prepare: { existing in
                    var record = existing ?? BoxOperation(operationID: operationID, kind: "download", path: item.id)
                    guard record.kind == "download", record.phase != "cancelled", record.path == item.id,
                        record.revision == nil || record.revision == revision, record.hash == nil || record.hash == hash
                    else { throw BoxError.sourceChanged }
                    record.revision = revision; record.hash = hash; record.total = total; return record
                },
                fetch: { range, receive in
                    try await self.signedRange(item).stream(range, allowWholeFile: true, receive: receive)
                },
                verify: {
                    let fresh = try await self.metadata(item.id, kind: .file)
                    guard fresh.revision == revision, fresh.sha1 == hash, fresh.size == total else { throw BoxError.sourceChanged }
                    return fresh
                }, finish: { $0.result = $1 })
            return partial
        } catch CloudTransferError.sourceChanged { throw BoxError.sourceChanged } catch CloudTransferError.invalidResponse {
            throw BoxError.invalidResponse
        }
    }

    /// Uploads `local` as a new item `name` in `parentID`, or as a new version of `replacing` at its etag (If-Match).
    /// Below `chunkedThreshold` it is one request; above, a chunked session whose ID stays in the credential store and
    /// whose confirmed parts are journaled. A new name never replaces what's there (Box refuses it with 409), and a lost
    /// final response is never sent again. https://developer.box.com/guides/uploads/
    public func upload(
        _ local: URL, to parentID: String, named name: String, replacing: BoxItem? = nil, operationID: UUID = UUID(),
        context: CloudTransferContext = .init()
    ) async throws -> BoxItem {
        try requireRegistration()
        try Self.validateName(name)
        let parentID = parentID.isEmpty ? BoxItem.rootID : parentID
        guard let fingerprint = JobJournal.Fingerprint(local), (try? local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw BoxError.invalidLocation }
        if let replacing {
            _ = try Self.mutationTag(replacing)
            guard replacing.canDownload, replacing.name == name, replacing.parentID == parentID else { throw BoxError.sourceChanged }
        }
        try journal.claim(operationID); defer { journal.release(operationID) }
        let hash = try BoxContentHash.hash(local)
        let target = replacing?.id ?? parentID
        let previous = try journal.load(operationID)
        var record = previous ?? BoxOperation(operationID: operationID, kind: replacing == nil ? "upload" : "replace", path: target)
        if previous == nil { record.revision = replacing?.etag; record.destination = name }
        guard record.kind == (replacing == nil ? "upload" : "replace"), record.path == target, record.destination == name,
            record.revision == replacing?.etag, record.fingerprint == nil || record.fingerprint == fingerprint,
            record.hash == nil || record.hash == hash
        else { throw BoxError.sourceChanged }
        if record.phase == "done" {
            guard let result = record.result, record.verifiedUpload(result, parentID: parentID) else { throw BoxError.uncertain }
            context.nonTransferred(record.total); return result
        }
        if record.phase == "conflict" { throw BoxError.conflict }
        guard ["prepared", "appending"].contains(record.phase), record.offset >= 0, record.offset <= fingerprint.size,
            record.phase != "appending" || record.hasSession
        else { throw BoxError.uncertain }
        record.localURL = local; record.fingerprint = fingerprint; record.total = fingerprint.size; record.hash = hash
        try journal.save(record); try await context.checkpoint()
        let precondition = replacing?.etag.map { ["If-Match": $0] } ?? [:]

        func finish(_ attempt: () async throws -> (Data, HTTPURLResponse)) async throws -> BoxItem {
            record.phase = "committing"; try journal.save(record)
            do {
                var (data, response) = try await attempt()
                // A committed session still assembling its parts answers 202: asking again is how to wait for it.
                var waits = 0
                while record.hasSession, response.statusCode == 202, waits < 30 {
                    try await retryWait(CloudAuthorizedClient.delay(response, attempt: min(waits, 2))); waits += 1
                    (data, response) = try await attempt()
                }
                try Self.check(data, response)
                guard [200, 201].contains(response.statusCode) else { throw BoxError.invalidResponse }
                struct Entries: Decodable { var entries: [BoxItem] }
                let entries = try JSONDecoder().decode(Entries.self, from: data).entries
                guard entries.count == 1, var result = entries.first, result.canDownload else { throw BoxError.invalidResponse }
                // A compact commit reply may omit integrity or destination metadata. Never trust size alone.
                if result.sha1 == nil || result.revision == nil || result.parentID == nil || result.name.isEmpty || result.size == nil {
                    result = try await metadata(result.id, kind: .file)
                }
                guard record.verifiedUpload(result, parentID: parentID) else { throw BoxError.invalidResponse }
                record.result = result; record.phase = "done"; try journal.save(record)
                if record.hasSession { try await tokens.removeSecret(operationID) }
                metadataCache.remember([result]); metadataCache.invalidate(); return result
            } catch {
                record.phase = (error as? BoxError) == .conflict ? "conflict" : "uncertain"
                try journal.save(record); throw error
            }
        }
        if !record.hasSession, record.total < configuration.chunkedThreshold {
            let bytes = try Data(contentsOf: local)
            guard BoxContentHash.hash(bytes) == hash, JobJournal.Fingerprint(local) == fingerprint else { throw BoxError.sourceChanged }
            var attributes: [String: Any] = ["name": replacing?.name ?? name]
            if replacing == nil { attributes["parent"] = ["id": parentID] }
            let boundary = "porpoise-" + UUID().uuidString
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"attributes\"\r\n\r\n".utf8)
            body += try JSONSerialization.data(withJSONObject: attributes)
            body += Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"upload\"\r\n".utf8)
            body += Data("Content-Type: application/octet-stream\r\n\r\n".utf8) + bytes + Data("\r\n--\(boundary)--\r\n".utf8)
            let path = replacing.map { itemPath($0.id, .file) + "/content" } ?? "files/content"
            // Content-MD5 carries the SHA-1, as Box defines it: a damaged body is refused, not stored.
            var post = try request(api(path, upload: true), method: "POST", headers: precondition.merging(["Content-MD5": hash]) { a, _ in a })
            post.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type"); post.httpBody = body
            let result = try await finish { try await send(post, idempotent: false) }
            context.progress(record.total, record.total); return result
        }
        for _ in 0..<2 {
            if !record.hasSession {
                struct Session: Decodable { var id: String; var part_size: Int64 }
                let path = replacing.map { itemPath($0.id, .file) + "/upload_sessions" } ?? "files/upload_sessions"
                var json: [String: Any] = ["file_size": record.total]
                if replacing == nil { json["folder_id"] = parentID; json["file_name"] = name }
                let (data, _): (Data, HTTPURLResponse)
                do {
                    (data, _) = try await send(request(api(path, upload: true), method: "POST", json: json), idempotent: false)
                } catch BoxError.conflict {
                    record.phase = "conflict"; try journal.save(record); throw BoxError.conflict
                }
                let session = try JSONDecoder().decode(Session.self, from: data)
                guard !session.id.isEmpty, session.part_size > 0 else { throw BoxError.invalidResponse }
                try requireRegistration()
                // Persist the reference before storing the secret so interrupted writes remain discoverable on removal.
                record.hasSession = true; record.partSize = session.part_size; record.parts = []; record.offset = 0
                record.proposedOffset = nil; record.phase = "prepared"; try journal.save(record)
                do { try await tokens.saveSecret(session.id, id: operationID) } catch {
                    record.hasSession = false
                    try journal.save(record)
                    throw error
                }
            }
            guard let sessionID = try await tokens.secret(operationID), !sessionID.isEmpty, let partSize = record.partSize, partSize > 0 else {
                throw BoxError.uncertain
            }
            let sessionPath = "files/upload_sessions/" + boxEscape(sessionID)
            if record.phase == "appending" {
                // A part's answer was lost: the session says which parts it has.
                struct Parts: Decodable { var entries: [BoxPart]; var offset: Int; var total_count: Int }
                // Parts are uploaded serially. Request the next slot directly, even beyond the first page.
                let nextIndex = record.parts?.count ?? 0
                let data: Data
                do {
                    (data, _) = try await send(
                        request(
                            api(
                                sessionPath + "/parts", query: [.init(name: "limit", value: "1"), .init(name: "offset", value: String(nextIndex))],
                                upload: true)), idempotent: true)
                } catch BoxError.notFound {
                    try await tokens.removeSecret(operationID); record.hasSession = false; record.offset = 0; record.parts = nil
                    record.phase = "prepared"; try journal.save(record); continue
                }
                let page = try JSONDecoder().decode(Parts.self, from: data)
                guard page.offset == nextIndex, page.entries.count <= 1, page.total_count == nextIndex + page.entries.count else {
                    throw BoxError.invalidResponse
                }
                if let part = page.entries.first {
                    guard part.offset == record.offset, part.size > 0, part.size <= record.total - record.offset,
                        part.offset + part.size == record.proposedOffset, !part.part_id.isEmpty
                    else { throw BoxError.invalidResponse }
                    let file = try FileHandle(forReadingFrom: local)
                    defer { try? file.close() }
                    try file.seek(toOffset: UInt64(part.offset))
                    guard let bytes = try file.read(upToCount: Int(part.size)), bytes.count == part.size,
                        part.sha1 == BoxContentHash.hash(bytes)
                    else { throw BoxError.sourceChanged }
                    record.parts = (record.parts ?? []) + [part]; record.offset += part.size
                }
                record.phase = "prepared"; record.proposedOffset = nil; try journal.save(record)
            }
            let input = try FileHandle(forReadingFrom: local); defer { try? input.close() }
            context.nonTransferred(record.offset)
            var expired = false
            while record.offset < record.total {
                try await context.checkpoint()
                guard JobJournal.Fingerprint(local) == fingerprint else { throw BoxError.sourceChanged }
                try input.seek(toOffset: UInt64(record.offset))
                let bytes = try input.read(upToCount: Int(min(partSize, record.total - record.offset))) ?? Data()
                guard !bytes.isEmpty else { throw BoxError.sourceChanged }
                let end = record.offset + Int64(bytes.count)
                var put = try request(
                    api(sessionPath, upload: true), method: "PUT",
                    headers: [
                        "Content-Range": "bytes \(record.offset)-\(end - 1)/\(record.total)", "Digest": BoxContentHash.digest(bytes),
                        "Content-Type": "application/octet-stream",
                    ])
                put.httpBody = bytes
                record.phase = "appending"; record.proposedOffset = end; try journal.save(record)
                let data: Data
                do { (data, _) = try await send(put, idempotent: false) } catch BoxError.notFound { expired = true; break }
                struct Uploaded: Decodable { var part: BoxPart }
                let part = try JSONDecoder().decode(Uploaded.self, from: data).part
                guard !part.part_id.isEmpty, part.offset == record.offset, part.size == Int64(bytes.count), part.sha1 == BoxContentHash.hash(bytes)
                else { throw BoxError.invalidResponse }
                record.parts = (record.parts ?? []) + [part]; record.offset = end; record.phase = "prepared"; record.proposedOffset = nil
                try journal.save(record); context.progress(record.offset, record.total)
            }
            if expired {
                // The session expired or was aborted: a new one, from the start.
                try await tokens.removeSecret(operationID); record.hasSession = false; record.offset = 0; record.parts = nil
                record.phase = "prepared"; try journal.save(record); continue
            }
            guard try BoxContentHash.hash(local) == hash, let digest = BoxContentHash.digest(hex: hash) else { throw BoxError.sourceChanged }
            let parts = (record.parts ?? []).map {
                ["part_id": $0.part_id, "offset": $0.offset, "size": $0.size, "sha1": $0.sha1 ?? ""] as [String: Any]
            }
            let commit = try request(
                api(sessionPath + "/commit", upload: true), method: "POST", json: ["parts": parts],
                headers: precondition.merging(["Digest": digest]) { a, _ in a })
            return try await finish { try await send(commit, idempotent: false) }
        }
        throw BoxError.uncertain
    }
}

extension BoxOperation: CloudStagedDownloadRecord {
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

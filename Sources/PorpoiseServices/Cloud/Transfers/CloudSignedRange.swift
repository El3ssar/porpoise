import Foundation

/// One client owns this in-memory cache. A signed URL is valid only for the
/// metadata that the provider checked when resolving it.
final class CloudDownloadLinks: @unchecked Sendable {
    struct Key: Hashable {
        let id: String
        let revision: String?
        let size: Int64?
        let checksum: String?
    }

    private let lock = NSLock()
    private var links: [Key: (url: URL, expiry: Date)] = [:]

    func url(_ key: Key) -> URL? {
        lock.withLock {
            guard let entry = links[key], entry.expiry > Date() else { return nil }
            return entry.url
        }
    }

    func keep(_ url: URL, for key: Key) {
        lock.withLock {
            let now = Date()
            links = links.filter { $0.value.expiry > now }
            links[key] = (url, now.addingTimeInterval(600))
        }
    }
}

/// Box and OneDrive resolve a signed URL through different authenticated APIs.
/// Only the provider can renew it and verify the source revision. The data
/// request itself never includes an account token.
struct CloudSignedRange: Sendable {
    let http: CloudHTTPTransport
    let total: Int64?
    let invalidResponse: Error
    let httpError: @Sendable (Int) -> Error
    let resolve: @Sendable (_ renew: Bool) async throws -> URL
    let wait: @Sendable (TimeInterval) async throws -> Void
    let reached: @Sendable (Error?) -> Void

    /// Preview callers buffer at most 1 MiB. Full downloads stream into the range writer.
    func read(_ range: Range<Int64>) async throws -> Data {
        guard range.lowerBound >= 0, range.count <= 1 << 20 else { throw invalidResponse }
        var output = Data()
        _ = try await stream(range) { bytes, _ in output.append(bytes) }
        return output
    }

    func stream(_ range: Range<Int64>, receive: CloudRangeDownload.Receive) async throws -> HTTPURLResponse {
        guard let total, !range.isEmpty, range.lowerBound >= 0, range.upperBound <= total else { throw invalidResponse }
        let bounds = "\(range.lowerBound)-\(range.upperBound - 1)"
        let expected = "bytes \(bounds)/\(total)"
        do {
            try Task.checkCancellation()
            var link = try await resolve(false)
            var renewed = false
            var retries = 0
            while true {
                try Task.checkCancellation()
                var request = URLRequest(url: link)
                request.setValue("bytes=\(bounds)", forHTTPHeaderField: "Range")
                var remaining = range.count
                let response = try await http.stream(request) { bytes, head in
                    try Task.checkCancellation()
                    guard head.statusCode == 206 else { return }
                    guard head.value(forHTTPHeaderField: "Content-Range") == expected, bytes.count <= remaining else {
                        throw invalidResponse
                    }
                    remaining -= bytes.count
                    try await receive(bytes, head)
                }
                try Task.checkCancellation()
                let status = response.statusCode
                if status == 206 {
                    guard remaining == 0 else { throw invalidResponse }
                    reached(nil)
                    return response
                }
                // A consumer may already have written bytes. Never replay a partial response.
                guard remaining == range.count, status != 200 else { throw invalidResponse }
                if !renewed, [401, 403, 404, 410].contains(status) {
                    renewed = true
                    link = try await resolve(true)
                    continue
                }
                guard retries < 3, [429, 500, 502, 503, 504].contains(status) else { throw httpError(status) }
                try await wait(CloudAuthorizedClient.delay(response, attempt: retries))
                retries += 1
            }
        } catch {
            reached(error)
            throw error
        }
    }
}

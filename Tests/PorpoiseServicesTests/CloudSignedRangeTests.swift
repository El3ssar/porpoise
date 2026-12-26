import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct CloudSignedRangeTests {
    private struct Fixture: Sendable {
        let requests = Locked([URLRequest]())
        let resolutions = Locked([Bool]())
        let delays = Locked([TimeInterval]())
        let results = Locked([Bool]())

        func reader(_ statuses: [Int], header: String = "bytes 2-4/10", body: String = "abc") -> CloudSignedRange {
            let http = CloudHTTPTransport(send: { request in
                let index = requests.change {
                    $0.append(request); return $0.count - 1
                }
                guard index < statuses.count else { throw URLError(.badServerResponse) }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: statuses[index], httpVersion: nil,
                    headerFields: ["Content-Range": header, "Retry-After": "9"])!
                return (Data(body.utf8), response)
            })
            return CloudSignedRange(
                http: http, total: 10, invalidResponse: BoxError.invalidResponse, httpError: { BoxError.http($0) },
                resolve: { renew in
                    resolutions.append(renew)
                    return URL(string: renew ? "https://example.invalid/new" : "https://example.invalid/first")!
                },
                wait: { delays.append($0) }, reached: { results.append($0 == nil) })
        }
    }

    @Test func backoffAndRenewalReturnOnlyRequestedBytes() async throws {
        let fixture = Fixture()
        let bytes = try await fixture.reader([429, 403, 503, 206]).read(2..<5)
        #expect(bytes == Data("abc".utf8))
        #expect(fixture.resolutions.value == [false, true])
        #expect(fixture.delays.value == [9, 9])
        #expect(fixture.results.value == [true])
        #expect(fixture.requests.value.map { $0.url?.path } == ["/first", "/first", "/new", "/new"])
        for request in fixture.requests.value {
            #expect(request.value(forHTTPHeaderField: "Range") == "bytes=2-4")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }

    @Test func boundedRenewalAndRetry() async {
        let expired = Fixture()
        await #expect(throws: BoxError.http(410)) { try await expired.reader([401, 410]).read(2..<5) }
        #expect(expired.resolutions.value == [false, true])
        let busy = Fixture()
        await #expect(throws: BoxError.http(503)) { try await busy.reader([503, 503, 503, 503]).read(2..<5) }
        #expect(busy.delays.value.count == 3)
        #expect(busy.results.value == [false])
    }

    @Test func malformedAndIncompleteRepliesCannotSucceed() async {
        for (status, header, body) in [(200, "", "abc"), (206, "bytes 0-2/10", "abc"), (206, "bytes 2-4/10", "abcd"), (206, "bytes 2-4/10", "ab")] {
            let fixture = Fixture()
            let reader = fixture.reader([status], header: header, body: body)
            await #expect(throws: BoxError.invalidResponse) { try await reader.read(2..<5) }
            #expect(fixture.requests.value.count == 1)
            #expect(fixture.results.value == [false])
        }
    }

    @Test func cancelledConsumerNeverReplaysTheRequest() async {
        let fixture = Fixture()
        await #expect(throws: CancellationError.self) {
            try await fixture.reader([206]).stream(2..<5) { _, _ in throw CancellationError() }
        }
        #expect(fixture.requests.value.count == 1)
        #expect(fixture.results.value == [false])
    }

    @Test func invalidRangeNeverResolvesALink() async {
        let fixture = Fixture()
        for range: Range<Int64> in [0..<0, -1..<2, 0..<11, Int64.min..<Int64.max] {
            await #expect(throws: BoxError.invalidResponse) { try await fixture.reader([]).read(range) }
        }
        #expect(fixture.resolutions.value.isEmpty)
    }

    @Test func cacheRequiresMatchingSourceMetadataAndClient() {
        let cache = CloudDownloadLinks()
        let url = URL(string: "https://example.invalid/download")!
        let key = CloudDownloadLinks.Key(id: "id", revision: "a", size: 10, checksum: "hash")
        cache.keep(url, for: key)
        #expect(cache.url(key) == url)
        #expect(CloudDownloadLinks().url(key) == nil)
        #expect(cache.url(.init(id: "id", revision: "b", size: 10, checksum: "hash")) == nil)
        #expect(cache.url(.init(id: "id", revision: "a", size: 11, checksum: "hash")) == nil)
        #expect(cache.url(.init(id: "id", revision: "a", size: 10, checksum: "other")) == nil)
    }
}

import Foundation
import PorpoiseServicesTestSupport
import Testing

@testable import PorpoiseServices

struct BoxDownloadSafetyTests {
    @Test func signedDownloadRedirectsStayOnBoxHostsOrTheInjectedLoopbackOrigin() async throws {
        let server = try FakeBoxServer(), other = try FakeBoxServer()
        let client = try server.client()
        let config = server.config
        for raw in ["https://dl.boxcloud.com/d/1/download", "https://dl20.boxcloud.com/d/2/download"] {
            let url = try #require(URL(string: raw))
            #expect(config.permitsDownload(url))
        }
        for raw in [
            "https://dl.boxcloud.com.example.invalid/download", "https://notboxcloud.com/download",
            "http://dl.boxcloud.com/download", "https://user@dl.boxcloud.com/download",
            "https://dl.boxcloud.com:123/download", "https://dl.boxcloud.com/download#token",
        ] {
            let url = try #require(URL(string: raw))
            #expect(!config.permitsDownload(url))
        }
        let file = try await client.metadata("21")
        let foreign = other.base.appendingPathComponent("download/foreign").absoluteString
        try await server.configure(["downloadLocationOnce": foreign])
        await #expect(throws: BoxError.invalidResponse) { try await client.readRange(file, range: 0..<4) }
        try await server.configure(["redirectDownloadOnce": foreign])
        await #expect(throws: BoxError.http(302)) { try await client.readRange(file, range: 0..<4) }
        #expect(try await other.requests().isEmpty)
        let downloads = try await server.requests().filter { $0["route"] as? String == "/download" }
        #expect(downloads.count == 1 && downloads.first?["auth"] as? Bool == false)
    }

    @Test func ignoredRangesAreOnlyRetriedForVerifiedDownloadsAndRetiredLinksStayBlocked() async throws {
        let server = try FakeBoxServer()
        let client = try server.client()
        let file = try await client.metadata("21")
        try await server.configure(["ignoreRange": true])
        await #expect(throws: BoxError.invalidResponse) { try await client.readRange(file, range: 1..<4) }
        let staged = try await client.download(file)
        #expect(try BoxContentHash.hash(staged) == file.sha1)
        client.retire()
        await #expect(throws: BoxError.reconnect) { try await client.readRange(file, range: 1..<4) }
        let calls = try await server.requests().filter { $0["route"] as? String == "/download" }
        #expect(calls.count == 3 && calls.last?["range"] is NSNull)
        #expect(calls.dropLast().allSatisfy { $0["range"] is String })
    }

    @Test func corruptOfflineDownloadsRetryAndNeverOverwriteAnUnexpectedPartial() async throws {
        let server = try FakeBoxServer()
        let client = try server.client(), source = client.contentSource
        let file = try await client.metadata("21")
        let item = source.remoteItem(file)
        let partial = server.fixture.scratch.url.appendingPathComponent("partial")
        var mismatch = item
        mismatch.size = 0
        await #expect(throws: CloudContentError.changed) { try await source.download(mismatch, to: partial, progress: { _, _ in }) }
        try await server.configure(["corruptDownload": true])
        await #expect(throws: CloudContentError.checksum) { try await source.download(item, to: partial, progress: { _, _ in }) }
        try await source.download(item, to: partial, progress: { _, _ in })
        #expect(try BoxContentHash.hash(partial) == file.sha1)

        let replacement = Data("unrelated file".utf8)
        try replacement.write(to: partial, options: .atomic)
        await #expect(throws: BoxError.sourceChanged) { try await source.download(item, to: partial, progress: { _, _ in }) }
        #expect(try Data(contentsOf: partial) == replacement)
    }
}

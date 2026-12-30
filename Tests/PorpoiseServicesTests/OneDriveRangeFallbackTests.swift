import Foundation
import PorpoiseServicesTestSupport
import Testing

@testable import PorpoiseServices

struct OneDriveRangeFallbackTests {
    @Test func ignoredParallelRangesRestartOnceWithoutRange() async throws {
        let server = try FakeGraphServer()
        let client = try server.client()
        try await server.configure([
            "files": [["id": "FIXTURE!large", "name": "large.bin", "size": 32 << 20]],
            "ignoreRange": true, "holdDownloads": 2,
        ])
        let file = try await client.metadata("FIXTURE!large")
        let operation = UUID()
        let staged = try await client.download(file, operationID: operation)
        #expect(try OneDriveContentHash.hash(staged) == file.quickXorHash)
        let record = try #require(try client.journal.load(operation))
        #expect(record.stagedComplete && record.downloadRanges == nil && record.offset == file.size)
        #expect(try await client.download(file, operationID: operation) == staged)
        let calls = try await server.requests().filter { $0["route"] as? String == "/download" }
        #expect(calls.count >= 3)
        #expect(calls.dropLast().allSatisfy { $0["range"] is String })
        #expect(calls.last?["range"] is NSNull)
        #expect(calls.allSatisfy { $0["auth"] as? Bool == false })
    }

    @Test func ignoredPreviewRangeFailsAndFullDownloadStillChecksBytesAndRevision() async throws {
        let server = try FakeGraphServer()
        let client = try server.client()
        let file = try await client.metadata("FIXTURE!hello")
        try await server.configure(["ignoreRange": true])
        await #expect(throws: OneDriveError.invalidResponse) { try await client.readRange(file, range: 1..<4) }
        let calls = try await server.requests().filter { $0["route"] as? String == "/download" }
        #expect(calls.count == 1 && calls.first?["range"] as? String == "bytes=1-3")

        try await server.configure(["corruptWholeDownload": true])
        let corrupt = UUID()
        await #expect(throws: CloudContentError.checksum) { try await client.download(file, operationID: corrupt) }
        #expect(try client.journal.load(corrupt)?.stagedComplete == false)

        try await server.configure(["changeDuringDownload": true])
        let changed = UUID()
        await #expect(throws: OneDriveError.sourceChanged) { try await client.download(file, operationID: changed) }
        #expect(try client.journal.load(changed)?.stagedComplete == false)
    }
}

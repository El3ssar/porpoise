import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct OneDriveMutationSafetyTests {
    @Test func staleRenameMoveAndReplacementCannotFollowAnItemAcrossFolders() async throws {
        let server = try FakeGraphServer(), client = try server.client()
        let before = try await client.metadata("FIXTURE!hello")
        let current = try await client.move(before, to: "FIXTURE!folder")
        #expect(before.cTag == current.cTag && before.eTag != current.eTag)
        let id = UUID()
        await #expect(throws: OneDriveError.conflict) { try await client.rename(before, to: "wrong.txt", operationID: id) }
        await #expect(throws: OneDriveError.conflict) { try await client.rename(before, to: "wrong.txt", operationID: id) }
        await #expect(throws: OneDriveError.conflict) { try await client.move(before, to: "FIXTURE!folder", named: "again.txt") }
        let patches = try await server.requests().filter { $0["method"] as? String == "PATCH" }
        #expect(patches.count == 3 && patches.allSatisfy { $0["ifMatch"] as? String == before.eTag })
        #expect(try client.journal.load(id)?.revision == before.eTag)
        let local = try server.fixture.scratch.file("replacement", "edited")
        let originalParent = try #require(before.parentID)
        await #expect(throws: OneDriveError.conflict) {
            try await client.upload(local, to: originalParent, named: before.name, replacing: before)
        }
        await #expect(throws: OneDriveError.sourceChanged) {
            try await client.upload(local, to: originalParent, named: before.name, replacing: current)
        }
        #expect(try await client.metadata(current.id) == current)
    }

    @Test func copyCheckpointRetainsOnlyAnIndirectReferenceAndResumesWithoutResubmission() async throws {
        let server = try FakeGraphServer(), client = try server.client(), id = UUID()
        let file = try await client.metadata("FIXTURE!hello")
        try await server.configure(["loseMonitor": true])
        await #expect(throws: (any Error).self) { try await client.copy(file, to: "FIXTURE!folder", operationID: id) }
        let record = try #require(try client.journal.load(id))
        #expect(record.hasSession && record.phase == "copying")
        #expect(try await client.tokens.secret(id)?.contains("/monitor/") == true)
        let journal = try JSONEncoder().encode(record)
        #expect(!String(decoding: journal, as: UTF8.self).contains("monitor"))
        let copy = try await client.copy(file, to: "FIXTURE!folder", operationID: id)
        #expect(copy.parentID == "FIXTURE!folder" && copy.name == file.name)
        #expect(try await client.tokens.secret(id) == nil)
        #expect(try await server.requests().filter { ($0["route"] as? String)?.hasSuffix("/copy") == true }.count == 1)
    }

    @Test func terminalOrWrongCopyReceiptsDoNotReportSuccessOrRepeatTheCopy() async throws {
        let server = try FakeGraphServer(), client = try server.client()
        let file = try await client.metadata("FIXTURE!hello")
        for (flag, value) in [("terminalMonitor", "cancelled"), ("wrongCopyID", "FIXTURE!other")] {
            let id = UUID()
            try await server.configure([flag: value])
            await #expect(throws: OneDriveError.self) {
                try await client.copy(file, to: "FIXTURE!folder", named: flag, operationID: id)
            }
            #expect(try client.journal.load(id)?.phase == "uncertain")
            #expect(try await client.tokens.secret(id) == nil)
            await #expect(throws: OneDriveError.uncertain) {
                try await client.copy(file, to: "FIXTURE!folder", named: flag, operationID: id)
            }
        }
        #expect(try await server.requests().filter { ($0["route"] as? String)?.hasSuffix("/copy") == true }.count == 2)
    }

    @Test func missingCommitHashRequiresMetadataConfirmation() async throws {
        let server = try FakeGraphServer(), client = try server.client()
        let source = try server.fixture.scratch.file("verified", "verified bytes")
        try await server.configure(["omitCommitHash": true])
        let first = try await client.upload(source, to: "", named: "verified")
        #expect(first.quickXorHash == (try OneDriveContentHash.hash(source)))
        try await server.configure(["omitHashes": true])
        let id = UUID()
        await #expect(throws: OneDriveError.invalidResponse) { try await client.upload(source, to: "", named: "unverified", operationID: id) }
        #expect(try client.journal.load(id)?.phase == "uncertain")
        await #expect(throws: OneDriveError.uncertain) { try await client.upload(source, to: "", named: "unverified", operationID: id) }
    }
}

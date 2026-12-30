import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct BoxMutationSafetyTests {
    @Test func serviceErrorAfterCreationNeverResubmitsTheMutation() async throws {
        let server = try FakeBoxServer(), client = try server.client(retryWait: { _ in }), op = UUID()
        try await server.configure(["failAfterCreate": true])
        await #expect(throws: BoxError.api(503, "unavailable")) { try await client.createFolder(name: "accepted", operationID: op) }
        await #expect(throws: BoxError.uncertain) { try await client.createFolder(name: "accepted", operationID: op) }
        #expect(try await client.list().contains { $0.name == "accepted" && $0.isFolder })
        #expect(try await server.requests().filter { $0["method"] as? String == "POST" && $0["route"] as? String == "/2.0/folders" }.count == 1)
    }

    @Test func staleCopyAndIncorrectCopyParentDoNotReportSuccess() async throws {
        let server = try FakeBoxServer(), client = try server.client()
        let old = try await client.metadata("21")
        try await server.configure(["files": [["id": old.id, "text": "replacement"]]])
        await #expect(throws: BoxError.conflict) { try await client.copy(old, to: "11") }
        let current = try await client.metadata(old.id)
        let id = UUID()
        try await server.configure(["wrongCopyParent": true])
        await #expect(throws: BoxError.invalidResponse) { try await client.copy(current, to: "11", operationID: id) }
        await #expect(throws: BoxError.uncertain) { try await client.copy(current, to: "11", operationID: id) }
        #expect(try await server.requests().filter { ($0["route"] as? String)?.hasSuffix("/copy") == true }.count == 2)
    }

    @Test func replacementCannotFollowAFileMovedElsewhere() async throws {
        let server = try FakeBoxServer(), client = try server.client(), source = try server.fixture.scratch.file("edit", "save")
        let before = try await client.metadata("21")
        let moved = try await client.move(before, to: "11")
        #expect(moved.revision == before.revision && moved.etag != before.etag)
        await #expect(throws: BoxError.sourceChanged) { try await client.upload(source, to: "", named: moved.name, replacing: moved) }
        await #expect(throws: BoxError.conflict) { try await client.upload(source, to: "", named: before.name, replacing: before) }
        var wildcard = moved
        wildcard.etag = "*"
        await #expect(throws: BoxError.invalidLocation) { try await client.delete(wildcard) }
        #expect(try await client.metadata(moved.id) == moved)
    }

    @Test func checkedCommitAndRestartRequireTheExpectedDestinationAndChecksum() async throws {
        let server = try FakeBoxServer(), client = try server.client()
        let local = try server.fixture.scratch.file("sample", "sample")
        let op = UUID()
        try await server.configure(["omitCommitHash": true])
        let first = try await client.upload(local, to: "", named: "verified", operationID: op)
        let hash = try BoxContentHash.hash(local)
        #expect(first.sha1 == hash)
        var record = try #require(try client.journal.load(op))
        record.result?.sha1 = nil
        try client.journal.save(record)
        await #expect(throws: BoxError.uncertain) { try await client.upload(local, to: "", named: "verified", operationID: op) }
        let provider = BoxProvider(client: client)
        let root = BoxLocation(accountID: client.accountID).url
        #expect(throws: BoxError.uncertain) { try provider.recoverTransfer(op, in: root) }
        for flag in ["wrongCommitName", "omitHashes"] {
            let id = UUID()
            try await server.configure([flag: true])
            await #expect(throws: BoxError.invalidResponse) { try await client.upload(local, to: "", named: flag, operationID: id) }
            await #expect(throws: BoxError.uncertain) { try await client.upload(local, to: "", named: flag, operationID: id) }
        }
    }

    @Test(arguments: [false, true])
    func committedMoveRechecksLocalContentsOnRestart(edited: Bool) async throws {
        let server = try FakeBoxServer(), client = try server.client(), provider = BoxProvider(client: client)
        let source = try server.fixture.scratch.file("restart.txt", "original")
        let root = BoxLocation(accountID: client.accountID).url
        RemoteFS.registerCloud(provider, for: root)
        defer { RemoteFS.registerCloud(nil, for: root) }
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: source.path)
        let initial = try #require(JobJournal.Fingerprint(source))
        func makeJob() -> RemoteTransferJob {
            RemoteTransferJob(kind: .move, sources: [source], destination: root, control: JobControl(), rule: .keepBoth, options: .init())
        }
        let first = makeJob()
        first.shareCheck = { phase, _, _ in if phase == "removal" { throw POSIXError(.EIO) } }
        await offThePool { first.run() }
        let journal = try provider.transferJournal(root)
        let row = try #require(try journal.all().first { $0.source == source })
        #expect(row.phase == .committed)
        let uploaded = try #require(row.receipt?.snapshot?.item)
        if edited {
            let handle = try FileHandle(forWritingTo: source)
            try handle.write(contentsOf: Data("modified".utf8))
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: source.path)
            #expect(JobJournal.Fingerprint(source) == initial)
        }
        let retry = makeJob()
        retry.cloudBatchID = first.cloudBatchID
        await offThePool { retry.run() }
        if edited {
            #expect(!retry.errors.isEmpty)
            #expect(try Data(contentsOf: source) == Data("modified".utf8))
            #expect(try journal.load(row.operationID)?.phase == .committed)
        } else {
            #expect(retry.errors.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(try journal.load(row.operationID)?.phase == .done)
        }
        let fresh = try await client.metadata(uploaded.ref.item)
        #expect(client.contentSource.remoteItem(fresh).checksum == uploaded.checksum)
        #expect(try await server.requests().filter { $0["route"] as? String == "/upload/2.0/files/content" }.count == 1)
    }

    @Test func moveRetainsLocalSourceIfBoxCannotConfirmItsChecksum() async throws {
        let server = try FakeBoxServer(), client = try server.client(), provider = BoxProvider(client: client)
        let source = try server.fixture.scratch.file("transfer.txt", "keep this file")
        let root = BoxLocation(accountID: client.accountID).url
        RemoteFS.registerCloud(provider, for: root)
        defer { RemoteFS.registerCloud(nil, for: root) }
        try await server.configure(["omitHashes": true])
        let job = RemoteTransferJob(kind: .move, sources: [source], destination: root, control: JobControl(), rule: .keepBoth, options: .init())
        await offThePool { job.run() }
        #expect(!job.errors.isEmpty)
        #expect(try Data(contentsOf: source) == Data("keep this file".utf8))
    }

    @Test func lostSecondPartUsesTheCorrectPageAndRejectsAnUnverifiedPart() async throws {
        let server = try FakeBoxServer(), client = try server.client(chunkedThreshold: 1)
        let local = try server.fixture.scratch.file("large", "abcdefghijkl")
        let op = UUID()
        try await server.configure(["partSize": 4, "losePartAt": 4])
        await #expect(throws: (any Error).self) { try await client.upload(local, to: "", named: "resumed", operationID: op) }
        #expect(try client.journal.load(op)?.offset == 4)
        try await server.configure(["badListedHash": true])
        await #expect(throws: BoxError.sourceChanged) { try await client.upload(local, to: "", named: "resumed", operationID: op) }
        let completed = try await client.upload(local, to: "", named: "resumed", operationID: op)
        let hash = try BoxContentHash.hash(local)
        #expect(completed.sha1 == hash)
        let requests = try await server.requests()
        #expect(requests.filter { ($0["contentRange"] as? String)?.hasPrefix("bytes 4-") == true }.count == 1)
        try await server.configure(["badPartHash": true])
        await #expect(throws: BoxError.invalidResponse) { try await client.upload(local, to: "", named: "damaged") }
    }
}

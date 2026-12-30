#if M10_OUTAGES
import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing
@testable import PorpoiseServices

private final class UnacknowledgedServer: RemoteProvider {
    let store: CountingTransferProvider
    var publications = 0
    init(_ root: URL) { store = CountingTransferProvider(root: root) }
    func list(_ folder: URL) throws -> [FileItem] { try store.list(folder) }
    func download(_ remote: URL, into folder: URL) throws -> URL { try store.download(remote, into: folder) }
    func upload(_ local: URL, into folder: URL) throws { try store.upload(local, into: folder) }
    func delete(_ urls: [URL]) throws { try store.delete(urls) }
    func makeFolder(_ url: URL) throws { try store.makeFolder(url) }
    func rename(_ url: URL, to name: String) throws { try store.rename(url, to: name) }
    func copy(_ urls: [URL], into folder: URL) throws { try store.copy(urls, into: folder) }
    func rootTitle(_ url: URL) -> String { "Offline test" }
    func move(_ urls: [URL], into folder: URL) throws {
        publications += 1
        try store.move(urls, into: folder)
        throw URLError(.networkConnectionLost)
    }
}

@Suite(.serialized) struct ConnectedTransferTests {
    @Test func lostReplyPreservesOriginal() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/draft", "preserve")
        let folder = try #require(URL(string: "sftp://unacknowledged.invalid/out"))
        _ = try scratch.folder("out")
        let server = UnacknowledgedServer(scratch.url)
        RemoteFS.use(server, for: folder)
        defer { RemoteFS.use(nil, for: folder) }
        let job = RemoteTransferJob(
            kind: .move, sources: [source], destination: folder,
            control: JobControl(), rule: .ask, options: .init())
        job.run()
        try await offThePool { try self.verifyDropboxRecovery() }
        #expect(server.publications == 1 && job.publicationUncertain)
        #expect(job.failedSources == [source] && job.completed.isEmpty && job.movedItems.isEmpty)
        #expect(scratch.read("src/draft") == "preserve" && scratch.read("out/draft") == "preserve")
    }

    private func verifyDropboxRecovery() throws {
        let scratch = try Scratch(), account = UUID(), requests = Locked(0)
        let config = DropboxConfiguration(appKey: "fixture", apiURL: URL(string: "https://fixture.invalid")!)
        let item = DropboxItem(id: "id:retained", name: "Folder", tag: "folder", path: "/Folder")
        let http = CloudHTTPTransport(send: { request in
            requests.change { $0 += 1 }
            let url = try #require(request.url)
            try #require(url.path == "/files/get_metadata")
            let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
            try #require(body?["path"] as? String == item.id)
            return (try JSONEncoder().encode(item), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        let tokens = DropboxTokens.session(configuration: config, accountID: account, credentials: MemoryCredentials(), http: http)
        let client = DropboxClient(accountID: account, configuration: config, tokens: tokens, directory: scratch.url, http: http)
        client.isolatedToken = { "fixture" }
        let provider = DropboxProvider(client: client)
        let folder = DropboxLocation(accountID: account).url
        let target = DropboxLocation(accountID: account, itemID: item.id).url
        let journal = try provider.transferJournal(folder)
        RemoteFS.use(provider, for: folder)
        defer { RemoteFS.use(nil, for: folder) }
        let missing = scratch.path("missing")
        let fresh = RemoteTransferJob(kind: .copy, sources: [missing], destination: folder, control: JobControl(), rule: .ask, options: .init())
        #expect(throws: (any Error).self) { _ = try fresh.transfer(missing, into: folder) }
        #expect(fresh.cloudOperations[missing] == nil)
        let file = try scratch.file("untouched", "safe")
        let copy = RemoteTransferJob(kind: .copy, sources: [file], destination: folder, control: JobControl(), rule: .ask, options: .init())
        copy.cloudOperations[file] = UUID()
        #expect(throws: (any Error).self) { _ = try copy.transfer(file, into: folder) }
        #expect(throws: DropboxError.sourceChanged) {
            _ = try provider.uploadTransfer(file, in: folder, named: "untouched", replacing: target, expectedRevision: "", operationID: UUID())
        }
        #expect(requests.value == 0 && scratch.read("untouched") == "safe")
        #expect(try journal.all().isEmpty)
        for native in [true, false] {
            let source = native ? target : try scratch.folder("Folder")
            let job = RemoteTransferJob(kind: .move, sources: [source], destination: folder, control: JobControl(), rule: .ask, options: .init())
            var record = CloudTransferRecord(operationID: UUID(), kind: "move", source: source, destinationFolder: folder)
            record.batchID = job.cloudBatchID
            record.topLevel = true
            record.destinationAccount = try provider.transferAccount(folder)
            record.phase = .transferring
            record.native = native
            if native {
                record.name = item.name
                record.sourceAccount = record.destinationAccount
                record.sourceSnapshot = .init(
                    item: client.contentSource.remoteItem(DropboxItem(id: item.id, name: item.name, tag: "folder", path: "/prior/Folder")))
                var child = DropboxOperation(operationID: UUID(), kind: "files/move_v2", path: item.id)
                child.phase = "done"
                child.destination = item.pathDisplay
                child.result = item
                try client.journal.save(child)
                record.childOperationID = child.operationID
            } else {
                record.sourceFingerprint = JobJournal.Fingerprint(source)
                record.targetURL = target
            }
            try journal.save(record)
            job.cloudOperations[source] = record.operationID
            #expect(try job.transfer(source, into: folder) == target)
            #expect(try journal.load(record.operationID)?.phase == .done)
            #expect(job.completed[source] == target && job.movedItems[source] == target)
            if !native { #expect(!FileManager.default.fileExists(atPath: source.path)) }
        }
        #expect(requests.value == 2)
    }

    @Test func cancelBeforeRetry() throws {
        let control = JobControl(policy: .init(retries: 2))
        var attempts = 0, notices = 0
        #expect(throws: (any Error).self) {
            try TransferRetry.run(
                control: control,
                notice: { message in
                    if message != nil { notices += 1; control.cancel() }
                }
            ) { () throws -> Void in
                attempts += 1
                throw URLError(.networkConnectionLost)
            }
        }
        #expect(control.isCancelled && attempts == 1 && notices == 1)
    }

    @Test func editConflictPreservesBoth() async throws {
        let scratch = try Scratch(), server = CountingTransferProvider(root: scratch.url)
        let remote = try #require(URL(string: "sftp://edit-conflict.invalid/work/draft"))
        let original = try scratch.file("work/draft", "baseline")
        let store = RemoteOpenCopyStore(remote: remote, root: try scratch.folder("isolated"))
        let requests = Locked(0)
        server.onDownload = { requests.change { $0 += 1 } }
        let first = try await store.open(provider: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: first.path)
        try Data("unsent".utf8).write(to: first)
        try Data("new server version".utf8).write(to: original)
        let latest = try await store.open(provider: server)
        #expect(requests.value == 2 && first != latest)
        #expect(try Data(contentsOf: first) == Data("unsent".utf8))
        #expect(try Data(contentsOf: latest) == Data("new server version".utf8))
        #expect(scratch.read("work/draft") == "new server version")
    }
}
#endif

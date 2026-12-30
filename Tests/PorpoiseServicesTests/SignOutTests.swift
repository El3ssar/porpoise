import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

/// Signing out leaves nothing of the account on this Mac: no copies, records, partial downloads, upload sessions or
/// credentials. A password typed into an address never stays in it.
@Suite(.serialized, .isolatedSettings) struct SignOutTests {
    /// Every path under `roots` that names the account (folders are named by its id).
    func traces(of id: UUID, in roots: [URL]) -> [String] {
        let needle = id.uuidString.lowercased()
        return roots.flatMap { root -> [String] in
            let all = FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []
            return all.filter { $0.lowercased().contains(needle) }.map { root.path + "/" + $0 }
        }
    }

    @MainActor @Test func disconnectingADriveAccountLeavesNothing() async throws {
        let fixture = FakeDriveServer.fixture("mutations.json")
        let server = try FakeDriveServer(fixture: fixture)
        let credentials = MemoryCredentials()
        let suite = "porpoise-signout-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DriveAccountStore(
            defaults: defaults, credentials: credentials, configuration: server.config, baseURL: server.base.appendingPathComponent("drive/v3/"))
        let browser = openInFakeBrowser
        let account = try await store.connect(openBrowser: browser)
        defer { RemoteFS.unregisterDrive(accountID: account.id) }
        let client = try #require(store.client(for: account.id))
        let fm = FileManager.default

        // An offline copy.
        let file = try await client.file("binary-a")
        let copy = try await client.offlineCopies().fetch(client.contentSource.remoteItem(file))
        #expect(fm.fileExists(atPath: copy.path))
        // Previews, opened files and edited copies (with a conflict copy) live in the account's folder.
        let folder = client.metadataCache.directory
        for path in ["Edits/binary-a/r1/s/report.txt", "Edits/binary-a/r1/s/Remote-report.txt", "OpenFiles/k/report.txt", "Previews/k/p.png"] {
            let url = folder.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("bytes".utf8).write(to: url)
        }
        // A transfer record with its partial download and its upload session.
        var record = DriveMutationRecord(operationID: UUID(), accountID: account.id, kind: "upload", name: "big.mov")
        record.hasSession = true
        record.downloadOperationID = UUID()
        try client.mutationJournal.save(record)
        let partial = client.mutationJournal.partial(try #require(record.downloadOperationID))
        try fm.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: partial)
        let sessionKey = server.config.clientID + ".upload-session"
        try credentials.save("https://www.googleapis.com/upload/drive/v3/files?upload_id=x", clientID: sessionKey, accountID: record.operationID)
        // Someone else's record stays.
        let other = DriveMutationRecord(operationID: UUID(), accountID: UUID(), kind: "upload")
        try client.mutationJournal.save(other)
        defer { try? client.mutationJournal.remove(other.operationID) }

        try await store.disconnect(account)

        #expect(!fm.fileExists(atPath: copy.path) && !fm.fileExists(atPath: folder.path) && !fm.fileExists(atPath: partial.path))
        #expect(try client.mutationJournal.all(accountID: account.id).isEmpty)
        #expect(try client.mutationJournal.load(other.operationID) != nil)
        #expect(try credentials.read(clientID: sessionKey, accountID: record.operationID) == nil)
        #expect(try credentials.read(clientID: server.config.clientID, accountID: account.id) == nil)
        let roots = [Settings.supportFolder, Settings.cachesFolder, CloudOffline.shared.root, client.mutationJournal.folder]
        #expect(traces(of: account.id, in: roots).isEmpty, "\(traces(of: account.id, in: roots))")
    }

    @Test func driveExportCannotOverwriteOrAdoptASubstituteDuringNetworkWaits() async throws {
        let scratch = try Scratch()
        let journal = DriveMutationJournal(folder: scratch.url)
        let unrelated = Data("unrelated".utf8)
        for replaceDuringLoad in [true, false] {
            let id = UUID(), partial = journal.partial(id)
            let download = CloudStagedDownload.Transfer.data {
                if replaceDuringLoad { try unrelated.write(to: partial, options: .atomic) }
                return Data("export".utf8)
            }
            await #expect(throws: CloudTransferError.sourceChanged) {
                try await CloudStagedDownload.run(
                    journal: journal, operationID: id, context: .init(), transfer: download, checksum: nil,
                    prepare: { _ in DriveMutationRecord(operationID: id, accountID: UUID(), kind: "download") },
                    fetch: { _, _ in throw CloudTransferError.invalidResponse },
                    verify: { try unrelated.write(to: partial, options: .atomic) }, finish: { _, _ in })
            }
            #expect(try Data(contentsOf: partial) == unrelated)
            #expect(try journal.load(id)?.phase == .transferring)
            #expect(try journal.load(id)?.fingerprint != JobJournal.Fingerprint(partial))
        }
    }

    @MainActor @Test func driveDisconnectRemovesExportAfterRevisionCheckFails() async throws {
        let server = try FakeDriveServer()
        let store = server.accountStore()
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        defer { RemoteFS.unregisterDrive(accountID: account.id) }
        let client = try #require(store.client(for: account.id))
        let journal = client.mutationJournal
        let id = UUID(), partial = journal.partial(id)
        defer {
            try? FileManager.default.removeItem(at: partial)
            try? journal.remove(id)
        }
        let document = try await client.file("doc-a")
        try await server.control(["changeRevisionDuringDownload": true])
        await #expect(throws: DriveMutationError.sourceChanged) {
            try await client.downloadToStaging(document, operationID: id)
        }
        let record = try #require(try journal.load(id))
        #expect(record.phase == .transferring)
        #expect(try Data(contentsOf: partial) == Data("fixture bytes".utf8))
        #expect(record.fingerprint == JobJournal.Fingerprint(partial))
        try await store.disconnect(account)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(try journal.load(id) == nil)
    }

    @MainActor @Test func driveDisconnectPreservesReplacedPartialAndCanRetry() async throws {
        let server = try FakeDriveServer()
        let store = server.accountStore()
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        defer { RemoteFS.unregisterDrive(accountID: account.id) }
        let client = try #require(store.client(for: account.id))
        let journal = client.mutationJournal
        let id = UUID(), fm = FileManager.default
        let partial = journal.partial(id)
        try fm.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: partial)
            try? journal.remove(id)
        }
        try Data("owned".utf8).write(to: partial)
        var record = DriveMutationRecord(operationID: id, accountID: account.id, kind: "download")
        record.destinationURL = partial
        record.fingerprint = JobJournal.Fingerprint(partial)
        try journal.save(record)
        let replacement = Data("unrelated".utf8)
        try replacement.write(to: partial, options: .atomic)
        await #expect(throws: DriveMutationError.sourceChanged) { try await store.disconnect(account) }
        #expect(try Data(contentsOf: partial) == replacement)
        #expect(try journal.load(id) == record)
        #expect(store.accounts.contains(account))
        await #expect(throws: DriveError.removalIncomplete) {
            try await store.reauthorize(account) { url in
                Issue.record("A partially removed account opened a browser")
                openInFakeBrowser(url)
            }
        }
        #expect(!store.connecting)
        #expect(try Data(contentsOf: partial) == replacement)

        try fm.removeItem(at: partial)
        try fm.createDirectory(at: partial, withIntermediateDirectories: false)
        let unrelated = partial.appendingPathComponent("keep")
        try replacement.write(to: unrelated)
        await #expect(throws: DriveMutationError.sourceChanged) { try await store.disconnect(account) }
        #expect(try Data(contentsOf: unrelated) == replacement)
        #expect(try journal.load(id) == record)

        try fm.removeItem(at: partial)
        try await store.disconnect(account)
        #expect(try journal.load(id) == nil)
        #expect(store.accounts.isEmpty)
    }

    @MainActor @Test func driveDisconnectRemovesOwnedDownloadButNotAnotherAccountsChild() async throws {
        let server = try FakeDriveServer()
        let store = server.accountStore()
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        defer { RemoteFS.unregisterDrive(accountID: account.id) }
        let client = try #require(store.client(for: account.id))
        let journal = client.mutationJournal
        var own = DriveMutationRecord(operationID: UUID(), accountID: account.id, kind: "download")
        let foreign = DriveMutationRecord(operationID: UUID(), accountID: UUID(), kind: "download")
        let fm = FileManager.default
        let partial = journal.partial(own.operationID), other = journal.partial(foreign.operationID)
        try fm.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            for entry in [own, foreign] {
                try? fm.removeItem(at: journal.partial(entry.operationID))
                try? journal.remove(entry.operationID)
            }
        }
        try Data("owned".utf8).write(to: partial)
        try Data("foreign".utf8).write(to: other)
        own.downloadOperationID = foreign.operationID
        own.fingerprint = JobJournal.Fingerprint(partial)
        try journal.save(own)
        try journal.save(foreign)
        try await store.disconnect(account)
        #expect(!fm.fileExists(atPath: partial.path))
        #expect(try journal.load(own.operationID) == nil)
        #expect(try Data(contentsOf: other) == Data("foreign".utf8))
        #expect(try journal.load(foreign.operationID) == foreign)
    }

    @Test func passwordsInAddressesGoToTheKeychain() {
        let store = MemoryCredentials()
        let typed = URL(string: "ftp://alex:s%40cret@files.example.com/pub/")!
        let kept = RemoteFS.storingPassword(typed, in: store)
        #expect(kept.absoluteString == "ftp://alex@files.example.com/pub/" && kept.password == nil)
        #expect(store.password(server: "files.example.com", account: "alex", scheme: "ftp") == "s@cret")
        // Other schemes lose the password too, without storing it; no password, no change.
        let sftp = RemoteFS.storingPassword(URL(string: "sftp://alex:pw@host/x")!, in: store)
        #expect(sftp.absoluteString == "sftp://alex@host/x" && store.password(server: "host", account: "alex", scheme: "sftp") == nil)
        #expect(RemoteFS.withoutPassword(URL(string: "ftp://alex@host/")!).absoluteString == "ftp://alex@host/")
        #expect(RemoteFS.withoutPassword(URL(fileURLWithPath: "/tmp")) == URL(fileURLWithPath: "/tmp"))
    }

    @MainActor @Test func placesNeverSaveAPassword() throws {
        let scratch = try Scratch()
        let file = scratch.path("places.json")
        let model = PlacesModel(storeURL: file)
        model.add(URL(string: "ftp://alex:hunter2@files.example.com/pub/")!, title: "Files")
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved.contains("files.example.com") && !saved.contains("hunter2"))
    }

    @Test func releaseBuildsIgnoreOverrides() {
        let defaults = MemoryDefaults()
        defaults.set("settings-key", forKey: "dropboxAppKey")
        let env = ["PORPOISE_DROPBOX_APP_KEY": "env-key"]
        #expect(DropboxConfiguration.selected(defaults: defaults, environment: env, testing: true).appKey == "env-key")
        // A release honours the user's own setting, never the environment.
        #expect(DropboxConfiguration.selected(defaults: defaults, environment: env, testing: false).appKey == "settings-key")
    }
}

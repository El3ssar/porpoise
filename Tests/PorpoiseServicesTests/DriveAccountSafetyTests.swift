import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct DriveAccountSafetyTests {
    @Test(arguments: [true, false]) func removalWinsOverPendingBrowser(reconnect: Bool) async throws {
        let server = try FakeDriveServer()
        let credentials = MemoryCredentials()
        let defaults = MemoryDefaults()
        let store = DriveAccountStore(
            defaults: defaults, credentials: credentials, configuration: server.config,
            baseURL: server.base.appendingPathComponent("drive/v3/"), automaticPolling: false)
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        let browser = AsyncStream<URL>.makeStream()
        let login = Task {
            if reconnect {
                return try await store.reauthorize(account) { browser.continuation.yield($0) }
            }
            return try await store.connect { browser.continuation.yield($0) }
        }
        var urls = browser.stream.makeAsyncIterator()
        let link = try #require(await urls.next())
        try await store.disconnect(account)
        openInFakeBrowser(link)
        await #expect(throws: DriveError.reconnect) { try await login.value }
        #expect(store.accounts.isEmpty && store.client(for: account.id) == nil)
        #expect(try credentials.read(clientID: server.config.clientID, accountID: account.id) == nil)
        #expect(server.accountStore(defaults: defaults).accounts.isEmpty)
        await #expect(throws: DriveError.reconnect) {
            try await store.reauthorize(account) { link in
                Issue.record("A disconnected account opened a browser")
                openInFakeBrowser(link)
            }
        }
    }

    @Test(arguments: [false, true]) func missingOfflineCacheOrReplacedPathCanFinishRemoval(replaced: Bool) async throws {
        let server = try FakeDriveServer()
        let store = server.accountStore()
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        defer { RemoteFS.unregisterDrive(accountID: account.id) }
        let client = try #require(store.client(for: account.id))
        let copies = try await client.offlineCopies()
        let directory = copies.directory
        let expected = try #require(client.contentSource.offlineDirectory)
        try #require(directory == expected && directory.lastPathComponent == account.id.uuidString)
        let fm = FileManager.default
        if replaced {
            let backup = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try fm.moveItem(at: directory, to: backup)
            defer { try? fm.removeItem(at: backup) }
            let replacement = Data("unrelated file".utf8)
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            let marker = directory.appendingPathComponent("unrelated")
            try replacement.write(to: marker)
            await #expect(throws: CloudContentError.changed) { try await store.disconnect(account) }
            #expect(try Data(contentsOf: marker) == replacement)
            #expect(store.accounts == [account])
            try fm.removeItem(at: directory)
            try fm.moveItem(at: backup, to: directory)
        } else {
            try fm.removeItem(at: directory)
        }
        try await store.disconnect(account)
        #expect(store.accounts.isEmpty)
        #expect(!fm.fileExists(atPath: directory.path))
    }

    @Test func damagedOrMissingEditRecordAfterRelaunchProtectsUnsentBytes() async throws {
        let server = try DriveMutationTests().server()
        let credentials = MemoryCredentials()
        let defaults = MemoryDefaults()
        func makeStore() -> DriveAccountStore {
            DriveAccountStore(
                defaults: defaults, credentials: credentials, configuration: server.config,
                baseURL: server.base.appendingPathComponent("drive/v3/"), automaticPolling: false)
        }
        let store = makeStore()
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        defer { RemoteFS.unregisterDrive(accountID: account.id) }
        let client = try #require(store.client(for: account.id))
        let edit = try await client.edits.open(client.file("binary-a"))
        let record = client.metadataCache.directory.appendingPathComponent("Edits").appendingPathComponent(edit.id.uuidString + ".json")
        let original = try Data(contentsOf: record)
        let unsent = Data("local changes".utf8)
        try unsent.write(to: edit.localURL)
        for missing in [false, true] {
            if missing { try FileManager.default.removeItem(at: record) } else { try Data("damaged".utf8).write(to: record) }
            let restored = makeStore()
            await #expect(throws: CloudConnectionError.unsentEdits) { try await restored.disconnect(account) }
            #expect(try Data(contentsOf: edit.localURL) == unsent)
            #expect(try credentials.read(clientID: server.config.clientID, accountID: account.id) == "fixture-refresh")
            #expect(restored.accounts == [account])
        }
        try original.write(to: record)
        let recovered = makeStore()
        let current = try #require(recovered.client(for: account.id))
        let saved = try await current.edits.save(edit.id)
        #expect(saved.headRevisionId != edit.file.headRevisionId)
        try await recovered.disconnect(account)
        #expect(!FileManager.default.fileExists(atPath: edit.localURL.path))
    }
}

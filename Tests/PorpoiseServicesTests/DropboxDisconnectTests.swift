import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@Suite(.serialized, .isolatedSettings) @MainActor struct DropboxDisconnectTests {
    private final class Fixture {
        let server: FakeDropboxServer
        let store: DropboxAccountStore
        let client: DropboxClient
        let shared: DropboxClient
        let id: UUID
        let credentials: MemoryCredentials
        @MainActor init() async throws {
            server = try FakeDropboxServer()
            credentials = MemoryCredentials()
            store = DropboxAccountStore(
                defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory)
            id = try await store.connect(openBrowser: openInFakeBrowser).id
            let connected = store.client(for: id)
            client = try #require(connected)
            shared = client.namespaceClient("shared-fixture")
        }
    }

    @Test func inactiveNamespaceOpenedCopiesAndEditsBlockRemoval() async throws {
        let f = try await Fixture()
        let copy = try await checkCloudCopyDisconnect(root: f.shared.metadataCache.directory.appendingPathComponent("Opened Copies")) {
            try await f.store.disconnect(f.id)
        }
        let edit = try await f.shared.edits.begin(f.shared.metadata("id:hello"))
        let saved = try Data(contentsOf: edit.localURL)
        try Data("unsent".utf8).write(to: edit.localURL)
        await #expect(throws: CloudConnectionError.unsentEdits) { try await f.store.disconnect(f.id) }
        #expect(try String(contentsOf: edit.localURL, encoding: .utf8) == "unsent")
        let record = edit.localURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(edit.id.uuidString + ".json")
        let backup = try Data(contentsOf: record)
        try FileManager.default.removeItem(at: record)
        await #expect(throws: CloudConnectionError.unsentEdits) { try await f.store.disconnect(f.id) }
        try Data("invalid".utf8).write(to: record)
        await #expect(throws: CloudConnectionError.unsentEdits) { try await f.store.disconnect(f.id) }
        try backup.write(to: record)
        try saved.write(to: edit.localURL)
        try await f.store.disconnect(f.id)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func unreadableEditsDoNotDisableForegroundFeed() async throws {
        let f = try await Fixture()
        let backend = DropboxCloudBackend(store: f.store, editing: .shared, automaticQuota: false)
        defer { backend.setActive(false); RemoteFS.registerCloud(nil, for: DropboxLocation(accountID: f.id).url) }
        let key = try #require(backend.accounts.first?.id)
        let namespace = f.shared.metadataCache.directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        let edits = namespace.appendingPathComponent("Edits")
        try Data("not a folder".utf8).write(to: edits)
        backend.setActive(true)
        func polls() async throws -> Int {
            try await f.server.requests().filter { $0["route"] as? String == "files/list_folder/longpoll" }.count
        }
        try await expectEventually { try await polls() > 0 }
        let rejection: Error? = await withCheckedContinuation { continuation in
            backend.remove(key) { continuation.resume(returning: $0) }
        }
        #expect(rejection as? CloudConnectionError == .unsentEdits)
        let before = try await polls()
        try await expectEventually { try await polls() > before }
        try FileManager.default.removeItem(at: edits)
        let success: Error? = await withCheckedContinuation { continuation in
            backend.remove(key) { continuation.resume(returning: $0) }
        }
        #expect(success == nil)
    }

    @Test func damagedJournalPreservesBothOfflineStoresAndRetrySucceeds() async throws {
        let f = try await Fixture()
        let root = try await f.client.offlineCopies()
        let shared = try await f.shared.offlineCopies()
        let folder = f.shared.journal.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let damaged = folder.appendingPathComponent("damaged.json")
        try Data().write(to: damaged)
        await #expect(throws: CloudJournalError.invalidRecord) { try await f.store.disconnect(f.id) }
        #expect(try await f.client.offlineCopies() === root)
        #expect(try await f.shared.offlineCopies() === shared)
        #expect(try f.credentials.read(clientID: f.server.config.appKey, accountID: f.id) == "fixture-refresh")
        try FileManager.default.removeItem(at: damaged)
        // Simulate retry after the previous attempt retired a source.
        try await CloudAccountWipe.offlineCopies(f.client.contentSource.accountID)
        try await f.store.disconnect(f.id)
        #expect(CloudOffline.shared.dropboxSourceIDs(account: f.id).isEmpty)
        #expect(f.store.accounts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.client.directory.path))
    }
}

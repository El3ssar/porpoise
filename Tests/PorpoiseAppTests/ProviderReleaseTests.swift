#if DEBUG && M10_CONNECTED
import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import PorpoiseServicesTestSupport
import Testing
@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings)
struct ProviderReleaseTests {
    @Test func noProductionStoreWithoutQualification() async throws {
        for key in ["", "fixture"] {
            var created = [CloudProvider]()
            let backend = AppDelegate.productionCloudBackend(catalog: {
                CloudProviderDescriptor.catalog(
                    dropbox: .init(appKey: key), oneDrive: .init(clientID: "fixture"),
                    box: .init(clientID: "fixture", clientSecret: key))
            }) { provider in
                created.append(provider)
                return DemoCloudBackend()
            }
            let expected: Set<CloudProvider> = key.isEmpty ? [.googleDrive, .oneDrive] : [.googleDrive, .dropbox, .oneDrive, .box]
            #expect(Set(backend.backends.keys) == expected)
            #expect(Set(created) == expected && created.count == expected.count)
        }
        try await checkMetadata()
    }

    private func checkMetadata() async throws {
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let scratch = try Scratch(), id = UUID()
        defer { RemoteFS.use(nil, for: DropboxLocation(accountID: id).url) }
        let good = DropboxItem(id: "id:expected", name: "example", path: "/example", rev: "old")
        let reply = Locked(good)
        let backend = try Self.savedDropbox(
            id: id, directory: scratch.url, editing: CloudEditCoordinator(),
            metadata: { _ in reply.value }, prepare: { _ in }, record: { _ in })
        let client = try #require(backend.store.client(for: id))
        for bad in [
            DropboxItem(id: "id:other", name: "example", rev: "old"),
            DropboxItem(id: good.id, name: "example", tag: "deleted"),
            DropboxItem(id: good.id, name: "example", tag: "folder", rev: "old"),
            DropboxItem(id: good.id, name: "example", tag: "folder", size: 0),
            DropboxItem(id: good.id, name: "example", tag: "folder", contentHash: "unexpected"),
            DropboxItem(id: good.id, name: "example", tag: "unknown"),
        ] {
            reply.change { $0 = bad }
            await #expect(throws: (any Error).self) { _ = try await client.metadata(good.id) }
            #expect(client.metadataCache.file(good.id) == nil && client.metadataCache.file(bad.id) == nil)
            if bad.tag == "deleted" {
                #expect(try await client.metadata(good.id, includeDeleted: true) == bad)
                #expect(client.metadataCache.file(good.id) == nil)
            }
        }
        reply.change { $0 = good }
        #expect(try await client.metadata(good.id) == good)
        #expect(client.metadataCache.file(good.id) == good)
        let folder = DropboxItem(id: "id:folder", name: "folder", tag: "folder", path: "/folder")
        reply.change { $0 = folder }
        await #expect(throws: (any Error).self) { _ = try await client.metadata(good.id, includeDeleted: true) }
        #expect(client.metadataCache.file(good.id) == good && client.metadataCache.file(folder.id) == nil)
        #expect(try await client.metadata("/folder") == folder)
        #expect(try await client.metadata(folder.id) == folder)
    }

    @Test func blockedReconnectDoesNotDispatch() {
        Settings.store.removeObject(forKey: "oneDriveClientID")
        Settings.store.removeObject(forKey: "boxClientID")
        for provider in [CloudProvider.box, .oneDrive, .googleDrive] {
            let item = CloudAccount(id: UUID().uuidString, provider: provider, email: "", displayName: "Fixture", canWrite: false)
            let fake = DemoCloudBackend(accounts: [item])
            let accounts = CloudAccounts()
            accounts.backend = fake
            var refused = false
            let stop = accounts.signInAgain(item.id, openBrowser: { _ in Issue.record("Unexpected browser") }) {
                if case .failure = $0 { refused = true }
            }
            #expect(refused == (provider != .googleDrive))
            #expect(fake.browserRequests.count == (provider == .googleDrive ? 1 : 0))
            stop()
        }
    }
}
#endif

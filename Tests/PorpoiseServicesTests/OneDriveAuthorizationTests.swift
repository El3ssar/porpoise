import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@Suite(.serialized, .isolatedSettings) @MainActor struct OneDriveAuthorizationTests {
    private struct Credentials: CloudCredentialStore {
        let memory = MemoryCredentials()
        func read(clientID: String, accountID: UUID) throws -> String? {
            try memory.read(clientID: clientID, accountID: accountID)
        }
        func save(_ token: String, clientID: String, accountID: UUID) throws {
            if token == "write-failure" { throw CloudCredentialError.invalidResponse }
            try memory.save(token, clientID: clientID, accountID: accountID)
        }
        func remove(clientID: String, accountID: UUID) throws {
            try memory.remove(clientID: clientID, accountID: accountID)
        }
    }

    private actor Identity {
        var scope = "https://graph.microsoft.com/User.Read https://graph.microsoft.com/Files.ReadWrite"
        var refresh = "original"
        var drive = FakeGraphServer.drive
        var profiles = 0
        func change(scope: String = "Files.ReadWrite User.Read", refresh: String, drive: String = FakeGraphServer.drive) {
            self.scope = scope
            self.refresh = refresh
            self.drive = drive
        }
        func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let fields: [String: Any]
            switch url.lastPathComponent {
            case "token":
                fields = ["access_token": "fixture", "token_type": "Bearer", "refresh_token": refresh, "expires_in": 3600, "scope": scope]
            case "me":
                profiles += 1
                fields = ["id": "person", "mail": "sample@example.invalid"]
            case "drive": fields = ["id": drive]
            default: throw URLError(.unsupportedURL)
            }
            return (
                try JSONSerialization.data(withJSONObject: fields),
                try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
    }

    @Test func partialAndFailedGrantsPreserveTheWorkingAccount() async throws {
        let server = try FakeGraphServer()
        let credentials = Credentials()
        let identity = Identity()
        let store = OneDriveAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory,
            http: CloudHTTPTransport(send: { try await identity.send($0) }))
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        let client = try #require(store.client(for: account.id))
        let scoped = client.driveClient(FakeGraphServer.otherDrive)
        let requests = try #require((try await server.stats())["authorize"] as? [[String: String]])
        #expect(requests.first?["scope"] == "offline_access User.Read Files.ReadWrite")
        func login() async throws -> OneDriveAccount { try await store.connect(expected: account, openBrowser: openInFakeBrowser) }
        func stored() throws -> String? { try credentials.read(clientID: server.config.clientID, accountID: account.id) }
        for partial in ["User.Read Files.Read", "Files.ReadWrite", "User.Read https://other.invalid/Files.ReadWrite", ""] {
            await identity.change(scope: partial, refresh: "wrong-scope")
            await #expect(throws: OneDriveError.reconnect) { try await login() }
        }
        await identity.change(refresh: " ")
        await #expect(throws: OneDriveError.invalidResponse) { try await login() }
        #expect(await identity.profiles == 1)
        await identity.change(refresh: "other-drive", drive: "different")
        await #expect(throws: CloudConnectionError.wrongAccount) { try await login() }
        await identity.change(refresh: "write-failure")
        await #expect(throws: CloudCredentialError.self) { try await login() }
        #expect(store.client(for: account.id) === client)
        #expect(scoped.eligible())
        #expect(try stored() == "original")
        await identity.change(refresh: "replacement")
        #expect(try await login() == account)
        #expect(try stored() == "replacement")
        #expect(!scoped.eligible())
        await #expect(throws: OneDriveError.reconnect) { try await scoped.metadata("item") }
        try await store.disconnect(account.id)
        #expect(try stored() == nil)
    }

    @Test func bearerRequestsRejectRedirectsWithoutChangingUnsignedTransport() async throws {
        let server = try FakeGraphServer()
        let client = try server.client()
        // The loopback consent route redirects to a 200 response on this same host.
        let redirect = server.config.authorizationURL.appending(queryItems: [
            .init(name: "redirect_uri", value: server.base.appendingPathComponent("stats").absoluteString),
            .init(name: "state", value: "test"),
        ])
        let request = try client.request(redirect)
        await #expect(throws: OneDriveError.api(302, "")) { try await client.send(request, idempotent: true) }
        let (_, response) = try await client.http.response(request)
        #expect(response.statusCode == 200)
        #expect(response.url?.lastPathComponent == "stats")
    }

    @Test func removalFencesAPendingSignIn() async throws {
        let server = try FakeGraphServer()
        let credentials = MemoryCredentials()
        let store = OneDriveAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory)
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        let browser = AsyncStream<URL>.makeStream()
        let login = Task {
            try await store.connect(expected: account) { browser.continuation.yield($0) }
        }
        var urls = browser.stream.makeAsyncIterator()
        let link = try #require(await urls.next())
        try await store.disconnect(account.id)
        openInFakeBrowser(link)
        await #expect(throws: OneDriveError.reconnect) { try await login.value }
        #expect(store.accounts.isEmpty)
        #expect(try credentials.read(clientID: server.config.clientID, accountID: account.id) == nil)
    }

    @Test func disconnectPreflightsInactiveDrivesAndCanRetry() async throws {
        let server = try FakeGraphServer()
        let credentials = MemoryCredentials()
        let store = OneDriveAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory)
        let id = try await store.connect(openBrowser: openInFakeBrowser).id
        let client = try #require(store.client(for: id))
        let shared = client.driveClient(FakeGraphServer.otherDrive)
        let copy = try await checkCloudCopyDisconnect(root: shared.metadataCache.directory.appendingPathComponent("Opened Copies")) {
            try await store.disconnect(id)
        }
        let edit = try await shared.edits.begin(shared.metadata("OTHER!inside"))
        let original = try Data(contentsOf: edit.localURL)
        try Data("pending".utf8).write(to: edit.localURL)
        await #expect(throws: CloudConnectionError.unsentEdits) { try await store.disconnect(id) }
        #expect(try Data(contentsOf: edit.localURL) == Data("pending".utf8))
        try original.write(to: edit.localURL)
        let offline = try await shared.offlineCopies()
        try FileManager.default.createDirectory(at: shared.journal.folder, withIntermediateDirectories: true)
        let damaged = shared.journal.folder.appendingPathComponent("damaged.json")
        try Data().write(to: damaged)
        await #expect(throws: CloudJournalError.invalidRecord) { try await store.disconnect(id) }
        #expect(try await shared.offlineCopies() === offline)
        try FileManager.default.removeItem(at: damaged)
        try await store.disconnect(id)
        #expect(CloudOffline.shared.oneDriveSourceIDs(account: id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!shared.eligible())
    }
}

import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@MainActor struct DropboxReauthorizationTests {
    private struct Credentials: CloudCredentialStore {
        let memory = MemoryCredentials()
        func read(clientID: String, accountID: UUID) throws -> String? {
            try memory.read(clientID: clientID, accountID: accountID)
        }
        func save(_ token: String, clientID: String, accountID: UUID) throws {
            if token == "fail-write" { throw CloudCredentialError.invalidResponse }
            try memory.save(token, clientID: clientID, accountID: accountID)
        }
        func remove(clientID: String, accountID: UUID) throws {
            try memory.remove(clientID: clientID, accountID: accountID)
        }
    }

    private actor Grant {
        var response = Data()
        var profiles = 0
        var cancelAfterProfile = false
        func cancelNextProfile() { cancelAfterProfile = true }
        func set(refresh: String? = "initial", scope: String? = DropboxConfiguration.scopes, type: String = "bearer", expiry: Int = 3600) throws {
            var fields: [String: Any] = ["access_token": "access", "token_type": type, "expires_in": expiry]
            fields["refresh_token"] = refresh
            fields["scope"] = scope
            response = try JSONSerialization.data(withJSONObject: fields)
        }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            if url.path == "/token" {
                return (response, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            if url.lastPathComponent == "get_current_account" { profiles += 1 }
            let (body, reply) = try await URLSession.shared.data(for: request)
            if cancelAfterProfile {
                cancelAfterProfile = false
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return (body, try #require(reply as? HTTPURLResponse))
        }
    }

    @Test func invalidGrantOrCredentialFailureLeavesSessionIntact() async throws {
        let server = try FakeDropboxServer()
        let grant = Grant()
        let credentials = Credentials()
        let store = DropboxAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory,
            http: CloudHTTPTransport(send: { try await grant.send($0) }))
        try await grant.set(refresh: nil)
        await #expect(throws: DropboxError.reconnect) { try await store.connect(openBrowser: openInFakeBrowser) }
        #expect(store.accounts.isEmpty)
        try await grant.set()
        let user = try await store.connect(openBrowser: openInFakeBrowser)
        let client = try #require(store.client(for: user.id))
        func refresh() throws -> String? { try credentials.read(clientID: server.config.appKey, accountID: user.id) }
        func reconnect() async throws -> DropboxAccount { try await store.connect(expected: user, openBrowser: openInFakeBrowser) }
        let count = await grant.profiles
        try await grant.set(scope: "account_info.read files.content.read")
        await #expect(throws: DropboxError.reconnect) { try await reconnect() }
        try await grant.set(refresh: "")
        await #expect(throws: DropboxError.invalidResponse) { try await reconnect() }
        try await grant.set(type: "invalid")
        await #expect(throws: DropboxError.invalidResponse) { try await reconnect() }
        try await grant.set(expiry: 0)
        await #expect(throws: DropboxError.invalidResponse) { try await reconnect() }
        #expect(await grant.profiles == count)
        try await grant.set(refresh: "cancelled")
        await grant.cancelNextProfile()
        let cancelled = Task { try await reconnect() }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try await grant.set(refresh: "fail-write")
        await #expect(throws: CloudCredentialError.self) { try await reconnect() }
        #expect(store.client(for: user.id) === client)
        #expect(try await client.tokens.accessToken() == "access")
        #expect(try refresh() == "initial")
        try await grant.set(refresh: nil, scope: nil)
        #expect(try await reconnect() == user)
        #expect(try refresh() == "initial")
        try await grant.set(refresh: "replacement")
        #expect(try await reconnect() == user)
        #expect(try refresh() == "replacement")
    }

    @Test(arguments: [true, false]) func removalWinsOverPendingBrowser(reconnect: Bool) async throws {
        let server = try FakeDropboxServer()
        let credentials = MemoryCredentials()
        let store = DropboxAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory)
        let user = try await store.connect(openBrowser: openInFakeBrowser)
        let browser = AsyncStream<URL>.makeStream()
        let login = Task {
            try await store.connect(expected: reconnect ? user : nil) { browser.continuation.yield($0) }
        }
        var urls = browser.stream.makeAsyncIterator()
        let link = try #require(await urls.next())
        try await store.disconnect(user.id)
        openInFakeBrowser(link)
        await #expect(throws: DropboxError.reconnect) { try await login.value }
        #expect(store.accounts.isEmpty)
        #expect(store.client(for: user.id) == nil)
        #expect(try credentials.read(clientID: server.config.appKey, accountID: user.id) == nil)
        await #expect(throws: DropboxError.reconnect) {
            try await store.connect(expected: user) { _ in Issue.record("Stale reconnect opened a browser") }
        }
    }

    @Test func supersededRefreshCannotOverwriteReplacement() async throws {
        let credentials = MemoryCredentials()
        let id = UUID()
        try credentials.save("initial", clientID: "fixture", accountID: id)
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let tokens = CloudOAuthSession(clientID: "fixture", accountID: id, credentials: credentials) { _ in
            started.continuation.yield()
            var wait = release.stream.makeAsyncIterator()
            _ = await wait.next()
            return CloudOAuthToken(access_token: "stale", expires_in: 3600, refresh_token: "stale", token_type: "bearer")
        }
        let refresh = Task { try await tokens.accessToken() }
        var events = started.stream.makeAsyncIterator()
        _ = await events.next()
        let replacement = try await tokens.replacingBrowserGrant(
            .init(access_token: "fresh", expires_in: 3600, refresh_token: "fresh", token_type: "bearer"))
        release.continuation.finish()
        await #expect(throws: CloudOAuthSessionError.self) { try await refresh.value }
        #expect(try credentials.read(clientID: "fixture", accountID: id) == "fresh")
        await #expect(throws: CloudOAuthSessionError.self) { try await tokens.accessToken() }
        #expect(try await replacement.accessToken() == "fresh")
    }
}

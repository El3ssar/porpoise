import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@Suite(.serialized, .isolatedSettings) @MainActor struct BoxAuthorizationTests {
    private final class Credentials: CloudCredentialStore, @unchecked Sendable {
        private let storage = MemoryCredentials()
        private let lock = NSLock()
        private var writes = 0
        private var failOnce = false
        func failNextWrite() { lock.withLock { failOnce = true } }
        var saves: Int { lock.withLock { writes } }
        func read(clientID: String, accountID: UUID) throws -> String? {
            try storage.read(clientID: clientID, accountID: accountID)
        }
        func save(_ token: String, clientID: String, accountID: UUID) throws {
            if token == "write-failure" { throw CloudCredentialError.invalidResponse }
            try lock.withLock {
                if failOnce { failOnce = false; throw CloudCredentialError.invalidResponse }
                writes += 1
            }
            try storage.save(token, clientID: clientID, accountID: accountID)
        }
        func remove(clientID: String, accountID: UUID) throws {
            try storage.remove(clientID: clientID, accountID: accountID)
        }
    }

    private actor Identity {
        var refresh = "first"
        var restricted = false
        var profiles = 0
        func change(_ token: String, restricted: Bool = false) {
            refresh = token; self.restricted = restricted
        }
        func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let fields: [String: Any]
            switch url.lastPathComponent {
            case "token":
                fields = [
                    "access_token": "fixture", "token_type": "bearer", "refresh_token": refresh, "expires_in": 3600,
                    "restricted_to": restricted ? [["scope": "item_download"]] : [],
                ]
            case "me":
                profiles += 1
                fields = ["id": "person", "login": "fixture@example.invalid"]
            case "revoke": fields = [:]
            default: throw URLError(.unsupportedURL)
            }
            return (
                try JSONSerialization.data(withJSONObject: fields),
                try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
    }

    @Test func registrationIsLocalAndNeverFallsBackToBundledCredentials() throws {
        let scratch = try Scratch()
        let folder = scratch.url.appendingPathComponent("BoxFixture.bundle")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.box.fixture", "BoxClientID": "bundled", "BoxClientSecret": "bundled-fixture"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(
            to: folder.appendingPathComponent("Contents/Info.plist"))
        let bundle = try #require(Bundle(url: folder))
        let environment = ["PORPOISE_BOX_CLIENT_ID": "env", "PORPOISE_BOX_CLIENT_SECRET": "env-fixture"]
        let config = BoxConfiguration.selected(defaults: MemoryDefaults(), environment: environment, bundle: bundle, testing: false)
        #expect(!config.isConfigured)
        #expect(config.clientID.isEmpty && config.clientSecret.isEmpty)
    }

    @Test func newGrantMustBeUnrestrictedAndReplaceRotatedCredentialsSafely() async throws {
        let server = try FakeBoxServer()
        let credentials = Credentials()
        let identity = Identity()
        let store = BoxAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory,
            http: CloudHTTPTransport(send: { try await identity.send($0) }))
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        let client = try #require(store.client(for: account.id))
        func login() async throws -> BoxAccount { try await store.connect(expected: account, openBrowser: openInFakeBrowser) }
        func stored() throws -> String? { try credentials.read(clientID: server.config.clientID, accountID: account.id) }
        await identity.change("narrow", restricted: true)
        await #expect(throws: BoxError.reconnect) { try await login() }
        await identity.change("  ")
        await #expect(throws: BoxError.reconnect) { try await login() }
        #expect(await identity.profiles == 1)
        await identity.change("write-failure")
        await #expect(throws: CloudCredentialError.self) { try await login() }
        #expect(store.client(for: account.id) === client)
        #expect(try stored() == "first")
        await identity.change("first")
        await #expect(throws: BoxError.reconnect) { try await client.tokens.accessToken(rejectedToken: "fixture") }
        await identity.change("new")
        #expect(try await login() == account)
        #expect(try stored() == "new")
        #expect(!client.eligible())
        let staleOperation = UUID()
        await #expect(throws: CloudOAuthSessionError.self) {
            try await client.tokens.saveSecret("stale", id: staleOperation)
        }
        #expect(try await client.tokens.secret(staleOperation) == nil)
        try await store.disconnect(account.id)
        #expect(try stored() == nil)
    }

    @Test func bearerAndTokenRequestsNeverFollowRedirects() async throws {
        let server = try FakeBoxServer()
        let client = try server.client()
        let redirect = server.config.authorizationURL.appending(queryItems: [
            .init(name: "redirect_uri", value: server.base.appendingPathComponent("stats").absoluteString),
            .init(name: "state", value: "test"),
        ])
        let request = try client.request(redirect)
        await #expect(throws: BoxError.api(302, "")) { try await client.send(request, idempotent: true) }
        let (_, reply) = try await client.send(request, idempotent: true, client: client.unredirected)
        #expect(reply.statusCode == 302)
        var config = server.config
        config.tokenURL = redirect
        await #expect(throws: BoxError.api(302, "")) {
            try await BoxTokens.request(["grant_type": "authorization_code"], configuration: config, http: .init())
        }
    }

    @Test func disconnectPreflightIsRetryableAndBlocksLateReconnection() async throws {
        let server = try FakeBoxServer()
        let credentials = MemoryCredentials()
        let store = BoxAccountStore(
            defaults: MemoryDefaults(), credentials: credentials, configuration: server.config, directory: server.directory)
        let account = try await store.connect(openBrowser: openInFakeBrowser)
        let client = try #require(store.client(for: account.id))
        let offline = try await client.offlineCopies()
        try FileManager.default.createDirectory(at: client.journal.folder, withIntermediateDirectories: true)
        let damaged = client.journal.folder.appendingPathComponent("damaged.json")
        try Data().write(to: damaged)
        await #expect(throws: CloudJournalError.invalidRecord) { try await store.disconnect(account.id) }
        #expect(try await client.offlineCopies() === offline)
        try FileManager.default.removeItem(at: damaged)
        let browser = AsyncStream<URL>.makeStream()
        let login = Task {
            try await store.connect(expected: account) { browser.continuation.yield($0) }
        }
        var urls = browser.stream.makeAsyncIterator()
        let link = try #require(await urls.next())
        try await store.disconnect(account.id)
        openInFakeBrowser(link)
        await #expect(throws: BoxError.reconnect) { try await login.value }
        #expect(store.accounts.isEmpty)
        #expect(try credentials.read(clientID: server.config.clientID, accountID: account.id) == nil)
    }

    @Test func failedRotationRetriesLocalPersistenceBeforeAnyNetworkCall() async throws {
        let server = try FakeBoxServer()
        try await server.configure(["strictRotation": true])
        let credentials = Credentials()
        let account = UUID()
        let key = server.config.clientID
        try credentials.save("fixture-refresh", clientID: key, accountID: account)
        let session = BoxTokens.session(configuration: server.config, accountID: account, credentials: credentials)
        let first = try await session.accessToken()
        credentials.failNextWrite()
        await #expect(throws: CloudCredentialError.self) { try await session.accessToken(rejectedToken: first) }
        #expect(try credentials.read(clientID: key, accountID: account) == "fixture-refresh-1")
        let second = try await session.accessToken()
        #expect(first != second)
        #expect(try await server.stats()["tokens"] as? Int == 2)
        #expect(try credentials.read(clientID: key, accountID: account) == "fixture-refresh-2")
        credentials.failNextWrite()
        await #expect(throws: CloudCredentialError.self) { try await session.accessToken(rejectedToken: second) }
        #expect(try await session.disconnect() == "fixture-refresh-3")
        await #expect(throws: CloudOAuthSessionError.self) { try await session.accessToken() }
        #expect(try credentials.read(clientID: key, accountID: account) == nil)
    }

    @Test func failedRotationCannotOverwriteANewBrowserGrant() async throws {
        let credentials = Credentials()
        let id = UUID()
        try credentials.save("first", clientID: "test", accountID: id)
        let session = CloudOAuthSession(clientID: "test", accountID: id, credentials: credentials) { _ in
            .init(access_token: "expired", expires_in: 3600, refresh_token: "rotation", token_type: "bearer")
        }
        credentials.failNextWrite()
        await #expect(throws: CloudCredentialError.self) { try await session.accessToken() }
        let fresh = try await session.replacingBrowserGrant(
            .init(access_token: "fresh", expires_in: 3600, refresh_token: "new-grant", token_type: "bearer"))
        await #expect(throws: CloudOAuthSessionError.self) { try await session.accessToken() }
        #expect(try await session.disconnect() == nil)
        #expect(try await fresh.accessToken() == "fresh")
        #expect(try credentials.read(clientID: "test", accountID: id) == "new-grant")
    }

    @Test func concurrentRefreshWaitersCommitEachRotationOnce() async throws {
        let server = try FakeBoxServer()
        try await server.configure(["strictRotation": true])
        let credentials = Credentials()
        let account = UUID()
        let key = server.config.clientID
        try credentials.save("fixture-refresh", clientID: key, accountID: account)
        let tokens = BoxTokens.session(configuration: server.config, accountID: account, credentials: credentials)
        for turn in 1...3 {
            let rejected = turn == 1 ? nil : try await tokens.accessToken()
            let observed = try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<24 { group.addTask { try await tokens.accessToken(rejectedToken: rejected) } }
                var values = Set<String>()
                for try await value in group { values.insert(value) }
                return values
            }
            #expect(observed.count == 1)
            #expect(try credentials.read(clientID: key, accountID: account) == "fixture-refresh-\(turn)")
            #expect(credentials.saves == turn + 1)
        }
        #expect(try await server.stats()["tokens"] as? Int == 3)
    }
}

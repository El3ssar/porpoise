import Foundation
import PorpoiseCore

/// Box accounts: loopback sign-in, the same person checks, refresh credentials, persisted account metadata, reconnect
/// and disconnect.
@MainActor public final class BoxAccountStore {
    public static let shared = BoxAccountStore(directory: defaultDirectory)
    // A launch without a registration must not open the account store. Remember
    // which saved accounts need local recovery before their next registration.
    private static let pendingHoldsKey = "boxPendingEditHolds"
    public static func noteMissingRegistration() {
        let defaults = Settings.store
        let records = CloudAccountRecords<BoxAccount>(defaults: defaults, key: "boxAccounts", clientField: "clientID")
        let ids = records.load().map { $0.account.id.uuidString }
        if !ids.isEmpty { defaults.set(ids, forKey: pendingHoldsKey) }
    }
    func needsHold(_ id: UUID) -> Bool {
        defaults.stringArray(forKey: Self.pendingHoldsKey)?.contains(id.uuidString) == true
    }
    func setHold(_ id: UUID, _ pending: Bool) {
        var ids = Set(defaults.stringArray(forKey: Self.pendingHoldsKey) ?? [])
        if pending { ids.insert(id.uuidString) } else { ids.remove(id.uuidString) }
        if ids.isEmpty { defaults.removeObject(forKey: Self.pendingHoldsKey) } else { defaults.set(Array(ids), forKey: Self.pendingHoldsKey) }
    }
    static var defaultDirectory: URL {
        if CredentialStores.isIsolated, !Settings.isTesting {
            let suite = TestEnvironment.defaultsSuite.value() ?? "tests"
            return FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-box-" + cloudObjectKey(suite))
        }
        return Settings.supportFolder.appendingPathComponent("Box")
    }
    public private(set) var accounts: [BoxAccount] = []
    /// OK, offline or waiting to be signed in again, per account.
    public let status = CloudAccountStatus()
    private let signIn = CloudSignIn(provider: "Box")
    private var changing = Set<UUID>()
    public var connecting: Bool { signIn.inProgress }
    public var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let credentials: any CloudCredentialStore
    private let registration: BoxRegistration
    private let http: CloudHTTPTransport
    private let directory: URL
    private let records: CloudAccountRecords<BoxAccount>
    private var saved: [CloudAccountRecords<BoxAccount>.Record] = []
    private var clients: [UUID: BoxClient] = [:]
    public init(
        defaults: UserDefaults = Settings.store, credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "box"),
        configuration: BoxConfiguration? = nil, directory: URL, http: CloudHTTPTransport = .init()
    ) {
        #if DEBUG
        CloudProviderDescriptor.observeBlockedAccess?("boxStore")
        #endif
        self.defaults = defaults; self.credentials = credentials; self.directory = directory; self.http = http
        records = CloudAccountRecords(defaults: defaults, key: "boxAccounts", clientField: "clientID")
        if configuration == nil, Settings.isTesting, let raw = TestEnvironment.boxFake.value(), let fake = URL(string: raw), fake.scheme == "http",
            fake.host == "127.0.0.1"
        {
            registration = BoxRegistration(
                defaults: defaults,
                fixed: BoxConfiguration(
                    clientID: "porpoise-box-fixture", clientSecret: "porpoise-box-fixture-secret",
                    authorizationURL: fake.appendingPathComponent("auth"),
                    tokenURL: fake.appendingPathComponent("oauth2/token"), revokeURL: fake.appendingPathComponent("oauth2/revoke"),
                    apiURL: fake.appendingPathComponent("2.0"), uploadURL: fake.appendingPathComponent("upload/2.0"), longPollTimeout: 5))
        } else {
            registration = BoxRegistration(defaults: defaults, fixed: configuration)
        }
        saved = records.load(); accounts = saved.map(\.account)
        status.onChange = { [weak self] in self?.onChange?() }
        for record in saved { install(record.account, configuration: config(clientID: record.clientID)) }
    }
    /// The configuration in use; an account keeps the application it signed in with.
    private func config(clientID: String? = nil) -> BoxConfiguration {
        let current = registration.current()
        guard let clientID, clientID != current.clientID else { return current }
        // Keep a saved account dormant if another application is selected. Never pair credentials across clients.
        return BoxConfiguration(clientID: clientID, clientSecret: "")
    }
    private func session(_ id: UUID, clientID: String) -> CloudOAuthSession {
        BoxTokens.session(clientID: clientID, accountID: id, credentials: credentials, http: http) { [registration] in registration.current() }
    }
    private func install(_ account: BoxAccount, configuration: BoxConfiguration, session: CloudOAuthSession? = nil) {
        let tokens = session ?? self.session(account.id, clientID: configuration.clientID)
        let client = BoxClient(
            accountID: account.id, configuration: configuration, tokens: tokens, directory: directory.appendingPathComponent(account.id.uuidString),
            http: http,
            eligible: { [registration, id = configuration.clientID] in
                let current = registration.current()
                return current.isConfigured && current.clientID == id
            })
        client.onReachability = { [weak self, weak client] error in
            Task { @MainActor [weak client] in
                guard let self, let client, self.clients[account.id] === client else { return }
                self.status.record(account.id, error, signInNeeded: (error as? BoxError) == .reconnect)
            }
        }
        clients[account.id] = client
        status.track(account.id)
    }
    public func client(for id: UUID) -> BoxClient? { clients[id] }
    public func connect(expected: BoxAccount? = nil, openBrowser: @escaping @MainActor (URL) -> Void) async throws -> BoxAccount {
        let initialAccounts = accounts
        if let expected {
            guard accounts.contains(expected), !changing.contains(expected.id) else { throw BoxError.reconnect }
        }
        let configuration = config(clientID: expected.flatMap { account in saved.first { $0.account.id == account.id }?.clientID })
        guard configuration.matches(config()) else { throw BoxError.reconnect }
        return try await signIn.run(listener: { try CloudOAuthLoopback() }, email: \.email) { listener in
            let transaction = try BoxOAuthTransaction(configuration: configuration, redirectURL: listener.redirectURL)
            openBrowser(transaction.authorizationURL)
            let callback = try await listener.callback()
            guard configuration.matches(config()) else { throw BoxError.reconnect }
            let token = try await transaction.exchange(callback, http: http)
            try Task.checkCancellation()
            // The short-lived access token identifies the person before any refresh credential is kept.
            var request = URLRequest(url: configuration.apiURL.appendingPathComponent("users/me"))
            request.setValue("Bearer " + token.access_token, forHTTPHeaderField: "Authorization")
            let (bytes, response) = try await http.withoutRedirects.response(request)
            try Task.checkCancellation()
            try BoxClient.check(bytes, response)
            struct Me: Decodable { var id: String; var name: String?; var login: String? }
            let me = try JSONDecoder().decode(Me.self, from: bytes)
            guard !me.id.isEmpty, let email = me.login, !email.isEmpty else { throw BoxError.invalidResponse }
            if let prior = initialAccounts.first(where: { $0.userID == me.id }), !accounts.contains(prior) {
                throw BoxError.reconnect
            }
            try CloudSignIn.check(expected: expected?.id, isExpected: expected?.userID == me.id, existing: accounts.first { $0.userID == me.id }?.id)
            let account = BoxAccount(id: expected?.id ?? UUID(), userID: me.id, email: email, displayName: me.name ?? email)
            guard configuration.matches(config()) else { throw BoxError.reconnect }
            guard changing.insert(account.id).inserted else { throw CloudConnectionError.busy }
            defer { changing.remove(account.id) }
            let tokens: CloudOAuthSession
            if let old = clients[account.id] {
                tokens = try await old.tokens.replacingBrowserGrant(token)
                old.retire()
                await old.changes.stop()
            } else {
                guard token.refresh_token != nil else { throw BoxError.reconnect }
                tokens = session(account.id, clientID: configuration.clientID)
                try Task.checkCancellation()
                try await tokens.accept(token)
            }
            // Read the latest records after all suspension points. Other accounts may have been removed.
            var updated = saved.filter { $0.account.id != account.id }
            updated.append(.init(account: account, clientID: configuration.clientID))
            do {
                try records.save(updated)
            } catch {
                if let expected {
                    install(expected, configuration: configuration, session: tokens)
                    onChange?()
                } else {
                    _ = try await tokens.disconnect()
                }
                throw error
            }
            saved = updated; accounts = saved.map(\.account)
            install(account, configuration: configuration, session: tokens)
            onChange?()
            return account
        }
    }
    /// Signing out revokes the sign-in at Box (best effort) and forgets every credential and copy here.
    public func disconnect(_ id: UUID) async throws {
        guard let client = clients[id] else { return }
        guard changing.insert(id).inserted else { throw CloudConnectionError.busy }
        defer { changing.remove(id) }
        guard await client.edits.pending().isEmpty else { throw CloudConnectionError.unsentEdits }
        let owned = directory.appendingPathComponent(id.uuidString)
        let key = "box:" + id.uuidString.lowercased()
        await CloudTransferJournal.stop(account: key)
        // Drain transfers before reading their journals. A rejected preflight leaves this account usable.
        let sessions: [UUID]
        do {
            sessions = try await CloudDisconnect<BoxItem, BoxOperation>.checkNamespaces(
                in: owned, hash: BoxContentHash.hash, hasSession: \.hasSession)
        } catch {
            CloudTransferJournal.allow(account: key)
            throw error
        }
        await client.changes.stop()
        try await CloudAccountWipe.offlineCopies(key)
        client.retire()
        if let refresh = try await client.tokens.disconnect() {
            let current = registration.current()
            if current.clientID == client.configuration.clientID && current.isConfigured {
                await BoxTokens.revoke(refresh, configuration: current, http: http)
            }
        }
        for session in sessions { try await client.tokens.removeSecret(session) }
        try CloudAccountWipe.transfers(key)
        try CloudAccountWipe.remove(owned)
        clients[id] = nil; status.forget(id); saved.removeAll { $0.account.id == id }; try persist()
    }
    private func persist() throws {
        try records.save(saved); accounts = saved.map(\.account); onChange?()
    }
}

/// Reuse the local registration across API calls. Settings updates bump the revision,
/// so checking whether an account is active does not read Keychain on every request.
private final class BoxRegistration: @unchecked Sendable {
    private let defaults: UserDefaults
    private let fixed: BoxConfiguration?
    private let lock = NSLock()
    private var cached: (id: String, revision: UInt64, configuration: BoxConfiguration)?
    init(defaults: UserDefaults, fixed: BoxConfiguration?) {
        self.defaults = defaults; self.fixed = fixed
    }
    func current() -> BoxConfiguration {
        if let fixed { return fixed }
        let id = defaults.string(forKey: "boxClientID") ?? ""
        let revision = BoxApplicationSecret.revision
        if let cached = lock.withLock({ cached }), cached.id == id, cached.revision == revision {
            return cached.configuration
        }
        let configuration = BoxConfiguration.selected(defaults: defaults)
        lock.withLock { cached = (id, revision, configuration) }
        return configuration
    }
}

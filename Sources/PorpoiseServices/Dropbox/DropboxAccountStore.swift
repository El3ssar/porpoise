import Foundation
import PorpoiseCore

/// Dropbox account lifecycle and persisted account metadata.
@MainActor public final class DropboxAccountStore {
    public static let shared = DropboxAccountStore(directory: defaultDirectory)

    // A launch without a registration must not open the account store. Remember
    // which saved accounts need local recovery before their next registration.
    private static let pendingHoldsKey = "dropboxPendingEditHolds"
    public static func noteMissingRegistration() {
        let defaults = Settings.store
        let records = CloudAccountRecords<DropboxAccount>(defaults: defaults, key: "dropboxAccounts", clientField: "appKey")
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
            return FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-dropbox-" + cloudObjectKey(suite))
        }
        return Settings.supportFolder.appendingPathComponent("Dropbox")
    }
    public private(set) var accounts: [DropboxAccount] = []
    /// OK, offline or waiting to be signed in again, per account.
    public let status = CloudAccountStatus()
    private let signIn = CloudSignIn(provider: "Dropbox")
    private var changing = Set<UUID>()
    public var connecting: Bool { signIn.inProgress }
    public var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let credentials: any CloudCredentialStore
    private let configuration: DropboxConfiguration?
    private let http: CloudHTTPTransport
    private let directory: URL
    private let records: CloudAccountRecords<DropboxAccount>
    private var saved: [CloudAccountRecords<DropboxAccount>.Record] = []
    private var clients: [UUID: DropboxClient] = [:]
    public init(
        defaults: UserDefaults = Settings.store, credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "dropbox"),
        configuration: DropboxConfiguration? = nil, directory: URL, http: CloudHTTPTransport = .init()
    ) {
        self.defaults = defaults; self.credentials = credentials; self.directory = directory; self.http = http
        records = CloudAccountRecords(defaults: defaults, key: "dropboxAccounts", clientField: "appKey")
        if configuration == nil, Settings.isTesting, let raw = TestEnvironment.dropboxFake.value(),
            let fake = URL(string: raw), fake.scheme == "http", fake.host == "127.0.0.1"
        {
            self.configuration = DropboxConfiguration(
                appKey: "porpoise-dropbox-fixture", loopbackPort: 0, authorizationURL: fake.appendingPathComponent("auth"),
                tokenURL: fake.appendingPathComponent("token"), apiURL: fake.appendingPathComponent("2"),
                contentURL: fake.appendingPathComponent("2"), notifyURL: fake.appendingPathComponent("2"))
        } else {
            self.configuration = configuration
        }
        saved = records.load(); accounts = saved.map(\.account)
        status.onChange = { [weak self] in self?.onChange?() }
        for record in saved { install(record.account, configuration: config(appKey: record.clientID)) }
    }
    private func config(appKey: String? = nil) -> DropboxConfiguration {
        var config = configuration ?? .selected(defaults: defaults); if let appKey { config.appKey = appKey }; return config
    }
    private func install(_ account: DropboxAccount, configuration: DropboxConfiguration, session: CloudOAuthSession? = nil) {
        let tokens = session ?? DropboxTokens.session(configuration: configuration, accountID: account.id, credentials: credentials, http: http)
        let fixed = self.configuration
        let client = DropboxClient(
            accountID: account.id, configuration: configuration, tokens: tokens,
            namespaceID: account.rootNamespaceID, directory: directory.appendingPathComponent(account.id.uuidString),
            http: http,
            eligible: { [defaults] in
                let current = fixed ?? .selected(defaults: defaults)
                return current.isConfigured && current.appKey == configuration.appKey
            })
        client.onReachability = { [weak self, weak client] error in
            Task { @MainActor [weak client] in
                guard let self, let client, self.clients[account.id] === client else { return }
                self.status.record(account.id, error, signInNeeded: (error as? DropboxError) == .reconnect)
            }
        }
        clients[account.id] = client
        status.track(account.id)
    }
    public func client(for id: UUID) -> DropboxClient? { clients[id] }
    public func connect(expected: DropboxAccount? = nil, openBrowser: @escaping @MainActor (URL) -> Void) async throws -> DropboxAccount {
        let initialAccounts = accounts
        if let expected {
            guard accounts.contains(expected), !changing.contains(expected.id) else { throw DropboxError.reconnect }
        }
        let configuration = config(appKey: expected.flatMap { account in saved.first { $0.account.id == account.id }?.clientID })
        guard configuration.isConfigured, configuration.appKey == config().appKey else { throw DropboxError.reconnect }
        return try await signIn.run(listener: { try configuration.makeLoopbackListener() }, email: \.email) { listener in
            let transaction = try DropboxOAuthTransaction(configuration: configuration, redirectURL: listener.redirectURL)
            openBrowser(transaction.authorizationURL)
            let callback = try await listener.callback()
            guard config().appKey == configuration.appKey else { throw DropboxError.reconnect }
            let token = try await transaction.exchange(callback, http: http.withoutRedirects)
            try Task.checkCancellation()
            guard token.token_type.lowercased() == "bearer", token.expires_in > 0, !token.access_token.isEmpty,
                token.access_token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                token.refresh_token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true
            else { throw DropboxError.invalidResponse }
            if let scope = token.scope {
                let granted = Set(scope.split(separator: " "))
                guard granted.isSuperset(of: DropboxConfiguration.scopes.split(separator: " ")) else { throw DropboxError.reconnect }
            }
            // Use the short-lived access token to identify the account before persisting any refresh credential.
            var request = URLRequest(url: configuration.apiURL.appendingPathComponent("users/get_current_account"))
            request.httpMethod = "POST"; request.setValue("Bearer " + token.access_token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.httpBody = Data("null".utf8)
            let (bytes, response) = try await http.withoutRedirects.response(request)
            try Task.checkCancellation()
            try DropboxClient.check(bytes, response)
            struct Profile: Decodable {
                struct Name: Decodable { var display_name: String }
                struct Root: Decodable { var root_namespace_id: String; var home_namespace_id: String }
                var account_id: String; var email: String; var name: Name; var root_info: Root
            }
            let profile = try JSONDecoder().decode(Profile.self, from: bytes)
            guard !profile.account_id.isEmpty, !profile.email.isEmpty, !profile.root_info.root_namespace_id.isEmpty else {
                throw DropboxError.invalidResponse
            }
            // A callback started before removal cannot silently reconnect the removed account,
            // even if sign-in started from “Add account” instead of “Sign in again”.
            if let prior = initialAccounts.first(where: { $0.accountID == profile.account_id }), !accounts.contains(prior) {
                throw DropboxError.reconnect
            }
            try CloudSignIn.check(
                expected: expected?.id, isExpected: expected?.accountID == profile.account_id,
                existing: accounts.first { $0.accountID == profile.account_id }?.id)
            let account = DropboxAccount(
                id: expected?.id ?? UUID(), accountID: profile.account_id, email: profile.email,
                displayName: profile.name.display_name, rootNamespaceID: profile.root_info.root_namespace_id,
                homeNamespaceID: profile.root_info.home_namespace_id)
            guard config().appKey == configuration.appKey else { throw DropboxError.reconnect }
            guard changing.insert(account.id).inserted else { throw CloudConnectionError.busy }
            defer { changing.remove(account.id) }
            let tokens: CloudOAuthSession
            if let old = clients[account.id] {
                tokens = try await old.tokens.replacingBrowserGrant(token)
                await old.changes.stop()
            } else {
                guard token.refresh_token != nil else { throw DropboxError.reconnect }
                tokens = DropboxTokens.session(configuration: configuration, accountID: account.id, credentials: credentials, http: http)
                try Task.checkCancellation()
                try await tokens.accept(token)
            }
            // Read the latest records after all suspension points. Other accounts may have been removed.
            var updated = saved.filter { $0.account.id != account.id }
            updated.append(.init(account: account, clientID: configuration.appKey))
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
    public func disconnect(_ id: UUID) async throws {
        guard let client = clients[id] else { return }
        guard changing.insert(id).inserted else { throw CloudConnectionError.busy }
        defer { changing.remove(id) }
        guard await client.edits.pending().isEmpty else { throw CloudConnectionError.unsentEdits }
        let owned = directory.appendingPathComponent(id.uuidString)
        let key = "dropbox:" + id.uuidString.lowercased()
        await CloudTransferJournal.stop(account: key)
        // Drain transfers before reading their journals. A rejected preflight leaves this account usable.
        let sessions: [UUID]
        do {
            sessions = try await CloudDisconnect<DropboxItem, DropboxOperation>.checkNamespaces(
                in: owned, hash: DropboxContentHash.hash, hasSession: \.hasSession)
        } catch {
            CloudTransferJournal.allow(account: key)
            throw error
        }
        await client.changes.stop()
        // The entire offline tree lives inside owned. Retire only live stores. Reopening a retired
        // source would make a failed credential or journal cleanup impossible to retry.
        for sourceID in CloudOffline.shared.dropboxSourceIDs(account: id) {
            try await CloudAccountWipe.offlineCopies(sourceID)
        }
        // An access token for Dropbox's revoke, read before the credentials are forgotten here.
        let access = try? await client.tokens.accessToken()
        _ = try await client.tokens.disconnect()
        // Not waited for: a slow or failed revoke never holds up or fails signing out here.
        if let access {
            Task.detached { [configuration = client.configuration, http] in
                await DropboxTokens.revoke(access, configuration: configuration, http: http)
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

import Foundation
import PorpoiseCore

/// OneDrive accounts: PKCE loopback sign-in, the same person checks, refresh credentials, persisted account metadata,
/// reconnect and disconnect.
@MainActor public final class OneDriveAccountStore {
    public static let shared = OneDriveAccountStore(directory: defaultDirectory)
    // A launch without a registration must not open the account store. Remember
    // which saved accounts need local recovery before their next registration.
    private static let pendingHoldsKey = "oneDrivePendingEditHolds"
    public static func noteMissingRegistration() {
        let defaults = Settings.store
        let records = CloudAccountRecords<OneDriveAccount>(defaults: defaults, key: "oneDriveAccounts", clientField: "clientID")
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
            return FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-onedrive-" + cloudObjectKey(suite))
        }
        return Settings.supportFolder.appendingPathComponent("OneDrive")
    }
    public private(set) var accounts: [OneDriveAccount] = []
    /// OK, offline or waiting to be signed in again, per account.
    public let status = CloudAccountStatus()
    private let signIn = CloudSignIn(provider: "OneDrive")
    private var changing = Set<UUID>()
    public var connecting: Bool { signIn.inProgress }
    public var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let credentials: any CloudCredentialStore
    private let configuration: OneDriveConfiguration?
    private let http: CloudHTTPTransport
    private let directory: URL
    private let records: CloudAccountRecords<OneDriveAccount>
    private var saved: [CloudAccountRecords<OneDriveAccount>.Record] = []
    private var clients: [UUID: OneDriveClient] = [:]
    public init(
        defaults: UserDefaults = Settings.store, credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "onedrive"),
        configuration: OneDriveConfiguration? = nil, directory: URL, http: CloudHTTPTransport = .init()
    ) {
        #if DEBUG
        CloudProviderDescriptor.observeBlockedAccess?("oneDriveStore")
        #endif
        self.defaults = defaults; self.credentials = credentials; self.directory = directory; self.http = http
        records = CloudAccountRecords(defaults: defaults, key: "oneDriveAccounts", clientField: "clientID")
        if configuration == nil, Settings.isTesting, let raw = TestEnvironment.oneDriveFake.value(),
            let fake = URL(string: raw), fake.scheme == "http", fake.host == "127.0.0.1"
        {
            self.configuration = OneDriveConfiguration(
                clientID: "porpoise-onedrive-fixture", loopbackPort: 0, authorizationURL: fake.appendingPathComponent("auth"),
                tokenURL: fake.appendingPathComponent("token"), graphURL: fake.appendingPathComponent("v1.0"), pollInterval: 2)
        } else {
            self.configuration = configuration
        }
        saved = records.load(); accounts = saved.map(\.account)
        status.onChange = { [weak self] in self?.onChange?() }
        for record in saved { install(record.account, configuration: config(clientID: record.clientID)) }
    }
    private func config(clientID: String? = nil) -> OneDriveConfiguration {
        var config = configuration ?? .selected(defaults: defaults); if let clientID { config.clientID = clientID }; return config
    }
    private func install(_ account: OneDriveAccount, configuration: OneDriveConfiguration, session: CloudOAuthSession? = nil) {
        let tokens = session ?? OneDriveTokens.session(configuration: configuration, accountID: account.id, credentials: credentials, http: http)
        let fixed = self.configuration
        let client = OneDriveClient(
            accountID: account.id, configuration: configuration, tokens: tokens, driveID: account.driveID,
            directory: directory.appendingPathComponent(account.id.uuidString), http: http,
            eligible: { [defaults] in
                let current = fixed ?? .selected(defaults: defaults)
                return current.isConfigured && current.clientID == configuration.clientID
            })
        client.onReachability = { [weak self, weak client] error in
            Task { @MainActor [weak client] in
                guard let self, let client, self.clients[account.id] === client else { return }
                self.status.record(account.id, error, signInNeeded: (error as? OneDriveError) == .reconnect)
            }
        }
        clients[account.id] = client
        status.track(account.id)
    }
    public func client(for id: UUID) -> OneDriveClient? { clients[id] }
    public func connect(expected: OneDriveAccount? = nil, openBrowser: @escaping @MainActor (URL) -> Void) async throws -> OneDriveAccount {
        let initialAccounts = accounts
        if let expected {
            guard accounts.contains(expected), !changing.contains(expected.id) else { throw OneDriveError.reconnect }
        }
        let configuration = config(clientID: expected.flatMap { account in saved.first { $0.account.id == account.id }?.clientID })
        guard configuration.isConfigured, configuration.clientID == config().clientID else { throw OneDriveError.reconnect }
        return try await signIn.run(listener: { try configuration.makeLoopbackListener() }, email: \.email) { listener in
            let transaction = try OneDriveOAuthTransaction(configuration: configuration, redirectURL: listener.redirectURL)
            openBrowser(transaction.authorizationURL)
            let callback = try await listener.callback()
            guard config().clientID == configuration.clientID else { throw OneDriveError.reconnect }
            let token = try await transaction.exchange(callback, http: http)
            try Task.checkCancellation()
            // The short-lived access token identifies the person and their drive before any refresh credential is kept.
            func read<T: Decodable>(_ path: String) async throws -> T {
                var request = URLRequest(url: configuration.graphURL.appendingPathComponent(path))
                request.setValue("Bearer " + token.access_token, forHTTPHeaderField: "Authorization")
                let (bytes, response) = try await http.withoutRedirects.response(request); try Task.checkCancellation();
                try OneDriveClient.check(bytes, response)
                return try JSONDecoder().decode(T.self, from: bytes)
            }
            struct Me: Decodable { var id: String; var displayName: String?; var mail: String?; var userPrincipalName: String? }
            struct Drive: Decodable { var id: String; var driveType: String? }
            let me: Me = try await read("me"), drive: Drive = try await read("me/drive")
            guard !me.id.isEmpty, !drive.id.isEmpty, let email = me.mail ?? me.userPrincipalName, !email.isEmpty else {
                throw OneDriveError.invalidResponse
            }
            if let prior = initialAccounts.first(where: { $0.userID == me.id }), !accounts.contains(prior) {
                throw OneDriveError.reconnect
            }
            try CloudSignIn.check(
                expected: expected?.id, isExpected: expected?.userID == me.id && expected?.driveID == drive.id,
                existing: accounts.first { $0.userID == me.id }?.id)
            let account = OneDriveAccount(
                id: expected?.id ?? UUID(), userID: me.id, email: email, displayName: me.displayName ?? email, driveID: drive.id,
                driveType: drive.driveType ?? "personal")
            guard config().clientID == configuration.clientID else { throw OneDriveError.reconnect }
            guard changing.insert(account.id).inserted else { throw CloudConnectionError.busy }
            defer { changing.remove(account.id) }
            let tokens: CloudOAuthSession
            if let old = clients[account.id] {
                tokens = try await old.tokens.replacingBrowserGrant(token)
                old.retire()
                await old.changes.stop()
            } else {
                guard token.refresh_token != nil else { throw OneDriveError.reconnect }
                tokens = OneDriveTokens.session(configuration: configuration, accountID: account.id, credentials: credentials, http: http)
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
    /// Microsoft has no revocation of one refresh token for a public client (revokeSignInSessions would sign the person
    /// out everywhere): signing out forgets every credential here, and the sign-in lapses at Microsoft unused.
    public func disconnect(_ id: UUID) async throws {
        guard let client = clients[id] else { return }
        guard changing.insert(id).inserted else { throw CloudConnectionError.busy }
        defer { changing.remove(id) }
        guard await client.edits.pending().isEmpty else { throw CloudConnectionError.unsentEdits }
        let owned = directory.appendingPathComponent(id.uuidString)
        let key = "onedrive:" + id.uuidString.lowercased()
        await CloudTransferJournal.stop(account: key)
        // Drain transfers before reading their journals. A rejected preflight leaves this account usable.
        let sessions: [UUID]
        do {
            sessions = try await CloudDisconnect<OneDriveItem, OneDriveOperation>.checkNamespaces(
                in: owned, hash: OneDriveContentHash.hash, hasSession: \.hasSession)
        } catch {
            CloudTransferJournal.allow(account: key)
            throw error
        }
        await client.changes.stop()
        // The entire offline tree lives inside owned. Retire only live stores. Reopening a retired
        // source would make a failed credential or journal cleanup impossible to retry.
        for sourceID in CloudOffline.shared.oneDriveSourceIDs(account: id) {
            try await CloudAccountWipe.offlineCopies(sourceID)
        }
        client.retire()
        _ = try await client.tokens.disconnect()
        for session in sessions { try await client.tokens.removeSecret(session) }
        try CloudAccountWipe.transfers(key)
        try CloudAccountWipe.remove(owned)
        clients[id] = nil; status.forget(id); saved.removeAll { $0.account.id == id }; try persist()
    }
    private func persist() throws {
        try records.save(saved); accounts = saved.map(\.account); onChange?()
    }
}

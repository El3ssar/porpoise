import Combine
import Darwin
import Foundation
import PorpoiseCore

/// Main-thread account metadata and lifecycle. Credentials never enter UserDefaults or notifications.
@MainActor
public final class DriveAccountStore: ObservableObject {
    public static let shared = DriveAccountStore()
    @Published public private(set) var accounts: [DriveAccount] = []
    /// OK, offline or waiting to be signed in again, per account.
    public let status = CloudAccountStatus()
    private let signIn = CloudSignIn(provider: "Google Drive")
    public var connecting: Bool { signIn.inProgress }
    private struct Profile: Decodable { var sub: String; var email: String; var name: String?; var picture: URL? }
    private let defaults: UserDefaults
    private let automaticPolling: Bool
    private let credentials: any DriveCredentialStore
    private let http: DriveHTTP
    private let configuration: DriveOAuthConfiguration?
    private let baseURL: URL
    private let records: CloudAccountRecords<DriveAccount>
    private var saved: [CloudAccountRecords<DriveAccount>.Record] = []
    private var clients: [UUID: DriveClient] = [:]
    @Published public private(set) var writeAccess: [UUID: Bool] = [:]
    private var managers: [UUID: DriveTokenManager] = [:]
    private enum Removal { case revoking, retiring(CloudOfflineStore), offlineWiped }
    private var removals: [UUID: Removal] = [:]
    private var changing: Set<UUID> = []

    public init(
        defaults: UserDefaults = Settings.store, credentials: any DriveCredentialStore = CredentialStores.drive(),
        http: DriveHTTP = DriveHTTP(), configuration: DriveOAuthConfiguration? = nil,
        baseURL: URL = URL(string: "https://www.googleapis.com/drive/v3/")!, automaticPolling: Bool = true
    ) {
        self.automaticPolling = automaticPolling
        self.defaults = defaults; self.credentials = credentials; self.http = http
        records = CloudAccountRecords(defaults: defaults, key: "googleDriveAccounts", clientField: "clientID")
        if configuration == nil, Settings.isTesting,
            let raw = TestEnvironment.driveFake.value(), let fake = URL(string: raw),
            fake.scheme == "http", fake.host == "127.0.0.1"
        {
            self.configuration = DriveOAuthConfiguration(
                clientID: "porpoise-fixture", authorizationURL: fake.appendingPathComponent("auth"),
                tokenURL: fake.appendingPathComponent("token"), revokeURL: fake.appendingPathComponent("revoke"),
                profileURL: fake.appendingPathComponent("userinfo"))
            self.baseURL = fake.appendingPathComponent("drive/v3/")
        } else {
            self.configuration = configuration; self.baseURL = baseURL
        }
        saved = records.load()
        accounts = saved.map(\.account)
        for record in saved { install(record.account, config: config(clientID: record.clientID)) }
        status.onChange = { [weak self] in self?.objectWillChange.send() }
    }

    public var clientIDOverride: String {
        get { defaults.string(forKey: "googleDriveClientID") ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "googleDriveClientID") }
    }

    private func config(clientID: String? = nil) -> DriveOAuthConfiguration {
        if var configuration {
            if let clientID { configuration.clientID = clientID }
            return configuration
        }
        // Overrides (environment, the hidden default) are for test instances only: a release uses the client it was built with.
        let env = Settings.isTesting ? ProcessInfo.processInfo.environment : [:]
        let override = Settings.isTesting && !clientIDOverride.isEmpty ? clientIDOverride : nil
        let selected =
            clientID ?? TestEnvironment.googleClientID.value(in: env) ?? override
            ?? (Bundle.main.object(forInfoDictionaryKey: "GoogleDriveClientID") as? String) ?? ""
        return DriveOAuthConfiguration(
            clientID: selected,
            clientSecret: TestEnvironment.googleClientSecret.value(in: env)
                ?? (Bundle.main.object(forInfoDictionaryKey: "GoogleDriveClientSecret") as? String))
    }

    private func install(_ account: DriveAccount, config: DriveOAuthConfiguration, authenticated: DriveTokenManager? = nil) {
        let manager = authenticated ?? DriveTokenManager(configuration: config, accountID: account.id, credentials: credentials, http: http)
        (RemoteFS.provider(for: DriveLocation(accountID: account.id).url) as? DriveProvider)?.invalidate()
        let client = DriveClient(accountID: account.id, tokens: manager, http: http, baseURL: baseURL) { [weak self] error in
            Task { @MainActor [weak self, weak manager] in
                guard let manager, self?.managers[account.id] === manager else { return }
                self?.status.record(
                    account.id, error, signInNeeded: (error as? DriveError) == .reconnect, skipped: (error as? DriveError) == .offline)
            }
        }
        status.track(account.id)
        if automaticPolling {
            client.startPolling()
            writeAccess[account.id] = nil
            Task { @MainActor [weak self] in
                let allowed = (try? await manager.requireWriteScope()) != nil
                guard self?.managers[account.id] === manager else { return }
                self?.writeAccess[account.id] = allowed
            }
        }
        managers[account.id] = manager; clients[account.id] = client
        RemoteFS.registerDrive(
            DriveProvider(accountID: account.id, client: client, accountName: account.displayName, accountEmail: account.email), accountID: account.id
        )
    }

    private func persist() throws {
        try records.save(saved)
        accounts = saved.map(\.account)
    }

    public func client(for accountID: UUID) -> DriveClient? { clients[accountID] }

    @discardableResult
    public func connect(openBrowser: @escaping @MainActor (URL) -> Void) async throws -> DriveAccount {
        try await authenticate(expected: nil, openBrowser: openBrowser)
    }

    @discardableResult
    public func reauthorize(_ account: DriveAccount, openBrowser: @escaping @MainActor (URL) -> Void) async throws -> DriveAccount {
        try await authenticate(expected: account, openBrowser: openBrowser)
    }

    private func authenticate(expected: DriveAccount?, openBrowser: @escaping @MainActor (URL) -> Void) async throws -> DriveAccount {
        let initial = saved
        if let expected {
            guard removals[expected.id] == nil else { throw DriveError.removalIncomplete }
            guard accounts.contains(expected), !changing.contains(expected.id) else { throw DriveError.reconnect }
        }
        let config = config(clientID: expected.flatMap { account in saved.first { $0.account.id == account.id }?.clientID })
        return try await signIn.run(
            listener: { () throws -> DriveLoopback in
                guard !config.clientID.isEmpty else { throw DriveError.configuration }
                return try DriveLoopback()
            }, email: \.email
        ) { listener in
            let transaction = try DriveOAuthTransaction(configuration: config, redirectURL: listener.redirectURL, loginHint: expected?.email)
            openBrowser(transaction.authorizationURL)
            let callback = try await listener.callback()
            let token = try await transaction.exchange(callback, http: http)
            try Task.checkCancellation()
            // Google can return identity alone when the user declines Drive in granular consent.
            // Do not install that grant or overwrite a working account during reauthorization.
            guard token.token_type.lowercased() == "bearer", token.expires_in > 0, !token.access_token.isEmpty,
                token.access_token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
            else { throw DriveError.invalidResponse }
            if let refresh = token.refresh_token, refresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw DriveError.reconnect
            }
            if let scope = token.scope, !DriveOAuthTransaction.grantsDrive(scope) { throw DriveError.needsWriteAccess }
            var request = URLRequest(url: config.profileURL)
            request.setValue("Bearer \(token.access_token)", forHTTPHeaderField: "Authorization")
            let data = try await http.data(request)
            try Task.checkCancellation()
            guard let profile = try? JSONDecoder().decode(Profile.self, from: data), !profile.sub.isEmpty, !profile.email.isEmpty else {
                throw DriveError.invalidResponse
            }
            // The browser may have stayed open while the user removed this account.
            let prior = initial.first { $0.account.subject == profile.sub && $0.clientID == config.clientID }
            let existing = saved.first { $0.account.subject == profile.sub && $0.clientID == config.clientID }
            guard prior?.account.id == existing?.account.id else { throw DriveError.reconnect }
            if let existing, removals[existing.account.id] != nil { throw DriveError.removalIncomplete }
            try CloudSignIn.check(expected: expected?.id, isExpected: expected?.subject == profile.sub, existing: existing?.account.id)
            let account = DriveAccount(
                id: existing?.account.id ?? UUID(), subject: profile.sub, email: profile.email,
                displayName: profile.name ?? profile.email, photoURL: profile.picture?.scheme == "https" ? profile.picture : nil)
            guard changing.insert(account.id).inserted else { throw CloudConnectionError.busy }
            defer { changing.remove(account.id) }
            let manager: DriveTokenManager
            if let old = managers[account.id] {
                manager = try await old.replacingBrowserGrant(token)
                await clients[account.id]?.clearCaches()
            } else {
                guard token.refresh_token != nil else { throw DriveError.reconnect }
                manager = DriveTokenManager(configuration: config, accountID: account.id, credentials: credentials, http: http)
                try await manager.accept(token)
            }
            install(account, config: config, authenticated: manager)
            saved.removeAll { $0.account.id == account.id }
            saved.append(.init(account: account, clientID: config.clientID))
            try persist()
            return account
        }
    }

    public func disconnect(_ account: DriveAccount) async throws {
        guard let manager = managers[account.id] else { return }
        guard changing.insert(account.id).inserted else { throw CloudConnectionError.busy }
        defer { changing.remove(account.id) }
        if let client = clients[account.id] {
            guard await client.edits.pending().isEmpty else { throw CloudConnectionError.unsentEdits }
            let folder = client.metadataCache.directory
            try await CloudDisconnect<DriveFile, DriveMutationRecord>.checkDriveEdits(in: folder.appendingPathComponent("Edits"))
            try await RemoteOpenCopyStore.checkUnchangedCopies(in: folder.appendingPathComponent("Opened Copies"))
        }
        await CloudTransferJournal.stop(account: account.id.uuidString.lowercased())
        // From here the manager can no longer accept a browser grant, even if cleanup has to be retried.
        if removals[account.id] == nil { removals[account.id] = .revoking }
        var failure: Error?
        do { try await manager.revoke() } catch let error as DriveError {
            if case .keychain = error { throw error }
            failure = error
        } catch { failure = error }
        (RemoteFS.provider(for: DriveLocation(accountID: account.id).url) as? DriveProvider)?.invalidate()
        let key = account.id.uuidString.lowercased()
        // Wiping retires the source before filesystem cleanup. Retry the original store, including
        // its resolved default cache path, without opening a new store or dropping a failed wipe.
        switch removals[account.id] {
        case .revoking:
            guard let client = clients[account.id] else { throw DriveError.removalIncomplete }
            removals[account.id] = .retiring(try await client.offlineCopies())
            try await CloudAccountWipe.offlineCopies(key)
            removals[account.id] = .offlineWiped
        case .retiring(let store):
            try await store.wipe()
            removals[account.id] = .offlineWiped
        case .offlineWiped: break
        case nil: throw DriveError.removalIncomplete
        }
        if let client = clients[account.id] {
            await client.clearCaches()
            try await forgetLocalData(client, manager: manager)
        }
        managers[account.id] = nil; clients[account.id] = nil; status.forget(account.id)
        removals[account.id] = nil
        writeAccess[account.id] = nil
        RemoteFS.unregisterDrive(accountID: account.id)
        saved.removeAll { $0.account.id == account.id }
        try persist()
        if let failure { throw failure }
    }
}

extension DriveAccountStore {
    /// Sign-out leaves nothing of the account on this Mac: its folder (metadata, previews, opened and edited copies,
    /// conflict copies), its transfer records with their partial downloads, and their upload sessions in the Keychain.
    func forgetLocalData(_ client: DriveClient, manager: DriveTokenManager) async throws {
        let journal = client.mutationJournal
        let records = try journal.all()
        let operations = Set(records.map(\.operationID))
        let foreignDownloads = Set(records.filter { $0.accountID != client.accountID }.compactMap(\.downloadOperationID))
        for record in records where record.accountID == client.accountID {
            try journal.claim(record.operationID)
            defer { journal.release(record.operationID) }
            guard try journal.load(record.operationID) == record else { throw DriveMutationError.sourceChanged }
            if record.kind == "download" {
                try journal.removePartial(record.operationID, owner: record)
            }
            // Legacy transfers can own a staged download without a separate download record.
            // A child with its own record is cleaned up only under that record's account and fingerprint.
            if let child = record.downloadOperationID, !operations.contains(child), !foreignDownloads.contains(child) {
                try journal.claim(child)
                defer { journal.release(child) }
                guard try journal.load(child) == nil else { throw DriveMutationError.sourceChanged }
                try journal.removePartial(child, owner: nil)
            }
            if record.hasSession { try await manager.removeSession(record.operationID) }
            try journal.remove(record.operationID)
        }
        try CloudAccountWipe.transfers(client.accountID.uuidString.lowercased())
        for folder in [client.metadataCache.directory, client.offlineDirectory].compactMap({ $0 }) { try CloudAccountWipe.remove(folder) }
    }
}

extension DriveMutationJournal {
    /// Never traverse a replacement directory or let a failed unlink erase the recovery record.
    fileprivate func removePartial(_ id: UUID, owner: DriveMutationRecord?) throws {
        let partial = partial(id)
        let directory = open(partial.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(directory) }
        var info = stat()
        let name = partial.lastPathComponent
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw DriveMutationError.sourceChanged }
        if let owner {
            guard owner.destinationURL == nil || owner.destinationURL == partial,
                let expected = owner.fingerprint, expected.inode == info.st_ino, JobJournal.Fingerprint(partial) == expected
            else { throw DriveMutationError.sourceChanged }
        }
        guard unlinkat(directory, name, 0) == 0, fsync(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

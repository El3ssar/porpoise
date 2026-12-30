import Foundation

public struct CloudOAuthToken: Decodable, Sendable {
    public let access_token: String
    public let expires_in: Double
    public let refresh_token: String?
    public let token_type: String
    public var scope: String? = nil
}
public enum CloudOAuthSessionError: Error { case reconnect, revoked }

protocol CloudReconnectFailure: Error { var needsSignIn: Bool { get } }
extension CloudOAuthSessionError: CloudReconnectFailure { var needsSignIn: Bool { true } }
extension DriveError: CloudReconnectFailure { var needsSignIn: Bool { self == .reconnect } }
extension DropboxError: CloudReconnectFailure { var needsSignIn: Bool { self == .reconnect } }
extension BoxError: CloudReconnectFailure { var needsSignIn: Bool { self == .reconnect } }
extension OneDriveError: CloudReconnectFailure { var needsSignIn: Bool { self == .reconnect } }

/// Coalesced refresh and sign-out fencing. Refresh tokens/session secrets use the injected credential store only.
public actor CloudOAuthSession {
    private let clientID: String
    private let accountID: UUID
    private let credentials: any CloudCredentialStore
    private let refresh: @Sendable (String) async throws -> CloudOAuthToken
    private var access: String?
    private var expiry = Date.distantPast
    private var refreshTask: Task<String, Error>?
    /// A rotating provider can consume the previous refresh token before local persistence succeeds.
    /// Keep a failed rotation in memory until its credential is saved, superseded or revoked.
    private var pendingRotation: (token: CloudOAuthToken, expiry: Date)?
    private var generation = 0
    private var disconnected = false
    private var relinquished = false
    private var requiresSignIn = false
    public private(set) var grantedScope: String?
    /// The coalesced refresh is a task of its own, so it doesn't inherit its first caller's executor: on a queue it
    /// always gets a thread, as a preview range read waiting on it must answer within its idle deadline (W-138).
    private static let refresher = QueueTaskExecutor(label: "porpoise.oauth-refresh", qos: .userInitiated)
    public init(
        clientID: String, accountID: UUID, credentials: any CloudCredentialStore,
        refresh: @escaping @Sendable (String) async throws -> CloudOAuthToken
    ) {
        self.clientID = clientID; self.accountID = accountID; self.credentials = credentials; self.refresh = refresh
    }
    /// Only an explicit invalid_grant proves that the saved credential itself is unusable.
    static func refreshRejection(_ data: Data) -> CloudOAuthSessionError {
        struct Rejection: Decodable { var error: String }
        return (try? JSONDecoder().decode(Rejection.self, from: data).error) == "invalid_grant" ? .revoked : .reconnect
    }
    public func accept(_ token: CloudOAuthToken) throws {
        try adopt(token, rotation: false)
    }
    private func adopt(_ token: CloudOAuthToken, rotation: Bool) throws {
        guard !disconnected else { throw CloudOAuthSessionError.reconnect }
        guard token.token_type.lowercased() == "bearer", !token.access_token.isEmpty, token.expires_in > 0 else {
            throw CloudOAuthError.invalidResponse
        }
        let expires = Date().addingTimeInterval(token.expires_in)
        if let refresh = token.refresh_token, !refresh.isEmpty {
            if rotation { pendingRotation = (token, expires) }
            try credentials.save(refresh, clientID: clientID, accountID: accountID)
            pendingRotation = nil
        }
        if let scope = token.scope { grantedScope = scope }
        access = token.access_token; expiry = expires
        requiresSignIn = false
    }
    private func retryRotation() throws {
        guard let pending = pendingRotation else { return }
        try accept(pending.token)
        expiry = pending.expiry
    }
    /// A browser grant supersedes outstanding refreshes only once its credential is safely stored.
    /// Checking and committing on this actor prevents a late refresh from replacing the new grant.
    func replacingBrowserGrant(_ token: CloudOAuthToken) throws -> CloudOAuthSession {
        try Task.checkCancellation()
        guard !disconnected else { throw CloudOAuthSessionError.reconnect }
        if token.refresh_token == nil {
            try retryRotation()
            guard let existing = try credentials.read(clientID: clientID, accountID: accountID),
                !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw CloudOAuthSessionError.reconnect }
        }
        try accept(token)
        generation += 1; disconnected = true; relinquished = true
        refreshTask?.cancel(); refreshTask = nil
        access = nil
        return CloudOAuthSession(clientID: clientID, accountID: accountID, credentials: credentials, refresh: refresh, accepted: token)
    }
    private init(
        clientID: String, accountID: UUID, credentials: any CloudCredentialStore,
        refresh: @escaping @Sendable (String) async throws -> CloudOAuthToken, accepted: CloudOAuthToken
    ) {
        self.clientID = clientID; self.accountID = accountID; self.credentials = credentials; self.refresh = refresh
        access = accepted.access_token; expiry = Date().addingTimeInterval(accepted.expires_in); grantedScope = accepted.scope
    }
    public func accessToken(rejectedToken: String? = nil) async throws -> String {
        guard !disconnected, !requiresSignIn else { throw CloudOAuthSessionError.reconnect }
        try retryRotation()
        if let access, access != rejectedToken, expiry.timeIntervalSinceNow > 60 { return access }
        let epoch = generation
        if refreshTask == nil {
            guard let token = try credentials.read(clientID: clientID, accountID: accountID) else { throw CloudOAuthSessionError.reconnect }
            let refresh = self.refresh
            refreshTask = Task(executorPreference: Self.refresher) { [self] in
                let result: Result<CloudOAuthToken, Error>
                do { result = .success(try await refresh(token)) } catch { result = .failure(error) }
                return try await completeRefresh(result, epoch: epoch)
            }
        }
        let token = try await refreshTask!.value
        guard !disconnected, generation == epoch else { throw CloudOAuthSessionError.reconnect }
        return token
    }
    /// Only the shared task commits a rotated credential. Late waiters must never overwrite
    /// a subsequent refresh, clear its task, or retry a failed credential write.
    private func completeRefresh(_ result: Result<CloudOAuthToken, Error>, epoch: Int) throws -> String {
        guard !disconnected, generation == epoch else { throw CloudOAuthSessionError.reconnect }
        defer { refreshTask = nil }
        do {
            let token = try result.get()
            try adopt(token, rotation: true)
            return token.access_token
        } catch {
            access = nil
            if (error as? any CloudReconnectFailure)?.needsSignIn == true {
                requiresSignIn = true
                if case .revoked? = error as? CloudOAuthSessionError {
                    try? credentials.remove(clientID: clientID, accountID: accountID)
                }
            }
            throw error
        }
    }
    public func secret(_ id: UUID) throws -> String? { try credentials.read(clientID: clientID + ".upload-session", accountID: id) }
    public func saveSecret(_ value: String, id: UUID) throws {
        guard !disconnected else { throw CloudOAuthSessionError.reconnect }
        try credentials.save(value, clientID: clientID + ".upload-session", accountID: id)
    }
    public func removeSecret(_ id: UUID) throws { try credentials.remove(clientID: clientID + ".upload-session", accountID: id) }
    /// Forget locally before a provider's optional network revoke. A late refresh cannot re-save credentials.
    public func disconnect() throws -> String? {
        // A superseded actor no longer owns the stored credential. A failed removal may still retry.
        guard !relinquished else { return nil }
        generation += 1; disconnected = true
        refreshTask?.cancel(); refreshTask = nil
        let token = try pendingRotation?.token.refresh_token ?? credentials.read(clientID: clientID, accountID: accountID) ?? access
        try credentials.remove(clientID: clientID, accountID: accountID)
        relinquished = true
        pendingRotation = nil; access = nil; expiry = .distantPast
        return token
    }
}

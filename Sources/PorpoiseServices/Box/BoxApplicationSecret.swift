import Foundation

/// A user-supplied Box registration. Only its client ID belongs in preferences.
public enum BoxApplicationSecret {
    private static let account = UUID(uuidString: "C1CC795E-6941-4A19-A8F3-B171BA7A44E9")!
    private static let lock = NSRecursiveLock()
    private static var generation: UInt64 = 0
    public static var revision: UInt64 { lock.withLock { generation } }

    private static func clientID(in defaults: UserDefaults) -> String {
        (defaults.string(forKey: "boxClientID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Keep a registration switch from pairing the old ID with the new secret.
    static func registration(
        defaults: UserDefaults,
        credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "box-application")
    ) throws -> (clientID: String, secret: String?) {
        try lock.withLock {
            let client = clientID(in: defaults)
            guard !client.isEmpty else { return ("", nil) }
            #if DEBUG
            CloudProviderDescriptor.observeBlockedAccess?("boxRead")
            #endif
            if let legacy = defaults.string(forKey: "boxClientSecret") {
                try credentials.save(legacy, clientID: client, accountID: account)
                defaults.removeObject(forKey: "boxClientSecret")
                generation &+= 1
                return (client, legacy)
            }
            return (client, try credentials.read(clientID: client, accountID: account))
        }
    }

    public static func read(
        defaults: UserDefaults = Settings.store,
        credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "box-application")
    ) throws -> String? {
        try registration(defaults: defaults, credentials: credentials).secret
    }

    /// Publish the ID only after the credential has been stored. To change to another
    /// application, remove the old one explicitly after disconnecting its accounts.
    public static func configure(
        clientID: String, secret: String, defaults: UserDefaults = Settings.store,
        credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "box-application")
    ) throws {
        let client = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        try lock.withLock {
            let existing = Self.clientID(in: defaults)
            guard !client.isEmpty, !value.isEmpty, existing.isEmpty || existing == client else { throw CloudOAuthError.configuration }
            if existing.isEmpty, hasSavedAccounts(defaults: defaults) {
                guard client == savedClientID(defaults: defaults) else { throw CloudOAuthError.configuration }
            }
            #if DEBUG
            CloudProviderDescriptor.observeBlockedAccess?("boxSave")
            #endif
            try credentials.save(value, clientID: client, accountID: account)
            defaults.removeObject(forKey: "boxClientSecret")
            if existing.isEmpty { defaults.set(client, forKey: "boxClientID") }
            generation &+= 1
        }
    }

    /// If the preference was lost, only the original registration can reconnect saved accounts.
    public static func savedClientID(defaults: UserDefaults = Settings.store) -> String? {
        let records = CloudAccountRecords<BoxAccount>(defaults: defaults, key: "boxAccounts", clientField: "clientID").load()
        let clients = Set(records.map(\.clientID))
        return clients.count == 1 ? clients.first : nil
    }

    /// A damaged account list is not evidence that the credential is unused.
    public static func hasSavedAccounts(defaults: UserDefaults = Settings.store) -> Bool {
        guard let value = defaults.object(forKey: "boxAccounts") else { return false }
        guard let data = value as? Data, let records = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return true }
        return !records.isEmpty
    }

    public static func remove(
        clientID: String, defaults: UserDefaults = Settings.store,
        credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "box-application")
    ) throws {
        try lock.withLock {
            guard !clientID.isEmpty, Self.clientID(in: defaults) == clientID, !hasSavedAccounts(defaults: defaults) else {
                throw CloudOAuthError.configuration
            }
            try credentials.remove(clientID: clientID, accountID: account)
            defaults.removeObject(forKey: "boxClientSecret")
            defaults.removeObject(forKey: "boxClientID")
            generation &+= 1
        }
    }

    public static func save(
        _ value: String, defaults: UserDefaults = Settings.store,
        credentials: any CloudCredentialStore = CredentialStores.cloud(providerID: "box-application")
    ) throws {
        try lock.withLock {
            let client = clientID(in: defaults)
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try remove(clientID: client, defaults: defaults, credentials: credentials)
            } else {
                try configure(clientID: client, secret: value, defaults: defaults, credentials: credentials)
            }
        }
    }
}

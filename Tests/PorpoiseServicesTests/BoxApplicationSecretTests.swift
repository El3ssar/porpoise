import Foundation
import Testing

@testable import PorpoiseServices

struct BoxApplicationSecretTests {
    private struct Unavailable: CloudCredentialStore {
        func read(clientID: String, accountID: UUID) throws -> String? { throw CloudCredentialError.invalidResponse }
        func save(_ token: String, clientID: String, accountID: UUID) throws { throw CloudCredentialError.invalidResponse }
        func remove(clientID: String, accountID: UUID) throws { throw CloudCredentialError.invalidResponse }
    }
    @Test func settingAnApplicationIsAtomicAndRegisteredAccountsProtectItsSecret() throws {
        let suite = "porpoise-secret-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite)), credentials = MemoryCredentials()
        defer { defaults.removePersistentDomain(forName: suite) }
        func save(_ id: String, _ value: String, to store: any CloudCredentialStore) throws {
            try BoxApplicationSecret.configure(clientID: id, secret: value, defaults: defaults, credentials: store)
        }
        func remove(_ id: String, from store: any CloudCredentialStore) throws {
            try BoxApplicationSecret.remove(clientID: id, defaults: defaults, credentials: store)
        }
        #expect(throws: CloudCredentialError.self) { try save("client", "secret", to: Unavailable()) }
        #expect(defaults.object(forKey: "boxClientID") == nil)
        try save(" client ", " first ", to: credentials)
        #expect(throws: CloudOAuthError.self) { try save("other", "second", to: credentials) }
        #expect(throws: CloudCredentialError.self) { try save("client", "replacement", to: Unavailable()) }
        #expect(throws: CloudCredentialError.self) { try remove("client", from: Unavailable()) }
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == "first")
        for value in ["[{}]", "broken"] {
            defaults.set(Data(value.utf8), forKey: "boxAccounts")
            #expect(throws: CloudOAuthError.self) { try remove("client", from: credentials) }
            #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == "first")
        }
        defaults.set(Data("[]".utf8), forKey: "boxAccounts")
        try save("client", "replacement", to: credentials)
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == "replacement")
        #expect(defaults.object(forKey: "boxClientSecret") == nil)
        try remove("client", from: credentials)
        #expect(defaults.object(forKey: "boxClientID") == nil)
        defaults.set("client", forKey: "boxClientID")
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == nil)
    }

    @Test func restoringMissingRegistrationRequiresTheOriginalClient() throws {
        let suite = "porpoise-secret-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite)), credentials = MemoryCredentials()
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = BoxAccount(id: UUID(), userID: "test", email: "sample@example.test", displayName: "Sample")
        let records = CloudAccountRecords<BoxAccount>(defaults: defaults, key: "boxAccounts", clientField: "clientID")
        try records.save([.init(account: account, clientID: "original")])
        #expect(BoxApplicationSecret.savedClientID(defaults: defaults) == "original")
        #expect(throws: CloudOAuthError.self) {
            try BoxApplicationSecret.configure(clientID: "other", secret: "example", defaults: defaults, credentials: credentials)
        }
        try BoxApplicationSecret.configure(clientID: "original", secret: "example", defaults: defaults, credentials: credentials)
        #expect(throws: CloudOAuthError.self) {
            try BoxApplicationSecret.remove(clientID: "original", defaults: defaults, credentials: credentials)
        }
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == "example")
    }

    @Test func migrationAndEditsKeepPreferencesFreeOfSecrets() throws {
        let suite = "porpoise-secret-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite)), credentials = MemoryCredentials()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("app", forKey: "boxClientID"); defaults.set("legacy", forKey: "boxClientSecret")
        #expect(throws: (any Error).self) { try BoxApplicationSecret.read(defaults: defaults, credentials: Unavailable()) }
        #expect(defaults.string(forKey: "boxClientSecret") == "legacy")
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == "legacy")
        #expect(defaults.object(forKey: "boxClientSecret") == nil)
        try BoxApplicationSecret.save("edited", defaults: defaults, credentials: credentials)
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == "edited")
        #expect(defaults.object(forKey: "boxClientSecret") == nil)
        try BoxApplicationSecret.save("", defaults: defaults, credentials: credentials)
        #expect(try BoxApplicationSecret.read(defaults: defaults, credentials: credentials) == nil)
    }
}

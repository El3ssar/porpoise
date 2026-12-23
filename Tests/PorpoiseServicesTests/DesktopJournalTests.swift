import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct DesktopJournalTests {
    @Test func sentinelReopensTheExactJournalAfterConsecutiveSaves() throws {
        let scratch = try Scratch()
        let domain = "app.porpoise.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let peer = try #require(UserDefaults(suiteName: domain))
        let parent = DesktopRecoveryStore.live(defaults, suite: domain, directory: scratch.url)
        let sentinel = DesktopRecoveryStore.live(peer, suite: domain, directory: scratch.url)
        let key = DesktopSystemSettings.activationKey
        let id = UUID().uuidString
        try #require(parent.acquire())
        #expect(!sentinel.acquire())
        parent.write(key, id)
        try #require(parent.synchronize())
        parent.write(DesktopSystemSettings.savedKey, ["CreateDesktop": ["value": false]])
        try #require(parent.synchronize())
        parent.release()
        try #require(sentinel.acquire())
        #expect(sentinel.read(key) as? String == id)
        #expect((sentinel.read(DesktopSystemSettings.savedKey) as? [String: [String: Bool]])?["CreateDesktop"]?["value"] == false)
        sentinel.write(key, nil)
        sentinel.write(DesktopSystemSettings.savedKey, nil)
        try #require(sentinel.synchronize())
        sentinel.release()
        try #require(parent.acquire())
        #expect(parent.read(key) == nil && parent.read(DesktopSystemSettings.savedKey) == nil)
        parent.release()
    }

    @Test(arguments: [true, false]) func legacyConsentSurvivesUntilAnExplicitDecision(_ consent: Bool) throws {
        let scratch = try Scratch()
        func open(_ flag: Bool) -> DesktopJournalFile {
            DesktopJournalFile(directory: scratch.url, domain: "test", legacyConsent: flag)
        }
        let journal = open(consent)
        try journal.load()
        #expect(journal.values[DesktopJournalFile.consent] as? Bool == consent)
        try #require(journal.synchronize())
        let peer = open(consent)
        try peer.load()
        #expect(peer.values[DesktopJournalFile.consent] as? Bool == consent)
        peer.write(DesktopJournalFile.consent, !consent)
        try #require(peer.synchronize())
        try journal.load()
        #expect(journal.values[DesktopJournalFile.consent] as? Bool == !consent)
        #expect(throws: (any Error).self) { try open(!consent).load() }
    }

    @Test func alteredOrUnrelatedJournalCannotBeOverwritten() throws {
        let scratch = try Scratch()
        let journal = DesktopJournalFile(directory: scratch.url, domain: "test")
        try journal.load()
        journal.write(DesktopSystemSettings.ownerKey, 42)
        try #require(journal.synchronize())
        let other = DesktopJournalFile(directory: scratch.url, domain: "other")
        #expect(throws: (any Error).self) { try other.load() }
        let url = scratch.url.appendingPathComponent("desktop-recovery.plist")
        let foreign = Data("invalid".utf8)
        try foreign.write(to: url, options: .atomic)
        #expect(!journal.synchronize())
        #expect(throws: (any Error).self) { try journal.load() }
        #expect(try Data(contentsOf: url) == foreign)
        try FileManager.default.removeItem(at: url)
        let target = scratch.url.appendingPathComponent("target")
        try foreign.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        #expect(throws: (any Error).self) { try journal.load() }
        #expect(!journal.synchronize())
        #expect(try Data(contentsOf: target) == foreign)
    }
}

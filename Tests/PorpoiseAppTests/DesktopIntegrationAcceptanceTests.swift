#if M11_ISOLATED
import AppKit
import CryptoKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings)
struct DesktopIntegrationAcceptanceTests {
    private typealias Role = BrowserIntegration.Role
    private typealias Choice = BrowserIntegration.Choice

    // Only the preference/Launch Services boundaries and the user's decision are scripted.
    // A cold start copies only synchronized bytes and the observed OS choices.
    // The test store deliberately knows nothing about the production encoding.
    @MainActor private final class Handlers {
        enum Fault: CaseIterable { case save, sync, readback, mismatched, missing, substituted }
        enum CleanupFailure: CaseIterable { case write, synchronize }
        var cleanupFailure: CleanupFailure?
        var unverifiableImage: Data?
        var substitute: Data?
        var returnedSubstitute = false
        var unreadableReads: [Role] = []
        let coordinator = BrowserIntegration.Coordinator()
        var pending: Data?
        var durable: Data?
        var fault: Fault?
        var attemptedSave = false
        var persistenceWrites = 0
        var attemptedSync = false
        var checked = false
        var historyAtWrite: [Data?] = []
        enum Boundary { case write, synchronize, readback }
        var boundaries: [Boundary] = []
        var snapshots: [Data] = []
        var interruptAt: Int?
        var failAfterCommit = false
        var denyCompletionSave = false
        var blocked = false

        // Once the selected step fails, keep persistence unavailable so a
        // compensating save cannot conceal the stranded durable image.
        private func interrupt(_ boundary: Boundary) -> Bool {
            guard writes.isEmpty else { return false }
            if blocked { return true }
            boundaries.append(boundary)
            if interruptAt == boundaries.count { blocked = true }
            return blocked
        }
        var committedError = false
        var whileWriting: (() async -> Void)?

        init(app: URL = URL(fileURLWithPath: "/synthetic/Porpoise.app", isDirectory: true)) {
            self.app = app
        }

        func restart(runningAt installation: URL? = nil) -> Handlers {
            let restart = Handlers(app: installation ?? app)
            restart.pending = durable
            restart.durable = durable
            restart.values = values
            return restart
        }

        private func storage() -> BrowserIntegration.Store {
            BrowserIntegration.Store(
                read: {
                    if self.attemptedSync {
                        if self.interrupt(.readback) { throw CocoaError(.fileReadUnknown) }
                        self.checked = true
                        if self.fault == .readback {
                            if self.cleanupFailure != nil && self.unverifiableImage == nil {
                                self.unverifiableImage = self.durable
                            }
                            throw CocoaError(.fileReadUnknown)
                        }
                        if self.fault == .mismatched { return Data([0xff]) }
                        if self.fault == .missing { return nil }
                        if self.fault == .substituted, let bytes = self.substitute {
                            if !self.returnedSubstitute {
                                #expect(self.durable != nil && self.durable != bytes)
                                self.returnedSubstitute = true
                            }
                            return bytes
                        }
                    }
                    return self.pending
                },
                write: { data in
                    self.attemptedSave = true
                    self.persistenceWrites += 1
                    if self.interrupt(.write) || (self.denyCompletionSave && !self.writes.isEmpty) {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    if self.fault == .save || (self.checked && self.cleanupFailure == .write) {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.pending = data
                },
                synchronize: {
                    guard self.attemptedSave else { return true }
                    self.attemptedSync = true
                    if self.interrupt(.synchronize) {
                        if self.failAfterCommit { self.durable = self.pending }
                        return false
                    }
                    guard self.fault != .sync else { return false }
                    if self.checked && self.cleanupFailure == .synchronize { return false }
                    self.durable = self.pending
                    if self.writes.isEmpty, let data = self.durable { self.snapshots.append(data) }
                    return true
                })
        }

        let id = "test.invalid.Porpoise"
        let app: URL
        var values: [Role: Choice] = [
            .reveal: .unset,
            .folder: .app("test.invalid.A", URL(fileURLWithPath: "/synthetic/A.app", isDirectory: true)),
            .volume: .app("test.invalid.B", URL(fileURLWithPath: "/different/B.app", isDirectory: true)),
        ]
        var requests: [(Role, Choice, Choice)] = []
        var writes: [(Role, Choice)] = []
        var unreadable: Set<Role> = []
        var denied: Set<Role> = []
        var refusal: Set<Role> = []
        var errors: [Role: CocoaError] = [:]
        var beforeFailure: (() -> Void)?
        var afterWrite: ((Role) -> Void)?
        var duringConsent: (() async -> Void)?

        func target(_ role: Role) -> Choice { .app(id, role == .reveal ? nil : app) }

        func open() -> BrowserIntegration {
            BrowserIntegration(
                store: storage(), bundleID: id, app: app,
                read: { role in
                    if self.unreadable.contains(role) {
                        self.unreadableReads.append(role)
                        throw CocoaError(.fileReadUnknown)
                    }
                    guard let value = self.values[role] else { throw CocoaError(.fileReadUnknown) }
                    return value
                },
                write: { role, choice in
                    self.writes.append((role, choice))
                    self.historyAtWrite.append(self.durable)
                    if let error = self.errors[role] { self.beforeFailure?(); throw error }
                    if !self.refusal.contains(role) { self.values[role] = choice }
                    self.afterWrite?(role)
                    await self.whileWriting?()
                    if self.committedError { throw CocoaError(.fileWriteUnknown) }
                },
                confirm: { role, from, to in
                    self.requests.append((role, from, to))
                    await self.duringConsent?()
                    return !self.denied.contains(role)
                }, coordinator: coordinator)
        }
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @Test func reportsIndependentHandlers() async throws {
        _ = NSApplication.shared
        let roles: [Role] = [.reveal, .folder, .volume]
        for mask in 0..<8 {
            let handlers = Handlers()
            for (index, role) in roles.enumerated() where mask & (1 << index) != 0 {
                handlers.values[role] = handlers.target(role)
            }
            let integration = handlers.open()
            let form = FormBuilder()
            SettingsPages.defaultFileBrowser(form, integration: integration)
            let controls = descendants(form.stack)
            for role in roles {
                let status = try #require(controls.first { $0.identifier?.rawValue == "browser-status-" + role.rawValue } as? NSTextField)
                let button = try #require(controls.first { $0.identifier?.rawValue == "browser-action-" + role.rawValue } as? NSButton)
                #expect(!status.isHiddenOrHasHiddenAncestor && !status.stringValue.isEmpty)
                #expect(!button.isHiddenOrHasHiddenAncestor && !button.title.isEmpty)
                #expect(integration.current(role) == handlers.values[role])
                #expect(status.stringValue.contains("Porpoise") == (handlers.values[role] == handlers.target(role)))
                if case .app(let identifier, _) = handlers.values[role] {
                    if identifier != handlers.id { #expect(status.stringValue.contains(identifier)) }
                } else {
                    #expect(status.stringValue.localizedCaseInsensitiveContains("system default"))
                }
                #expect(!integration.canRestore(role) && !button.title.contains("Restore"))
            }
            #expect(handlers.writes.isEmpty && handlers.requests.isEmpty)
            guard mask == 0 else { continue }
            let before = handlers.values
            for role in roles {
                let button = try #require(controls.first { $0.identifier?.rawValue == "browser-action-" + role.rawValue } as? NSButton)
                try #require(button.isEnabled && button.sendAction(button.action, to: button.target))
                try #require(await poll(timeout: 3) { button.title.contains("Restore") })
                #expect(handlers.values[role] == handlers.target(role))
                #expect(handlers.requests.last?.0 == role && handlers.requests.last?.1 == before[role])
                #expect(handlers.requests.last?.2 == handlers.target(role))
                try #require(button.isEnabled && button.sendAction(button.action, to: button.target))
                try #require(await poll(timeout: 3) { !button.title.contains("Restore") && handlers.values == before })
                #expect(handlers.requests.last?.0 == role && handlers.requests.last?.2 == before[role])
            }
            #expect(handlers.writes.map { $0.0 } == [.reveal, .reveal, .folder, .folder, .volume, .volume])
            #expect(handlers.requests.count == 6)
        }
    }

    // A user picking this app again outside Porpoise does not grant consent
    // to restore an obsolete choice. Exercise persisted history, not a cached
    // controller, and attempt the action even if the UI would hide it.
    private func verifyRetirement(_ handlers: Handlers, _ role: Role) async {
        await verifyNoOrdinaryRestore(handlers, role)
        // Inspect a separate restart. Calling change first must not mask
        // stale recovery evidence by silently discarding it.
        for inspectFirst in [false, true] {
            let selected = handlers.restart()
            selected.values[role] = selected.target(role)
            let fresh = selected.restart()
            let browser = fresh.open()
            if inspectFirst { #expect(!browser.hasPendingRecovery(role) && !browser.canRestore(role)) }
            _ = await browser.recover(role)
            #expect(fresh.requests.isEmpty && fresh.writes.isEmpty && fresh.values == selected.values)
            let next = fresh.restart().open()
            #expect(!next.hasPendingRecovery(role) && !next.canRestore(role))
        }
    }

    // A stranded pre-dispatch intent can legitimately offer manual help.
    // The ordinary Restore action must still have no authority.
    private func verifyNoOrdinaryRestore(_ handlers: Handlers, _ role: Role) async {
        let fresh = handlers.restart()
        fresh.values[role] = fresh.target(role)
        let before = fresh.values
        let browser = fresh.open()
        #expect(browser.current(role) == fresh.target(role))
        #expect(!browser.canRestore(role))
        _ = await browser.change(role, enable: false)
        #expect(fresh.requests.isEmpty && fresh.writes.isEmpty && fresh.values == before)
        #expect(!fresh.restart().open().canRestore(role))
    }

    @Test func restoresExactChoicesAcrossLaunches() async throws {
        for original in [Choice.unset, .app("test.invalid.Viewer", nil)] {
            let handlers = Handlers()
            handlers.values[.reveal] = original
            let previous = handlers.values
            var durableAtMutation: [Role] = []
            handlers.afterWrite = { [weak handlers] role in
                guard let handlers, handlers.values[role] == handlers.target(role) else { return }
                let crash = handlers.restart().open()
                if crash.hasPendingRecovery(role) && !crash.canRestore(role) { durableAtMutation.append(role) }
            }
            for role in [Role.volume, .reveal, .folder] {
                let result = await handlers.open().change(role, enable: true)
                #expect(result == .applied)
                #expect(handlers.open().canRestore(role) && handlers.open().current(role) == handlers.target(role))
            }
            #expect(durableAtMutation == [.volume, .reveal, .folder])
            let restarted = handlers.restart()
            let reopened = restarted.open()
            for role in [Role.folder, .volume, .reveal] {
                let restored = await reopened.change(role, enable: false)
                #expect(restored == .restored && !restarted.restart().open().canRestore(role))
                #expect(restarted.writes.last?.0 == role && restarted.writes.last?.1 == previous[role])
            }
            #expect(restarted.values == previous && restarted.writes.count + handlers.writes.count == 6)
            #expect(handlers.requests.count + restarted.requests.count == 6)
            for role in [Role.folder, .volume, .reveal] { await verifyRetirement(restarted, role) }
        }

        for role in [Role.folder, .volume, .reveal] {
            let h = Handlers()
            try #require(await h.open().change(role, enable: true) == .applied)
            let live = h.open()
            try #require(live.canRestore(role))
            let external = Choice.app(
                "test.invalid.External", role == .reveal ? nil : URL(fileURLWithPath: "/synthetic/External.app", isDirectory: true))
            h.values[role] = external
            try #require(live.current(role) == external && !live.canRestore(role))
            await verifyRetirement(h, role)
            h.values[role] = h.target(role)
            #expect(!live.canRestore(role))
            _ = await live.change(role, enable: false)
            #expect(h.requests.count == 1 && h.writes.count == 1 && h.values[role] == h.target(role))
        }

        // Two copies can share the same bundle ID and filename. Check the URL
        // independently of the production Choice equality implementation.
        let other = URL(fileURLWithPath: "/alternate/Porpoise.app", isDirectory: true)
        for role in [Role.folder, .volume] {
            let h = Handlers()
            let alternate = Choice.app(h.id, other)
            let target = h.target(role)
            #expect(alternate != target)
            h.values[role] = alternate
            try #require(await h.open().change(role, enable: true) == .applied)
            #expect(h.requests.count == 1 && h.requests.first?.1 == alternate && h.requests.first?.2 == target)
            #expect(h.writes.count == 1 && h.values[role] == target)
            let cold = h.restart()
            let owner = cold.open()
            try #require(owner.canRestore(role))
            #expect(await owner.change(role, enable: false) == .restored)
            #expect(cold.requests.count == 1 && cold.requests.first?.1 == target && cold.requests.first?.2 == alternate)
            try #require(cold.writes.count == 1)
            guard case .app(let identifier, let location) = cold.writes[0].1 else {
                Issue.record("Expected the previously chosen installation")
                continue
            }
            #expect(identifier == h.id && location == other && cold.values[role] == alternate)
            #expect(!cold.restart().open().canRestore(role))

            // A third-party choice was superseded by this copy, then the
            // user picked another copy. Neither copy may inherit ownership.
            let first = Handlers()
            try #require(await first.open().change(role, enable: true) == .applied)
            for newer in [alternate, .app("test.invalid.Other", first.app)] {
                let beforeRestore = first.restart()
                let active = beforeRestore.open()
                try #require(active.canRestore(role))
                beforeRestore.values[role] = newer
                #expect(await active.change(role, enable: false) == .changed)
                #expect(beforeRestore.writes.isEmpty && beforeRestore.values[role] == newer)
                await verifyRetirement(beforeRestore, role)
                #expect(!beforeRestore.restart().open().canRestore(role))
            }

            let replaced = first.restart()
            replaced.values[role] = alternate
            for installation in [first.app, other] {
                let fresh = replaced.restart(runningAt: installation)
                let browser = fresh.open()
                #expect(browser.current(role) == alternate && !browser.canRestore(role))
                if installation == first.app { await verifyRetirement(fresh, role) }
                _ = await browser.change(role, enable: false)
                #expect(fresh.writes.isEmpty && fresh.values[role] == alternate)
            }

            let third = Choice.app(h.id, URL(fileURLWithPath: "/new/Porpoise.app", isDirectory: true))
            let setup = Handlers()
            setup.values[role] = alternate
            setup.duringConsent = { [weak setup] in setup?.values[role] = third }
            #expect(await setup.open().change(role, enable: true) == .changed)
            #expect(setup.requests.count == 1 && setup.writes.isEmpty && setup.values[role] == third)

            let consent = first.restart()
            consent.duringConsent = { [weak consent] in consent?.values[role] = alternate }
            #expect(await consent.open().change(role, enable: false) == .changed)
            #expect(consent.requests.count == 1 && consent.writes.isEmpty && consent.values[role] == alternate)
            await verifyRetirement(consent, role)
            #expect(!consent.restart().open().canRestore(role))

            // Installation changes during asynchronous OS requests must be
            // observed at readback. A retry would overwrite the user's choice.
            for enable in [true, false] {
                let race = enable ? Handlers() : h.restart()
                race.whileWriting = { [weak race] in race?.values[role] = third }
                #expect(await race.open().change(role, enable: enable) == .changed)
                #expect(race.writes.count == 1 && race.values[role] == third)
                await verifyRetirement(race, role)
                #expect(!race.restart().open().canRestore(role))
            }
        }
    }

    private func seedOtherRoles(_ role: Role, into handlers: Handlers) async throws -> [Role] {
        let others = [Role.reveal, .folder, .volume].filter { $0 != role }
        let controller = handlers.open()
        for other in others {
            try #require(await controller.change(other, enable: true) == .applied)
            try #require(controller.canRestore(other) && handlers.values[other] == handlers.target(other))
        }
        return others
    }

    private func restoreExactly(
        _ role: Role, in h: Handlers, using browser: BrowserIntegration,
        originals: [Role: Choice]
    ) async throws {
        let requests = h.requests.count, writes = h.writes.count
        var expected = h.values
        expected[role] = originals[role]
        try #require(browser.canRestore(role))
        try #require(await browser.change(role, enable: false) == .restored)
        #expect(h.requests.count == requests + 1 && h.requests.last?.0 == role && h.requests.last?.2 == originals[role])
        #expect(h.writes.count == writes + 1 && h.writes.last?.0 == role && h.writes.last?.1 == originals[role])
        #expect(h.values == expected)
        await verifyRetirement(h, role)
    }

    // Test an independent durable snapshot before the original controller
    // has a chance to rewrite history. A failed restore still owns its role.
    private func checkRecovery(
        _ h: Handlers, live: BrowserIntegration, role: Role, failedApply: Bool,
        others: [Role], originals: [Role: Choice], allowsStrandedIntent: Bool = false
    ) async throws {
        if failedApply { h.values[role] = h.target(role) }
        let cold = h.restart()
        for (state, browser) in [(cold, cold.open()), (h, live)] {
            if failedApply {
                let requests = state.requests.count, writes = state.writes.count
                let before = state.values
                #expect(!browser.canRestore(role))
                _ = await browser.change(role, enable: false)
                #expect(state.requests.count == requests && state.writes.count == writes && state.values == before)
            } else {
                try await restoreExactly(role, in: state, using: browser, originals: originals)
            }
            for other in others {
                try await restoreExactly(other, in: state, using: browser, originals: originals)
            }
            var expected = originals
            if failedApply { expected[role] = state.target(role) }
            #expect(state.values == expected)
            if allowsStrandedIntent { await verifyNoOrdinaryRestore(state, role) } else { await verifyRetirement(state, role) }
            for checked in others { await verifyRetirement(state, checked) }
        }
    }

    // Produce a genuinely restorable history with the same role and target.
    // For URL-backed choices vary only the prior installation, not its ID.
    private func alternateHistory(_ role: Role, retainingOthers: Bool = false) async throws -> Data {
        let donor = Handlers()
        if case .app(let id, _) = donor.values[role] {
            donor.values[role] = .app(id, URL(fileURLWithPath: "/other/\(role.rawValue).app", isDirectory: true))
        } else {
            donor.values[role] = .app("test.invalid.AlternateViewer", nil)
        }
        let prior = donor.values
        try #require(prior[role] != Handlers().values[role])
        if retainingOthers { _ = try await seedOtherRoles(role, into: donor) }
        var expected = donor.values
        expected[role] = prior[role]
        try #require(await donor.open().change(role, enable: true) == .applied)
        let index = retainingOthers ? 2 : 0
        try #require(donor.historyAtWrite.count == index + 1)
        let bytes = try #require(donor.historyAtWrite[index])
        let proof = donor.restart()
        proof.pending = bytes
        proof.durable = bytes
        let browser = proof.open()
        try #require(browser.hasPendingRecovery(role) && !browser.canRestore(role))
        try #require(await browser.recover(role) == .restored)
        try #require(proof.writes.count == 1 && proof.values == expected)
        return bytes
    }

    private func verifyExplicitRecovery(
        _ stranded: Handlers, role: Role, others: [Role],
        originals: [Role: Choice]
    ) async throws {
        let pending = stranded.restart()
        let live = pending.open()
        try #require(!live.canRestore(role) && live.hasPendingRecovery(role))
        _ = await live.change(role, enable: false)
        try #require(pending.requests.isEmpty && pending.writes.isEmpty)
        pending.denied = [role]
        try #require(await live.recover(role) == .cancelled)
        #expect(pending.requests.count == 1 && pending.writes.isEmpty && pending.values == stranded.values)
        #expect(pending.requests.first?.0 == role && pending.requests.first?.1 == pending.target(role))
        #expect(pending.requests.first?.2 == originals[role])
        let changed = pending.restart()
        let external = Choice.app(
            "test.invalid.Independent", role == .reveal ? nil : URL(fileURLWithPath: "/independent/Other.app", isDirectory: true))
        changed.duringConsent = { [weak changed] in changed?.values[role] = external }
        try #require(await changed.open().recover(role) == .changed)
        #expect(changed.requests.count == 1 && changed.writes.isEmpty && changed.values[role] == external)
        changed.duringConsent = nil
        if let other = others.first {
            try #require(await changed.open().change(other, enable: false) == .restored)
            #expect(changed.writes.count == 1 && changed.writes.first?.0 == other && changed.values[other] == originals[other])
            #expect(changed.values[role] == external)
        }
        changed.values[role] = changed.target(role)
        #expect(!changed.restart().open().hasPendingRecovery(role))
        await verifyRetirement(changed, role)

        let accepted = pending.restart()
        let browser = accepted.open()
        try #require(!browser.canRestore(role) && browser.hasPendingRecovery(role))
        try #require(await browser.recover(role) == .restored)
        #expect(accepted.requests.count == 1 && accepted.requests.first?.0 == role)
        #expect(accepted.requests.first?.1 == accepted.target(role) && accepted.requests.first?.2 == originals[role])
        #expect(accepted.writes.count == 1 && accepted.writes.first?.0 == role && accepted.writes.first?.1 == originals[role])
        try #require(accepted.values[role] == originals[role])
        for other in others {
            try await restoreExactly(other, in: accepted, using: browser, originals: originals)
        }
        #expect(accepted.values == originals)
        accepted.values[role] = accepted.target(role)
        #expect(!accepted.restart().open().hasPendingRecovery(role))
        await verifyRetirement(accepted, role)
    }

    private func verifyRecoveryControls(_ crash: Handlers, role: Role, originals: [Role: Choice]) async throws {
        let passive = crash.restart()
        var replies = 0
        let wrapper = SystemIntegration.setDefaultBrowser(false, using: passive.open()) { _ in replies += 1 }
        await wrapper.value
        #expect(replies == 1 && passive.requests.isEmpty && passive.writes.isEmpty)
        try #require(passive.restart().open().hasPendingRecovery(role))
        for settings in [false, true] {
            let state = crash.restart()
            let browser = state.open()
            let form = FormBuilder()
            if settings {
                SettingsPages.defaultFileBrowser(form, integration: browser)
            } else {
                OnboardingWindowController.defaultFileBrowser(form, integration: browser)
            }
            let views = descendants(form.stack)
            let label = try #require(views.first { $0.identifier?.rawValue == "browser-status-" + role.rawValue } as? NSTextField)
            let button = try #require(views.first { $0.identifier?.rawValue == "browser-action-" + role.rawValue } as? NSButton)
            let status = label.stringValue.lowercased()
            #expect(!label.isHiddenOrHasHiddenAncestor && (status.contains("unknown") || status.contains("uncertain")))
            try #require(!button.isHiddenOrHasHiddenAncestor && button.title.localizedCaseInsensitiveContains("recover"))
            #expect(state.requests.isEmpty && state.writes.isEmpty)
            try #require(button.isEnabled && button.target != nil && button.sendAction(button.action, to: button.target))
            try #require(await poll(timeout: 3) { state.values == originals && !browser.hasPendingRecovery(role) })
            #expect(state.requests.count == 1 && state.requests.first?.0 == role)
            #expect(state.requests.first?.1 == state.target(role) && state.requests.first?.2 == originals[role])
            #expect(state.writes.count == 1 && state.writes.first?.0 == role && state.writes.first?.1 == originals[role])
            await verifyRetirement(state, role)
        }
    }

    private func verifyExplicitRecoveryRelease(
        _ stranded: Handlers, pending: Role, owned: Role, free: Role,
        originals: [Role: Choice]
    ) async throws {
        for failure in ["denied", "refused", "write", "cancelled", "missing", "unreadable"] {
            for recoverFirst in [true, false] {
                let h = stranded.restart()
                // Both controllers exist before the failed attempt. No restart
                // or intervening status read can release a stuck coordinator.
                let first = h.open(), second = h.open()
                switch failure {
                case "denied": h.denied = [pending]
                case "refused": h.refusal = [pending]
                case "write": h.errors[pending] = CocoaError(.fileWriteUnknown)
                case "cancelled": h.errors[pending] = CocoaError(.userCancelled)
                case "missing": h.errors[pending] = CocoaError(.fileNoSuchFile)
                default: h.unreadable = [pending]
                }
                let result = await first.recover(pending)
                switch failure {
                case "denied", "cancelled": try #require(result == .cancelled)
                case "refused": try #require(result == .refused)
                case "missing": try #require(result == .unavailable)
                default: try #require(result == .failed)
                }
                let prompts = failure == "unreadable" ? 0 : 1
                let writes = failure == "denied" ? 0 : prompts
                try #require(h.values == stranded.values && h.requests.count == prompts && h.writes.count == writes)
                h.denied = []
                h.refusal = []
                h.errors = [:]
                h.unreadable = []
                let order = recoverFirst ? [pending, free] : [free, pending]
                for role in order {
                    let before = h.values
                    var expected = before
                    if role == pending {
                        try #require(await second.recover(pending) == .restored)
                        expected[pending] = originals[pending]
                    } else {
                        try #require(await second.change(free, enable: true) == .applied)
                        expected[free] = h.target(free)
                    }
                    #expect(h.requests.last?.0 == role && h.requests.last?.1 == before[role])
                    #expect(h.requests.last?.2 == expected[role] && h.writes.last?.1 == expected[role])
                    try #require(h.values == expected)
                }
                #expect(h.requests.dropFirst(prompts).map { $0.0 } == order)
                #expect(h.writes.dropFirst(writes).map { $0.0 } == order)
                await verifyRetirement(h, pending)
                let cold = h.restart()
                let restored = cold.open()
                try #require(restored.canRestore(owned) && restored.canRestore(free))
                try await restoreExactly(owned, in: cold, using: restored, originals: originals)
                try await restoreExactly(free, in: cold, using: restored, originals: originals)
                #expect(cold.values == originals)
                await verifyRetirement(cold, pending)
            }
        }
    }

    @Test func explicitRecoverySerializesAcrossControllers() async throws {
        let roles = [Role.reveal, .folder, .volume]
        for pending in roles {
            for owned in roles where owned != pending {
                let free = try #require(roles.first { $0 != pending && $0 != owned })
                let seed = Handlers()
                let originals = seed.values
                try #require(await seed.open().change(owned, enable: true) == .applied)
                let stranded = seed.restart()
                stranded.denyCompletionSave = true
                try #require(await stranded.open().change(pending, enable: true) == .failed)
                try #require(stranded.writes.count == 1 && stranded.values[pending] == stranded.target(pending))
                try await verifyExplicitRecoveryRelease(stranded, pending: pending, owned: owned, free: free, originals: originals)
                for outer in ["recover", "apply", "restore"] {
                    for atConsent in [true, false] {
                        let h = stranded.restart()
                        let first = h.open(), second = h.open()
                        try #require(first.hasPendingRecovery(pending) && !first.canRestore(pending))
                        try #require(second.canRestore(owned) && !second.canRestore(free))
                        let active = outer == "recover" ? pending : (outer == "apply" ? free : owned)
                        let destination = outer == "apply" ? h.target(active) : try #require(originals[active])
                        var overlaps = 0
                        let overlap: () async -> Void = {
                            // Avoid recursive dispatch if the interlock itself is broken.
                            h.duringConsent = nil
                            h.whileWriting = nil
                            overlaps += 1
                            let image = h.durable, pendingImage = h.pending, before = h.values
                            let requests = h.requests.count, writes = h.writes.count, saves = h.persistenceWrites
                            #expect(requests == 1 && writes == (atConsent ? 0 : 1))
                            #expect(await second.recover(pending) == .busy)
                            #expect(await second.recover(owned) == .busy)
                            #expect(await second.change(free, enable: true) == .busy)
                            #expect(await second.change(owned, enable: false) == .busy)
                            #expect(await second.change(pending, enable: false) == .busy)
                            #expect(h.requests.count == requests && h.writes.count == writes)
                            #expect(h.persistenceWrites == saves && h.values == before && h.pending == pendingImage && h.durable == image)
                        }
                        if atConsent { h.duringConsent = overlap } else { h.whileWriting = overlap }
                        if outer == "recover" {
                            try #require(await first.recover(pending) == .restored)
                        } else {
                            let outcome = await first.change(active, enable: outer == "apply")
                            try #require(outcome == (outer == "apply" ? .applied : .restored))
                        }
                        try #require(overlaps == 1 && h.requests.count == 1 && h.writes.count == 1)
                        #expect(h.requests.first?.0 == active && h.requests.first?.1 == stranded.values[active])
                        #expect(h.requests.first?.2 == destination && h.writes.first?.0 == active && h.writes.first?.1 == destination)
                        var expected = stranded.values
                        expected[active] = destination
                        try #require(h.values == expected)

                        // Verify the exact surviving evidence from a cold restart
                        // before a warm query can repair an overwritten record.
                        let cold = h.restart()
                        let recovery = cold.open()
                        if outer != "recover" {
                            try #require(recovery.hasPendingRecovery(pending) && !recovery.canRestore(pending))
                            try #require(await recovery.recover(pending) == .restored)
                            #expect(cold.writes.count == 1 && cold.writes.first?.1 == originals[pending])
                        } else {
                            await verifyRetirement(cold, pending)
                        }
                        if outer != "restore" {
                            try await restoreExactly(owned, in: cold, using: recovery, originals: originals)
                        } else {
                            await verifyRetirement(cold, owned)
                        }
                        if outer == "apply" {
                            try await restoreExactly(free, in: cold, using: recovery, originals: originals)
                        }
                        #expect(cold.values == originals)
                        for role in roles { await verifyRetirement(cold, role) }

                        // Use the original coordinator again after success,
                        // denied consent and a failed OS request.
                        h.denied = [active]
                        let enabling = outer != "apply"
                        #expect(await second.change(active, enable: enabling) == .cancelled)
                        h.denied = []
                        h.errors[active] = CocoaError(.fileWriteUnknown)
                        #expect(await first.change(active, enable: enabling) == .failed)
                        h.errors = [:]
                        let retried = await second.change(active, enable: enabling)
                        #expect(retried == (enabling ? .applied : .restored))
                    }
                }
            }
        }
    }

    @Test func explicitRecoveryVerifiesMutationAndRetirement() async throws {
        for role in [Role.reveal, .folder, .volume] {
            let seed = Handlers()
            let originals = seed.values
            let others = try await seedOtherRoles(role, into: seed)
            let pending = seed.restart()
            pending.denyCompletionSave = true
            try #require(await pending.open().change(role, enable: true) == .failed)
            try #require(pending.writes.count == 1 && pending.values[role] == pending.target(role))
            let external = Choice.app(
                "test.invalid.Independent", role == .reveal ? nil : URL(fileURLWithPath: "/independent/Other.app", isDirectory: true))
            for failure in ["refused", "write", "cancelled", "missing", "changed", "sync", "readback"] {
                let h = pending.restart()
                let live = h.open()
                try #require(live.hasPendingRecovery(role) && !live.canRestore(role))
                switch failure {
                case "refused": h.refusal = [role]
                case "write": h.errors[role] = CocoaError(.fileWriteUnknown)
                case "cancelled": h.errors[role] = CocoaError(.userCancelled)
                case "missing": h.errors[role] = CocoaError(.fileNoSuchFile)
                case "changed": h.whileWriting = { [weak h] in h?.values[role] = external }
                default:
                    h.afterWrite = { [weak h] _ in
                        h?.attemptedSync = false
                        h?.checked = false
                        h?.fault = failure == "sync" ? .sync : .readback
                    }
                }
                let outcome = await live.recover(role)
                try #require(h.requests.count == 1 && h.requests.first?.0 == role)
                #expect(h.requests.first?.1 == h.target(role) && h.requests.first?.2 == originals[role])
                try #require(h.writes.count == 1 && h.writes.first?.0 == role && h.writes.first?.1 == originals[role])
                for other in others { #expect(h.values[other] == h.target(other)) }
                let cold = h.restart()
                let retry = cold.open()
                switch failure {
                case "changed":
                    #expect(outcome == .changed && cold.values[role] == external)
                    await verifyRetirement(h, role)
                case "sync", "readback":
                    // The OS succeeded. Retry retirement by observing the
                    // actual prior choice, never by writing the handler again.
                    #expect(outcome == .failed && h.attemptedSync && cold.values[role] == originals[role])
                    if failure == "sync" { #expect(h.durable == h.historyAtWrite[0]) } else { #expect(h.checked) }
                    try #require(retry.current(role) == originals[role])
                    #expect(!retry.hasPendingRecovery(role) && !retry.canRestore(role))
                    _ = await retry.recover(role)
                    #expect(cold.writes.isEmpty && cold.requests.isEmpty)
                default:
                    switch failure {
                    case "refused": #expect(outcome == .refused)
                    case "cancelled": #expect(outcome == .cancelled)
                    case "missing": #expect(outcome == .unavailable)
                    default: #expect(outcome == .failed)
                    }
                    try #require(cold.values == pending.values && retry.hasPendingRecovery(role) && !retry.canRestore(role))
                    try #require(await retry.recover(role) == .restored)
                    #expect(cold.requests.count == 1 && cold.requests.first?.2 == originals[role])
                    #expect(cold.writes.count == 1 && cold.writes.first?.1 == originals[role])
                }
                await verifyRetirement(cold, role)
                for other in others {
                    try await restoreExactly(other, in: cold, using: retry, originals: originals)
                }
                var expected = originals
                if failure == "changed" { expected[role] = external }
                #expect(cold.values == expected)

                // These exits have already changed the handler. Release the
                // original coordinator without repeating the completed write.
                if failure == "changed" || failure == "sync" || failure == "readback" {
                    h.afterWrite = nil
                    h.whileWriting = nil
                    h.fault = nil
                    let second = h.open()
                    for other in others {
                        try #require(await second.change(other, enable: false) == .restored)
                        #expect(h.writes.last?.0 == other && h.writes.last?.1 == originals[other])
                        await verifyRetirement(h, other)
                    }
                    #expect(h.writes.count == 1 + others.count && h.values == expected)
                }
            }
        }
    }

    @Test func everyPreMutationBoundaryFailsClosed() async throws {
        _ = NSApplication.shared
        for role in [Role.reveal, .folder, .volume] {
            for retainingOthers in [false, true] {
                let seed = Handlers()
                let originals = seed.values
                var others: [Role] = []
                if retainingOthers { others = try await seedOtherRoles(role, into: seed) }
                let success = seed.restart()
                try #require(await success.open().change(role, enable: true) == .applied)
                try #require(success.writes.count == 1 && success.snapshots.count > 0)
                let boundaries = success.boundaries
                try #require(boundaries.contains(.write) && boundaries.contains(.synchronize) && boundaries.last == .readback)
                let intent = try #require(success.historyAtWrite[0])
                try #require(success.snapshots.last == intent && intent != success.durable)
                try #require(success.restart().open().canRestore(role))
                // No pre-dispatch image confers ownership, including the last
                // synchronized image immediately before Launch Services.
                for image in success.snapshots {
                    let manual = seed.restart()
                    manual.pending = image
                    manual.durable = image
                    manual.values[role] = manual.target(role)
                    await verifyNoOrdinaryRestore(manual, role)
                }
                let crash = success.restart()
                crash.pending = intent
                crash.durable = intent
                try await verifyExplicitRecovery(crash, role: role, others: others, originals: originals)
                if !retainingOthers { try await verifyRecoveryControls(crash, role: role, originals: originals) }

                for (offset, step) in boundaries.enumerated() {
                    for committed in (step == .synchronize ? [false, true] : [false]) {
                        let failed = seed.restart()
                        failed.interruptAt = offset + 1
                        failed.failAfterCommit = committed
                        let live = failed.open()
                        try #require(await live.change(role, enable: true) == .failed)
                        try #require(failed.blocked && failed.boundaries == Array(boundaries.prefix(offset + 1)))
                        try #require(failed.writes.isEmpty && failed.values == seed.values)
                        failed.blocked = false
                        failed.interruptAt = nil
                        failed.failAfterCommit = false
                        try await checkRecovery(
                            failed, live: live, role: role, failedApply: true,
                            others: others, originals: originals, allowsStrandedIntent: true)
                    }
                }

                // Completion can be lost after a real mutation too. The
                // durable intent alone cannot distinguish the two histories.
                let ambiguous = seed.restart()
                ambiguous.denyCompletionSave = true
                try #require(await ambiguous.open().change(role, enable: true) == .failed)
                try #require(ambiguous.writes.count == 1 && ambiguous.values[role] == ambiguous.target(role))
                try #require(ambiguous.durable == ambiguous.historyAtWrite[0])
                try await verifyExplicitRecovery(ambiguous, role: role, others: others, originals: originals)
            }
        }
    }

    @Test func failedPreparationCannotGrantRestoration() async throws {
        for role in [Role.reveal, .folder, .volume] {
            for failure in Handlers.CleanupFailure.allCases {
                for retainOthers in [false, true] {
                    let seed = Handlers()
                    let original = seed.values
                    var others: [Role] = []
                    if retainOthers { others = try await seedOtherRoles(role, into: seed) }
                    let h = seed.restart()
                    let live = h.open()
                    h.cleanupFailure = failure
                    h.fault = .readback
                    try #require(await live.change(role, enable: true) == .failed)
                    try #require(h.attemptedSave && h.attemptedSync && h.checked)
                    let image = try #require(h.unverifiableImage)
                    // The initial save reached disk but all subsequent writes
                    // or synchronizations were denied. No OS request was made.
                    try #require(image != seed.durable && h.durable == image)
                    try #require(h.writes.isEmpty && h.values == seed.values)
                    h.cleanupFailure = nil
                    h.fault = nil
                    // Manual selection precedes any ownership query. The cold
                    // copy sees only the stranded image, never pending cleanup.
                    try await checkRecovery(
                        h, live: live, role: role, failedApply: true,
                        others: others, originals: original, allowsStrandedIntent: true)
                }
            }
        }
    }

    @Test func unrelatedHandlerChangeDuringConsentSurvivesRestart() async throws {
        let roles = [Role.reveal, .folder, .volume]
        for changing in roles {
            for replaced in roles where replaced != changing {
                let untouched = try #require(roles.first { $0 != changing && $0 != replaced })
                for enable in [true, false] {
                    for duringConsent in [true, false] {
                        let seed = Handlers()
                        let original = seed.values
                        _ = try await seedOtherRoles(changing, into: seed)
                        if !enable { try #require(await seed.open().change(changing, enable: true) == .applied) }
                        let h = seed.restart()
                        let live = h.open(), observer = h.open()
                        let external = Choice.app(
                            "test.invalid.External", replaced == .reveal ? nil : URL(fileURLWithPath: "/synthetic/External.app", isDirectory: true))
                        var observations = 0
                        let observe: () async -> Void = {
                            observations += 1
                            h.values[replaced] = external
                            #expect(observer.current(replaced) == external)
                            // The user immediately selects Porpoise manually.
                            // The final OS value alone cannot reveal the change.
                            h.values[replaced] = h.target(replaced)
                        }
                        if duringConsent { h.duringConsent = observe } else { h.whileWriting = observe }
                        let result = await live.change(changing, enable: enable)
                        h.duringConsent = nil
                        h.whileWriting = nil
                        try #require(result == (enable ? .applied : .restored))
                        try #require(observations == 1 && h.requests.count == 1 && h.writes.count == 1)
                        try #require(h.writes.first?.0 == changing && h.values[replaced] == h.target(replaced))
                        // Check synchronized bytes before any warm read can
                        // repair a stale snapshot saved by the completing role.
                        await verifyRetirement(h, replaced)
                        if !enable { await verifyRetirement(h, changing) }
                        var retained = [untouched]
                        if enable { retained.append(changing) }
                        try await checkRecovery(
                            h, live: live, role: replaced, failedApply: true,
                            others: retained, originals: original)
                    }
                }
            }
        }
    }

    @Test func rejectsUncommittedHandlerHistory() async throws {
        for fault in Handlers.Fault.allCases {
            for role in [Role.reveal, .folder, .volume] {
                let h = Handlers()
                let original = h.values
                if fault == .substituted { h.substitute = try await alternateHistory(role) }
                let live = h.open()
                h.fault = fault
                try #require(await live.change(role, enable: true) == .failed)
                try #require(h.attemptedSave && h.writes.isEmpty && h.values == original)
                if fault != .save { #expect(h.attemptedSync) }
                if fault != .save && fault != .sync { #expect(h.checked) }
                if fault == .substituted { try #require(h.returnedSubstitute) }

                // Recreate the target independently before any ownership query.
                // Snapshot the durable store before the live controller can repair it.
                h.fault = nil
                h.values[role] = h.target(role)
                let selected = h.values
                let prompts = h.requests.count
                await verifyRetirement(h, role)
                #expect(!live.canRestore(role))
                _ = await live.change(role, enable: false)
                #expect(h.requests.count == prompts && h.writes.isEmpty && h.values == selected)
                #expect(!h.restart().open().canRestore(role))

                // Start with durable, independent ownership of both other
                // roles. Reset only the fixture counters via a cold start.
                let seed = Handlers()
                let others = try await seedOtherRoles(role, into: seed)
                let seeded = seed.restart()
                if fault == .substituted {
                    seeded.substitute = try await alternateHistory(role, retainingOthers: true)
                }
                let controller = seeded.open()
                seeded.fault = fault
                try #require(await controller.change(role, enable: true) == .failed)
                try #require(seeded.attemptedSave && seeded.writes.isEmpty && seeded.values == seed.values)
                if fault != .save { #expect(seeded.attemptedSync) }
                if fault != .save && fault != .sync { #expect(seeded.checked) }
                if fault == .substituted { try #require(seeded.returnedSubstitute) }
                seeded.fault = nil
                try await checkRecovery(
                    seeded, live: controller, role: role, failedApply: true,
                    others: others, originals: original)
            }
        }

        for role in [Role.reveal, .folder, .volume] {
            let h = Handlers()
            let original = h.values
            h.committedError = true
            #expect(await h.open().change(role, enable: true) == .failed)
            try #require(h.writes.count == 1 && h.values[role] == h.target(role))
            // Simulate process death at the first OS mutation, before the callback
            // could save anything else, then also after its ambiguous completion.
            let evidence = try #require(h.historyAtWrite[0])
            let completed = try #require(h.durable)
            try #require(evidence != completed)
            for image in [evidence, completed] {
                let crash = h.restart()
                crash.pending = image
                crash.durable = image
                let recovery = crash.open()
                if image == evidence {
                    try #require(!recovery.canRestore(role) && recovery.hasPendingRecovery(role))
                    #expect(await recovery.recover(role) == .restored)
                } else {
                    try #require(recovery.canRestore(role) && !recovery.hasPendingRecovery(role))
                    #expect(await recovery.change(role, enable: false) == .restored)
                }
                #expect(crash.values == original && crash.writes.count == 1)
                #expect(!crash.restart().open().canRestore(role))
                await verifyRetirement(crash, role)
            }

            for error in [CocoaError(.userCancelled), CocoaError(.fileWriteUnknown)] {
                let declined = Handlers()
                declined.errors[role] = error
                declined.beforeFailure = { [weak declined] in declined?.unreadable.insert(role) }
                try #require(await declined.open().change(role, enable: true) == .failed)
                try #require(declined.values == original && declined.unreadableReads.contains(role))
                let cold = declined.restart()
                cold.values[role] = cold.target(role)
                let controller = cold.open()
                #expect(!controller.canRestore(role) && controller.hasPendingRecovery(role))
                #expect(await controller.change(role, enable: false) == .changed)
                #expect(cold.writes.isEmpty && cold.requests.isEmpty)
                #expect(await controller.recover(role) == .restored)
                #expect(cold.values == original && cold.requests.count == 1)
            }

            // The OS mutation succeeds, but inspecting the result fails.
            // Start over with synchronized bytes and a fresh coordinator while
            // the handler is still unreadable. A read fault is not a new choice.
            let uncertain = Handlers()
            uncertain.afterWrite = { [weak uncertain] changed in uncertain?.unreadable.insert(changed) }
            try #require(await uncertain.open().change(role, enable: true) == .failed)
            try #require(uncertain.writes.count == 1 && uncertain.values[role] == uncertain.target(role))
            try #require(uncertain.unreadableReads.contains(role) && uncertain.durable != nil)
            for stillUnreadable in [false, true] {
                let cold = uncertain.restart()
                if stillUnreadable { cold.unreadable = [role] }
                let recovered = cold.open()
                if stillUnreadable {
                    #expect(recovered.current(role) == nil && !recovered.canRestore(role))
                    #expect(await recovered.change(role, enable: false) == .failed)
                    try #require(cold.unreadableReads.contains(role) && cold.writes.isEmpty && cold.requests.isEmpty)
                    // Capture the failed recovery before clearing the read fault.
                    let again = cold.restart()
                    again.unreadable = [role]
                    let reopened = again.open()
                    #expect(reopened.current(role) == nil && !reopened.canRestore(role))
                    try #require(again.unreadableReads.contains(role) && again.writes.isEmpty && again.requests.isEmpty)
                    again.unreadable = []
                    try await restoreExactly(role, in: again, using: reopened, originals: original)
                    #expect(again.values == original)
                    cold.unreadable = []
                }
                try #require(recovered.canRestore(role))
                try #require(await recovered.change(role, enable: false) == .restored)
                #expect(cold.requests.count == 1 && cold.requests.first?.0 == role && cold.requests.first?.2 == original[role])
                #expect(cold.writes.count == 1 && cold.writes.first?.0 == role && cold.writes.first?.1 == original[role])
                #expect(cold.values == original)
                await verifyRetirement(cold, role)
            }

            // Recover from a failed restore with other active roles too.
            // A missing installation or an unreadable choice is retryable.
            for missing in [false, true] {
                let seed = Handlers()
                let others = try await seedOtherRoles(role, into: seed)
                try #require(await seed.open().change(role, enable: true) == .applied)
                let active = seed.restart()
                let controller = active.open()
                if missing {
                    active.errors[role] = CocoaError(.fileNoSuchFile)
                    try #require(await controller.change(role, enable: false) == .unavailable)
                    try #require(active.requests.count == 1 && active.writes.count == 1)
                    active.errors = [:]
                } else {
                    active.unreadable = [role]
                    try #require(await controller.change(role, enable: false) == .failed)
                    try #require(active.requests.isEmpty && active.writes.isEmpty)
                    active.unreadable = []
                }
                try #require(active.values == seed.values)
                try await checkRecovery(
                    active, live: controller, role: role, failedApply: false,
                    others: others, originals: original)
            }
        }

        let h = Handlers()
        #expect(await h.open().change(.volume, enable: true) == .applied)
        let replacement = Choice.app("test.invalid.C", URL(fileURLWithPath: "/synthetic/C.app", isDirectory: true))
        h.duringConsent = { [weak h] in h?.values[.volume] = replacement }
        #expect(await h.open().change(.volume, enable: false) == .changed)
        #expect(h.values[.volume] == replacement && h.writes.count == 1)
        await verifyRetirement(h, .volume)
        #expect(!h.restart().open().canRestore(.volume))

        // A concurrent OS choice can also win during the asynchronous restore
        // itself. Do not retry the old request over that newer application.
        let race = Handlers()
        #expect(await race.open().change(.volume, enable: true) == .applied)
        race.whileWriting = { [weak race] in race?.values[.volume] = replacement }
        #expect(await race.open().change(.volume, enable: false) == .changed)
        #expect(race.values[.volume] == replacement && race.writes.count == 2)
        await verifyRetirement(race, .volume)
        #expect(!race.restart().open().canRestore(.volume))
    }

    @Test func preservesChangesAndRetriesFailures() async throws {
        // Return to the target before any further ownership query. Otherwise
        // a lazy check of the old OS choice could mask stale durable history.
        for role in [Role.reveal, .folder, .volume] {
            for outcome in ["refused", "cancelled", "declined"] {
                let h = Handlers()
                let live = h.open()
                let before = h.values
                switch outcome {
                case "refused": h.refusal = [role]
                case "cancelled": h.errors[role] = CocoaError(.userCancelled)
                default: h.denied = [role]
                }
                let result = await live.change(role, enable: true)
                let attempts = outcome == "declined" ? 0 : 1
                try #require(result == (outcome == "refused" ? .refused : .cancelled))
                try #require(h.values == before && h.requests.count == 1 && h.writes.count == attempts)
                h.refusal = []
                h.errors = [:]
                h.denied = []
                h.values[role] = h.target(role)
                await verifyRetirement(h, role)
                #expect(!live.canRestore(role))
                _ = await live.change(role, enable: false)
                #expect(h.requests.count == 1 && h.writes.count == attempts && h.values[role] == h.target(role))

                for enable in [true, false] {
                    let seed = Handlers()
                    let others = try await seedOtherRoles(role, into: seed)
                    if !enable { try #require(await seed.open().change(role, enable: true) == .applied) }
                    let seeded = seed.restart()
                    let controller = seeded.open()
                    switch outcome {
                    case "refused": seeded.refusal = [role]
                    case "cancelled": seeded.errors[role] = CocoaError(.userCancelled)
                    default: seeded.denied = [role]
                    }
                    try #require(await controller.change(role, enable: enable) == result)
                    try #require(seeded.values == seed.values && seeded.requests.count == 1 && seeded.writes.count == attempts)
                    seeded.refusal = []
                    seeded.errors = [:]
                    seeded.denied = []
                    try await checkRecovery(
                        seeded, live: controller, role: role, failedApply: enable,
                        others: others, originals: before)
                }
            }
        }

        let handlers = Handlers()
        let original = handlers.values
        let integration = handlers.open()
        handlers.refusal = [.folder]
        handlers.errors[.volume] = CocoaError(.userCancelled)
        #expect(await integration.change(.reveal, enable: true) == .applied)
        #expect(await integration.change(.folder, enable: true) == .refused)
        #expect(await integration.change(.volume, enable: true) == .cancelled)
        #expect(handlers.values[.folder] == original[.folder] && handlers.values[.volume] == original[.volume])
        #expect(!integration.canRestore(.folder) && !integration.canRestore(.volume))
        let external = Choice.app("test.invalid.LaterChoice", nil)
        handlers.values[.reveal] = external
        let count = handlers.writes.count
        #expect(await handlers.open().change(.reveal, enable: false) == .changed)
        #expect(handlers.writes.count == count && handlers.values[.reveal] == external)
        await verifyRetirement(handlers, .reveal)
        #expect(!handlers.open().canRestore(.reveal))
        let renewed = handlers.restart()
        try #require(await renewed.open().change(.reveal, enable: true) == .applied)
        let recovery = renewed.restart()
        try #require(await recovery.open().change(.reveal, enable: false) == .restored)
        #expect(recovery.writes.count == 1 && recovery.values[.reveal] == external)
        await verifyRetirement(recovery, .reveal)
        handlers.refusal = []
        handlers.errors = [:]
        #expect(await integration.change(.volume, enable: true) == .applied)
        handlers.errors[.volume] = CocoaError(.fileNoSuchFile)
        #expect(await handlers.open().change(.volume, enable: false) == .unavailable)
        #expect(handlers.open().canRestore(.volume) && handlers.values[.volume] == handlers.target(.volume))
        handlers.errors = [:]
        handlers.refusal = [.volume]
        #expect(await handlers.open().change(.volume, enable: false) == .refused)
        #expect(handlers.open().canRestore(.volume))
        handlers.refusal = []
        #expect(await handlers.open().change(.volume, enable: false) == .restored)
        #expect(handlers.values[.volume] == original[.volume] && !handlers.open().canRestore(.volume))

        handlers.afterWrite = { [weak handlers] role in handlers?.unreadable.insert(role) }
        #expect(await integration.change(.folder, enable: true) == .failed)
        #expect(integration.current(.folder) == nil)
        handlers.afterWrite = nil
        handlers.unreadable = []
        #expect(handlers.open().canRestore(.folder))
        #expect(await handlers.open().change(.folder, enable: false) == .restored)
        #expect(handlers.values[.folder] == original[.folder])
    }

    @Test func rejectsStaleAndUnconfirmedRequests() async throws {
        let handlers = Handlers()
        let integration = handlers.open()
        handlers.unreadable = [.volume]
        #expect(await integration.change(.volume, enable: true) == .failed)
        #expect(handlers.writes.isEmpty && handlers.requests.isEmpty)
        handlers.denied = [.reveal]
        #expect(await integration.change(.reveal, enable: true) == .cancelled)
        #expect(handlers.writes.isEmpty && !handlers.open().canRestore(.reveal))
        let replacement = Choice.app("test.invalid.Other", URL(fileURLWithPath: "/synthetic/Other.app", isDirectory: true))
        handlers.duringConsent = { [weak handlers] in handlers?.values[.folder] = replacement }
        #expect(await integration.change(.folder, enable: true) == .changed)
        #expect(handlers.writes.isEmpty && handlers.values[.folder] == replacement)
        handlers.duringConsent = { [weak handlers] in
            handlers?.duringConsent = nil
            let overlapping = await integration.change(.folder, enable: true)
            #expect(overlapping == .busy)
        }
        #expect(await integration.change(.folder, enable: true) == .applied)
        #expect(handlers.writes.count == 1 && handlers.requests.count == 3)
        handlers.denied.insert(.folder)
        #expect(await integration.change(.folder, enable: false) == .cancelled)
        #expect(handlers.writes.count == 1 && handlers.open().canRestore(.folder))
        handlers.denied = []
        #expect(await handlers.open().change(.folder, enable: false) == .restored)
        #expect(handlers.values[.folder] == replacement)
    }

    @Test func settingsAndOnboardingSharePendingState() async throws {
        _ = NSApplication.shared
        let h = Handlers()
        h.unreadable = [.volume]
        let settings = FormBuilder(), welcome = FormBuilder()
        let settingsController = h.open(), onboardingController = h.open()
        SettingsPages.defaultFileBrowser(settings, integration: settingsController)
        OnboardingWindowController.defaultFileBrowser(welcome, integration: onboardingController)
        func controls(_ form: FormBuilder, _ role: Role) throws -> (NSTextField, NSButton) {
            let views = descendants(form.stack)
            let label = try #require(views.first { $0.identifier?.rawValue == "browser-status-" + role.rawValue } as? NSTextField)
            let button = try #require(views.first { $0.identifier?.rawValue == "browser-action-" + role.rawValue } as? NSButton)
            try #require(!label.isHiddenOrHasHiddenAncestor && !button.isHiddenOrHasHiddenAncestor)
            return (label, button)
        }
        let (missing, _) = try controls(settings, .volume)
        #expect(missing.stringValue.localizedCaseInsensitiveContains("unavailable"))
        let (status, button) = try controls(settings, .reveal)
        let (other, onboarding) = try controls(welcome, .reveal)
        func press(_ control: NSButton) throws {
            try #require(control.isEnabled && control.target != nil && control.sendAction(control.action, to: control.target))
        }
        h.denied = [.reveal]
        try press(button)
        try #require(await poll(timeout: 3) { button.isEnabled && status.stringValue.localizedCaseInsensitiveContains("cancelled") })
        #expect(h.writes.isEmpty)
        h.denied = []
        h.refusal = [.reveal]
        try press(onboarding)
        try #require(await poll(timeout: 3) { onboarding.isEnabled && other.stringValue.localizedCaseInsensitiveContains("refused") })
        #expect(h.values[.reveal] == .unset && h.writes.count == 1)
        h.refusal = []
        h.errors[.reveal] = CocoaError(.fileWriteUnknown)
        try press(button)
        try #require(await poll(timeout: 3) { button.isEnabled && status.stringValue.localizedCaseInsensitiveContains("failed") })
        #expect(h.values[.reveal] == .unset && h.writes.count == 2)
        h.errors = [:]
        var entered = false, release = false
        h.whileWriting = {
            entered = true
            _ = await poll(timeout: 5) { release }
        }
        defer { release = true }
        try press(onboarding)
        try #require(await poll(timeout: 3) { entered })
        #expect(!onboarding.isEnabled && other.stringValue.localizedCaseInsensitiveContains("pending"))
        #expect(!button.isEnabled && status.stringValue.localizedCaseInsensitiveContains("pending"))
        #expect(await settingsController.change(.reveal, enable: true) == .busy)
        #expect(h.writes.count == 3 && h.requests.count == 4)
        release = true
        try #require(await poll(timeout: 3) { onboarding.isEnabled && button.isEnabled && button.title.contains("Restore") })
        #expect(status.stringValue.contains("Porpoise") && other.stringValue.contains("Porpoise"))
        h.whileWriting = nil
        try press(button)
        try #require(await poll(timeout: 3) { h.values[.reveal] == .unset && !onboarding.title.contains("Restore") && button.isEnabled })
        #expect(h.writes.count == 4 && h.requests.count == 5)
        #expect(other.stringValue.localizedCaseInsensitiveContains("system default"))

        // Exercise onboarding on its own. No settings button or controller
        // is available to supply the other half of a round trip.
        let roles = [Role.reveal, .folder, .volume]
        let unavailable = Handlers()
        unavailable.unreadable = Set(roles)
        let inactive = FormBuilder(), inactiveSettings = FormBuilder()
        OnboardingWindowController.defaultFileBrowser(inactive, integration: unavailable.open())
        SettingsPages.defaultFileBrowser(inactiveSettings, integration: unavailable.open())
        for form in [inactive, inactiveSettings] {
            for role in roles {
                let (label, action) = try controls(form, role)
                #expect(label.stringValue.localizedCaseInsensitiveContains("unavailable"))
                #expect(!action.title.contains("Restore"))
            }
        }
        #expect(unavailable.requests.isEmpty && unavailable.writes.isEmpty)

        let independent = Handlers()
        let previous = independent.values
        let initial = FormBuilder()
        let initialController = independent.open()
        OnboardingWindowController.defaultFileBrowser(initial, integration: initialController)
        for role in roles {
            let (label, action) = try controls(initial, role)
            let original = try #require(previous[role])
            func showsOriginal() -> Bool {
                switch original {
                case .unset: return label.stringValue.localizedCaseInsensitiveContains("system default")
                case .app(let id, _): return label.stringValue.contains(id)
                }
            }
            try #require(showsOriginal() && !action.title.contains("Restore"))
            try press(action)
            try #require(
                await poll(timeout: 3) {
                    action.isEnabled && action.title.contains("Restore") && label.stringValue.contains("Porpoise")
                })
            #expect(independent.requests.last?.0 == role && independent.requests.last?.1 == original)
            #expect(independent.requests.last?.2 == independent.target(role))
            #expect(independent.values[role] == independent.target(role) && initialController.canRestore(role))
            try press(action)
            try #require(
                await poll(timeout: 3) {
                    action.isEnabled && !action.title.contains("Restore") && showsOriginal()
                })
            #expect(independent.requests.last?.0 == role && independent.requests.last?.1 == independent.target(role))
            #expect(independent.requests.last?.2 == original && independent.values == previous)
            #expect(!initialController.canRestore(role))
        }
        #expect(independent.requests.count == 6)
        #expect(independent.writes.map { $0.0 } == [.reveal, .reveal, .folder, .folder, .volume, .volume])
    }

    @Test func compatibilityWrapperReportsEveryRoleOnce() async throws {
        let roles = [Role.reveal, .folder, .volume]
        for scenario in ["all", "partial", "denied", "osCancelled", "external"] {
            let h = Handlers()
            let original = h.values
            switch scenario {
            case "partial": h.refusal = [.folder]
            case "denied": h.denied = [.folder]
            case "osCancelled": h.errors[.folder] = CocoaError(.userCancelled)
            default: break
            }
            let complete = scenario == "all" || scenario == "external"
            var replies: [Bool] = []
            let applying = SystemIntegration.setDefaultBrowser(true, using: h.open()) { error in
                replies.append(error == nil)
                #expect(h.requests.count == 3 && h.values[.volume] == h.target(.volume))
            }
            await applying.value
            try #require(replies == [complete])
            try #require(h.requests.map { $0.0 } == roles)
            for (role, from, to) in h.requests {
                #expect(from == original[role] && to == h.target(role))
                let applied = role != .folder || complete
                #expect(h.values[role] == (applied ? h.target(role) : original[role]))
                #expect(h.open().canRestore(role) == applied)
            }
            #expect(h.writes.map { $0.0 } == (scenario == "denied" ? [.reveal, .volume] : roles))
            let external = Choice.app("test.invalid.External", URL(fileURLWithPath: "/other/External.app", isDirectory: true))
            if scenario == "external" { h.values[.folder] = external }
            let cold = h.restart()
            let owned = scenario == "all" ? roles : [.reveal, .volume]
            var restored: [Bool] = []
            let restoring = SystemIntegration.setDefaultBrowser(false, using: cold.open()) { error in
                restored.append(error == nil)
                #expect(cold.writes.map { $0.0 } == owned)
            }
            await restoring.value
            #expect(restored == [true] && replies == [complete])
            #expect(cold.requests.map { $0.0 } == owned && cold.writes.map { $0.0 } == owned)
            for (role, from, to) in cold.requests {
                #expect(from == cold.target(role) && to == original[role])
            }
            var expected = original
            if scenario == "external" { expected[.folder] = external }
            #expect(cold.values == expected)
            for role in roles { await verifyRetirement(cold, role) }
        }

        // A failed middle restoration keeps its original for a later retry
        // without blocking the independently owned final role.
        for denied in [false, true] {
            let seed = Handlers()
            let original = seed.values
            for role in roles {
                try #require(await seed.open().change(role, enable: true) == .applied)
            }
            let h = seed.restart()
            if denied { h.denied = [.folder] } else { h.refusal = [.folder] }
            var replies = [Bool]()
            let partial = SystemIntegration.setDefaultBrowser(false, using: h.open()) { replies.append($0 == nil) }
            await partial.value
            try #require(replies == [false] && h.requests.map { $0.0 } == roles)
            #expect(h.writes.map { $0.0 } == (denied ? [.reveal, .volume] : roles))
            #expect(h.values[.reveal] == original[.reveal] && h.values[.volume] == original[.volume])
            let retry = h.restart()
            try #require(retry.open().canRestore(.folder))
            let finish = SystemIntegration.setDefaultBrowser(false, using: retry.open()) { replies.append($0 == nil) }
            await finish.value
            #expect(replies == [false, true] && retry.values == original)
            #expect(retry.writes.map { $0.0 } == [.folder] && retry.requests.map { $0.0 } == [.folder])
            await verifyRetirement(retry, .folder)
        }

        // Cancellation of the whole compatibility call during confirmation
        // differs from declining just one of the three independent choices.
        let cancelled = Handlers()
        let original = cancelled.values
        var operation: Task<Void, Never>?
        var replies = [Bool]()
        cancelled.duringConsent = { operation?.cancel() }
        let task = SystemIntegration.setDefaultBrowser(true, using: cancelled.open()) { replies.append($0 == nil) }
        operation = task
        await task.value
        cancelled.duringConsent = nil
        #expect(task.isCancelled && replies == [false])
        #expect(cancelled.requests.map { $0.0 } == [.reveal] && cancelled.writes.isEmpty && cancelled.values == original)
    }

    @Test func folderMenuUsesOnlyCachedEligibility() async throws {
        let scratch = try Scratch()
        let missing = scratch.path("synthetic-nonexistent-directory")
        let pane = NSObject()
        let menu = AppDelegate.openSaveFolderItem()
        for stage in ["offline", "nonlocal", "lost", "changed", "replaced", "ready"] {
            var events = [String]()
            var cached = stage != "offline" && stage != "nonlocal"
            var confirmed = false
            let handoff = FolderHandoff(
                current: { (pane, missing) },
                volume: { url in
                    #expect(url == missing)
                    events.append("volume")
                    if stage == "offline" || stage == "nonlocal" || (confirmed && stage == "lost") { return nil }
                    return confirmed && stage == "changed" ? "B" : "A"
                },
                confirm: { url in
                    #expect(url == missing)
                    events.append("confirm")
                    confirmed = true
                    return true
                },
                copyPath: { path in
                    #expect(path == missing.path)
                    events.append("copy")
                    return true
                },
                cachedEligible: { url in
                    #expect(url == missing)
                    return cached
                },
                inspect: { url in
                    #expect(url == missing)
                    events.append("inspect")
                    return (1, confirmed && stage == "replaced" ? 9 : 8)
                })
            #expect(MainWindowController.canCopyFolderForOpenSave(menu, using: handoff) == cached)
            #expect(events.isEmpty)
            // A stale local cache must never authorize traversal after loss.
            cached = true
            #expect(MainWindowController.canCopyFolderForOpenSave(menu, using: handoff))
            #expect(events.isEmpty)
            let result = await MainWindowController.copyFolderForOpenSave(using: handoff)
            #expect(result == (stage == "ready"))
            if stage == "offline" || stage == "nonlocal" {
                #expect(events == ["volume"])
                continue
            }
            let prefix = ["volume", "inspect", "confirm", "volume"]
            if stage == "lost" { #expect(events == prefix) }
            if stage == "changed" { #expect(events == prefix || events == prefix + ["inspect"]) }
            if stage == "replaced" { #expect(events == prefix + ["inspect"]) }
            if stage == "ready" { #expect(events == prefix + ["inspect", "copy"]) }
        }
    }

    @Test func confirmsOnlyUsableOpenSaveFolders() async throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("Résumés 日本語 '100%'")
        let file = try scratch.file("plain.txt", "fixture")
        let a = NSObject(), b = NSObject()
        var pane = a, location = folder
        var volume: String? = "A"
        var accept = false, copied = true, cached = true
        var inspections = [URL](), prompts = [URL](), paths = [String]()
        var duringConsent: (() -> Void)?
        let handoff = FolderHandoff(
            current: { (pane, location) },
            volume: { candidate in
                inspections.append(candidate)
                return volume
            },
            confirm: { url in
                prompts.append(url)
                duringConsent?()
                return accept
            },
            copyPath: { path in
                paths.append(path)
                return copied
            }, cachedEligible: { _ in cached })
        let item = AppDelegate.openSaveFolderItem()
        try #require(item.action == #selector(MainWindowController.copyFolderForOpenSave(_:)))
        #expect(item.title.localizedCaseInsensitiveContains("open") && item.title.localizedCaseInsensitiveContains("save"))
        func eligible() -> Bool { MainWindowController.canCopyFolderForOpenSave(item, using: handoff) }
        func invoke() async -> Bool { await MainWindowController.copyFolderForOpenSave(using: handoff) }
        // Every syntactic rejection below has a usable local counterpart.
        // Leave the volume online and consent affirmative throughout this matrix.
        accept = true
        let first = try scratch.folder("one")
        let second = try scratch.folder("two")
        let ordinary = try scratch.folder("linename")
        let control = try scratch.folder("line\nname")
        let tab = try scratch.folder("line\tname")
        let target = try scratch.folder("destination")
        let fm = FileManager.default
        for directory in [first, second, ordinary, control, tab, target] {
            var isDirectory = ObjCBool(false)
            let exists = fm.fileExists(atPath: directory.path, isDirectory: &isDirectory)
            try #require(exists && isDirectory.boolValue)
        }
        let base = scratch.url.absoluteString + (scratch.url.absoluteString.hasSuffix("/") ? "" : "/")
        try #require(base.hasSuffix("/"))
        let path = base + "destination"
        let authority = String(path.dropFirst("file://".count))
        try #require(path.hasPrefix("file:///"))
        let traversal = try #require(URL(string: base + "one/../two"))
        try #require(traversal.absoluteString.contains("/one/../two"))
        try #require(fm.fileExists(atPath: traversal.path))
        try #require((traversal.path as NSString).standardizingPath == (second.path as NSString).standardizingPath)
        let newline = try #require(URL(string: base + "line%0Aname"))
        try #require(newline.path == control.path && fm.fileExists(atPath: newline.path))
        let malformed: [(URL, [String])] = [
            (second, [traversal.absoluteString, base + "one/%2e%2e/two", base + "./two"]),
            (
                target,
                [
                    path + "?other", path + "#fragment", path + "?", path + "#",
                    "file://elsewhere.invalid" + authority, "file://user@localhost" + authority,
                    "sftp://server.invalid" + authority, "smb://server.invalid" + authority,
                    path + "%00ignored",
                ]
            ),
            // A newline is legal in a filename but ambiguous as a pasted path.
            // Unlike a NUL-containing filename it can be created on disk.
            (ordinary, [newline.absoluteString, tab.absoluteString]),
        ]
        for (canonical, variants) in malformed {
            location = canonical
            try #require(eligible())
            try #require(await invoke())
            try #require(!inspections.isEmpty && prompts == [canonical] && paths == [canonical.path])
            inspections.removeAll()
            prompts.removeAll()
            paths.removeAll()
            for raw in variants {
                location = try #require(URL(string: raw))
                try #require(location.absoluteString != canonical.absoluteString)
                #expect(!eligible())
                #expect(await invoke() == false)
                #expect(inspections.isEmpty && prompts.isEmpty && paths.isEmpty)
            }
        }
        accept = false
        for url in [file, scratch.path("missing"), try scratch.symlink("shortcut", to: folder.path)] {
            location = url
            cached = false
            #expect(!eligible())
            cached = true
            #expect(await invoke() == false)
        }
        // A mounted network volume may have a local file URL. The live volume
        // adapter supplies no local identity for these folders.
        inspections.removeAll()
        location = folder
        volume = nil
        cached = false
        #expect(!eligible())
        cached = true
        #expect(await invoke() == false)
        #expect(inspections.contains(folder) && prompts.isEmpty && paths.isEmpty)
        volume = "A"
        #expect(eligible())
        #expect(await invoke() == false)
        #expect(prompts == [folder] && paths.isEmpty)
        accept = true
        for change in ["pane", "location", "offline", "volume", "replace", "remove"] {
            pane = a
            location = folder
            volume = "A"
            let old = scratch.path("moved-" + change)
            duringConsent = {
                switch change {
                case "pane": pane = b
                case "location": location = scratch.url
                case "offline": volume = nil
                case "volume": volume = "B"
                default:
                    do {
                        try FileManager.default.moveItem(at: folder, to: old)
                        if change == "replace" { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
                    } catch { Issue.record(error) }
                }
            }
            let count = prompts.count
            #expect(eligible())
            #expect(await invoke() == false)
            #expect(paths.isEmpty && prompts.count == count + 1 && prompts.last == folder)
            if change == "replace" { try FileManager.default.removeItem(at: folder) }
            if change == "replace" || change == "remove" { try FileManager.default.moveItem(at: old, to: folder) }
        }
        duringConsent = nil
        copied = false
        #expect(await invoke() == false)
        copied = true
        #expect(await invoke())
        #expect(paths == [folder.path, folder.path])
        #expect(prompts.count == 9 && prompts.allSatisfy { $0 == folder })
    }

    // Register the provider in the real registry. No custom generation
    // closure is supplied, so both modes must use the production adapter.
    private final class VersionedProvider: SharingIdentityProvider, @unchecked Sendable {
        let urls: [URL]
        private let lock = NSLock()
        private var replacement: URL?
        private var fault = ""
        private var reads: [URL] = []
        private let payloads: [URL: Data]
        private var downloaded: [URL] = []
        private var afterLookup: (@Sendable () async -> Void)?
        func afterNextLookup(_ action: @escaping @Sendable () async -> Void) {
            lock.withLock { afterLookup = action }
        }
        init(_ urls: [URL], payloads: [URL: Data] = [:]) {
            self.urls = urls
            self.payloads = payloads
        }
        var downloads: [URL] { lock.withLock { downloaded } }
        func replace(_ url: URL, with failure: String) {
            lock.withLock {
                replacement = url
                fault = failure
            }
        }
        func count(_ url: URL) -> Int { lock.withLock { reads.filter { $0 == url }.count } }
        func sharingIdentity(_ url: URL) async throws -> SharingIdentity? {
            let identity = try lookup(url)
            let callback = lock.withLock {
                defer { afterLookup = nil }
                return afterLookup
            }
            if let callback {
                await Task.yield()
                await callback()
            }
            return identity
        }
        private func lookup(_ url: URL) throws -> SharingIdentity? {
            #expect(!Thread.isMainThread)
            return try lock.withLock {
                guard urls.contains(url) else { throw CocoaError(.fileNoSuchFile) }
                reads.append(url)
                let id = url.lastPathComponent
                let checksum = CloudChecksum.dropbox(CloudContentHash.dropbox(payloads[url] ?? Data("content".utf8)))
                switch url == replacement ? fault : "" {
                case "replaced": return SharingIdentity(id: "new-id", version: "1", checksum: checksum)
                case "edited": return SharingIdentity(id: id, version: "2", checksum: checksum)
                case "unknown": return nil
                case "missing": throw CocoaError(.fileNoSuchFile)
                case "noID": return SharingIdentity(id: "", version: "1", checksum: checksum)
                case "noVersion": return SharingIdentity(id: id, version: "", checksum: checksum)
                default: return SharingIdentity(id: id, version: "1", checksum: checksum)
                }
            }
        }
        func list(_ folder: URL) throws -> [FileItem] {
            urls.map {
                FileItem(
                    url: $0, name: $0.lastPathComponent, isDirectory: false, size: 7,
                    modificationDate: Date(timeIntervalSince1970: 12345))
            }
        }
        private func unexpected() -> Error {
            Issue.record("Unexpected provider mutation or download")
            return CocoaError(.fileWriteUnknown)
        }
        func download(_ remote: URL, into localFolder: URL) throws -> URL {
            guard let data = payloads[remote] else { throw unexpected() }
            lock.withLock { downloaded.append(remote) }
            let result = localFolder.appendingPathComponent(remote.lastPathComponent)
            try data.write(to: result, options: .withoutOverwriting)
            return result
        }
        func upload(_ local: URL, into remoteFolder: URL) throws { throw unexpected() }
        func delete(_ remote: [URL]) throws { throw unexpected() }
        func makeFolder(_ remote: URL) throws { throw unexpected() }
        func rename(_ remote: URL, to newName: String) throws { throw unexpected() }
        func move(_ remote: [URL], into folder: URL) throws { throw unexpected() }
        func copy(_ remote: [URL], into folder: URL) throws { throw unexpected() }
        func rootTitle(_ url: URL) -> String { "Synthetic" }
    }

    @Test func driveSharingIgnoresConcurrentCacheReplacement() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        let anchor = NSView()
        let account = UUID(), id = "shared-file", drive = "shared-drive"
        let location = DriveLocation(accountID: account, collection: .folder(id, driveID: drive))
        let remote = location.url
        let content = Data("current".utf8)
        let checksum = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let config = DriveOAuthConfiguration(clientID: "synthetic", tokenURL: URL(string: "https://drive.invalid/token")!)
        let base = try #require(URL(string: "https://drive.invalid/drive/v3/"))
        let response = Locked("current")
        let expectedKey = Locked<String?>(nil)
        let dispatches = Counter()
        let requests = Locked<[String]>([])
        let installed = Locked<DriveClient?>(nil)
        defer { installed.change { $0 = nil } }
        let http = DriveHTTP { request in
            dispatches.add()
            let url = try #require(request.url)
            let fields: [String: Any]
            if url == config.tokenURL {
                try #require(request.httpMethod == "POST")
                fields = [
                    "access_token": "fixture", "expires_in": 3600, "token_type": "Bearer",
                    "scope": "https://www.googleapis.com/auth/drive",
                ]
            } else {
                let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
                try #require(request.httpMethod == "GET" && parts.scheme == "https" && parts.host == "drive.invalid")
                try #require(parts.path == "/drive/v3/files/" + id && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
                let query = parts.queryItems ?? []
                let requested = try #require(query.first { $0.name == "fields" }?.value)
                try #require(!query.contains { $0.name == "alt" || $0.name == "resourceKey" })
                let key = expectedKey.value
                let header = request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
                try #require(header == key.map { id + "/" + $0 })
                if key != nil { try #require(requested.split(separator: ",").contains("resourceKey")) }
                let current = response.value
                if current != "baseline" { try #require(requested.contains("sha256Checksum")) }
                requests.append(current)
                let canonical: [String: Any] = [
                    "id": id, "driveId": drive, "name": "item", "size": "7", "version": "1", "headRevisionId": "r1",
                    "mimeType": "text/plain", "trashed": false, "capabilities": ["canDownload": true], "sha256Checksum": checksum,
                ]
                // During the in-flight GET a normal local cache update arrives
                // carrying the old revision. The response itself must win.
                let client = try #require(installed.value)
                let old = try JSONDecoder().decode(DriveFile.self, from: JSONSerialization.data(withJSONObject: canonical))
                client.remember([old])
                var wire = canonical
                wire["resourceKey"] = key
                if current == "wrongKey" { wire["resourceKey"] = "other_key-3" }
                if current == "invalidKey" { wire["resourceKey"] = "invalid/key" }
                if current == "baseline" || current == "edited" {
                    wire["version"] = "2"
                    wire["headRevisionId"] = "r2"
                }
                if current == "wrongDrive" { wire["driveId"] = "different" }
                if current == "missingDigest" { wire["sha256Checksum"] = nil }
                if current == "invalidDigest" { wire["sha256Checksum"] = String(repeating: "z", count: 64) }
                if current == "wrongID" { wire["id"] = "another" }
                if current == "denied" { wire["capabilities"] = ["canDownload": false] }
                fields = wire
            }
            return (
                try JSONSerialization.data(withJSONObject: fields),
                try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        let credentials = MemoryCredentials()
        try credentials.save("fixture", clientID: config.clientID, accountID: account)
        let tokens = DriveTokenManager(configuration: config, accountID: account, credentials: credentials, http: http)
        let client = DriveClient(
            accountID: account, tokens: tokens, http: http, baseURL: base,
            mutationJournal: .init(folder: try scratch.folder("journal")),
            metadataDirectory: try scratch.folder("metadata"))
        installed.change { $0 = client }
        let provider = DriveProvider(accountID: account, client: client)
        RemoteFS.use(provider, for: remote)
        defer { RemoteFS.use(nil, for: remote) }
        response.change { $0 = "baseline" }
        let normal = try await client.file(id)
        try #require(normal.version == "1" && requests.value == ["baseline"])
        response.change { $0 = "edited" }
        let fresh = try await client.sharingMetadata(id, resourceKey: nil)
        try #require(fresh.file.version == "2" && fresh.file.headRevisionId == "r2" && fresh.sha256Checksum == checksum)
        try #require(client.cachedFile(for: remote)?.version == "1")
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            let key = "test_key-123"
            let keyed = DriveLocation(accountID: account, collection: location.collection, resourceKey: key).url
            let stages = ["current", "edited", "wrongDrive", "wrongID", "denied", "missingDigest", "invalidDigest", "wrongBytes"]
            let cases = stages.map { ($0, remote) } + ["current", "wrongKey", "invalidKey", "lateKey"].map { ($0, keyed) }
            for (stage, selection) in cases {
                expectedKey.change { $0 = selection == keyed ? key : nil }
                response.change { $0 = "current" }
                requests.change { $0.removeAll() }
                let folder = try scratch.folder(UUID().uuidString)
                let local = folder.appendingPathComponent("item")
                var events: [String] = []
                var retained: PreparedSharingItems?
                let owner = SharingCoordinator(
                    prepare: { urls, _ in
                        events.append("prepare")
                        try #require(urls == [selection])
                        if stage == "lateKey" { response.change { $0 = "wrongKey" } }
                        try (stage == "wrongBytes" ? Data("another".utf8) : content).write(to: local)
                        let result = PreparedSharingItems(urls: [local], folder: folder)
                        retained = result
                        return result
                    },
                    presenter: { session in
                        events.append("present")
                        #expect(session.prepared?.urls == [local] && (try? Data(contentsOf: local)) == content)
                    },
                    confirm: { urls, requested in
                        events.append("confirm")
                        #expect(requests.value == ["current"])
                        if stage != "wrongBytes" && stage != "lateKey" { response.change { $0 = stage } }
                        return urls == [selection] && requested == mode
                    })
                defer { owner.cancelAll() }
                let session = try #require(owner.share([selection], mode: mode, from: anchor))
                if let task = session.task { await task.value }
                if stage == "current" {
                    #expect(events == ["confirm", "prepare", "present"] && requests.value.count >= 3)
                    session.finish()
                } else if stage == "lateKey" {
                    #expect(events == ["confirm", "prepare"] && requests.value == ["current", "current", "wrongKey"])
                } else if stage == "wrongBytes" {
                    #expect(events == ["confirm", "prepare"])
                } else {
                    #expect(events == ["confirm"] && requests.value == ["current", stage])
                }
                #expect(session.finished && owner.sessions.isEmpty)
                if let retained {
                    #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: folder.path) })
                    withExtendedLifetime(retained) {}
                }
            }

            // Malformed or ambiguous keys must never become headers or
            // silently degrade into an unkeyed lookup, even with cached data.
            expectedKey.change { $0 = nil }
            response.change { $0 = "current" }
            let malformed = ["", "invalid/key", "two,keys", "white space", "nonASCIIé"]
            var invalidURLs = malformed.map {
                DriveLocation(accountID: account, collection: location.collection, resourceKey: $0).url
            }
            invalidURLs.append(try #require(URL(string: keyed.absoluteString + "&resourceKey=second")))
            invalidURLs.append(try #require(URL(string: remote.absoluteString + "&resourceKey")))
            for invalid in invalidURLs {
                let before = dispatches.value
                var events: [String] = []
                let owner = SharingCoordinator(
                    prepare: { _, _ in
                        events.append("prepare")
                        throw CocoaError(.fileReadUnknown)
                    }, presenter: { _ in events.append("present") },
                    confirm: { _, _ in
                        events.append("confirm")
                        return true
                    })
                defer { owner.cancelAll() }
                let session = owner.share([invalid], mode: mode, from: anchor)
                if let task = session?.task { await task.value }
                #expect(dispatches.value == before && events.isEmpty)
                #expect(owner.sessions.isEmpty && session?.finished != false)
            }
        }
    }

    private func verifyDropboxShareScope() async throws {
        let scratch = try Scratch()
        let account = UUID(), namespace = "1001", id = "id:selection"
        let remote = DropboxLocation(accountID: account, itemID: id, namespaceID: namespace).url
        let config = DropboxConfiguration(
            appKey: "fixture", tokenURL: URL(string: "https://dropbox.invalid/token")!,
            apiURL: URL(string: "https://dropbox.invalid/2/")!)
        let checksum = CloudContentHash.dropbox(Data("current".utf8))
        let requests = Counter()
        let http = CloudHTTPTransport(send: { request in
            let url = try #require(request.url)
            try #require(request.httpMethod == "POST")
            let data: Data
            if url == config.tokenURL {
                data = Data(#"{"access_token":"synthetic","expires_in":3600,"token_type":"Bearer"}"#.utf8)
            } else {
                try #require(url.absoluteString == "https://dropbox.invalid/2/files/get_metadata")
                let header = try #require(request.value(forHTTPHeaderField: "Dropbox-API-Path-Root"))
                let root = try JSONDecoder().decode([String: String].self, from: Data(header.utf8))
                try #require(root == [".tag": "namespace_id", "namespace_id": namespace])
                let body = try #require(request.httpBody)
                let args = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                try #require(args["path"] as? String == id)
                requests.add()
                data = try JSONEncoder().encode(
                    DropboxItem(
                        id: id, name: "item", path: "/item", rev: "r1",
                        size: 7, contentHash: checksum))
            }
            return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        let credentials = MemoryCredentials()
        try credentials.save("fixture", clientID: config.appKey, accountID: account)
        let tokens = DropboxTokens.session(configuration: config, accountID: account, credentials: credentials, http: http)
        let client = DropboxClient(accountID: account, configuration: config, tokens: tokens, directory: scratch.url, http: http)
        let provider = DropboxProvider(client: client)
        await provider.stopFeeds()
        RemoteFS.use(provider, for: remote)
        defer { RemoteFS.use(nil, for: remote) }
        let anchor = NSView()
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            for matches in [true, false] {
                let initial = requests.value
                let folder = try scratch.folder(UUID().uuidString)
                let file = folder.appendingPathComponent("item")
                var presented = false, prepared = false
                let owner = SharingCoordinator(
                    prepare: { selection, _ in
                        try #require(selection == [remote] && requests.value >= initial + 2)
                        prepared = true
                        try Data((matches ? "current" : "another").utf8).write(to: file)
                        return PreparedSharingItems(urls: [file], folder: folder)
                    },
                    presenter: { session in
                        presented = true
                        #expect(session.prepared?.urls == [file] && requests.value >= initial + 3)
                    },
                    confirm: { urls, requested in
                        urls == [remote] && requested == mode && requests.value > initial
                    })
                defer { owner.cancelAll() }
                let session = try #require(owner.share([remote], mode: mode, from: anchor))
                if let task = session.task { await task.value }
                #expect(prepared && presented == matches)
                if matches { session.finish() }
                #expect(session.finished && owner.sessions.isEmpty)
                #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: folder.path) })
            }
        }
    }

    @Test func remoteSharingChecksStagedBytesAcrossProviderChanges() async throws {
        _ = NSApplication.shared
        try await verifyDropboxShareScope()
        let anchor = NSView()
        let root = try #require(URL(string: "sftp://stage-\(UUID().uuidString.lowercased()).invalid/"))
        let a = root.appendingPathComponent("first"), b = root.appendingPathComponent("second")
        let bytes = [a: Data("first-A".utf8), b: Data("other-B".utf8)]
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            for member in [a, b] {
                for scenario in [
                    "stable", "temporary", "identical", "reinserted", "unrelated", "persistent",
                    "swapped", "symlink", "missing", "extra", "localChanged",
                ] {
                    let transient = scenario == "temporary" || scenario == "identical"
                    let unrelated = try #require(URL(string: "sftp://unrelated-\(UUID().uuidString.lowercased()).invalid/"))
                    let scratch = try Scratch()
                    let original = try scratch.file("original", "first-A")
                    let staging = try scratch.folder("stage")
                    let selection = [a, original, b]
                    let expected = [staging.appendingPathComponent("first"), original, staging.appendingPathComponent("second")]
                    let source = VersionedProvider([a, b], payloads: bytes)
                    var other = bytes
                    if scenario == "temporary" { other[member] = Data("wrong-X".utf8) }
                    let replacement = VersionedProvider([a, b], payloads: other)
                    RemoteFS.use(source, for: root)
                    defer { RemoteFS.use(nil, for: root) }
                    var prepared: PreparedSharingItems?
                    var events: [String] = []
                    let coordinator = SharingCoordinator(
                        prepare: { urls, _ in
                            try #require(urls == selection)
                            events.append("prepare")
                            var local: [URL] = []
                            for url in urls {
                                if url == original { local.append(original); continue }
                                if url == member {
                                    if transient { RemoteFS.use(replacement, for: root) }
                                    if scenario == "reinserted" {
                                        RemoteFS.use(nil, for: root)
                                        RemoteFS.use(source, for: root)
                                    }
                                    if scenario == "unrelated" {
                                        RemoteFS.use(replacement, for: unrelated)
                                        RemoteFS.use(nil, for: unrelated)
                                    }
                                }
                                let provider = try #require(RemoteFS.provider(for: url))
                                let file = try provider.download(url, into: staging)
                                if url == member && transient {
                                    try #require(provider === replacement)
                                    let stagedBytes = try Data(contentsOf: file)
                                    if scenario == "identical" {
                                        try #require(stagedBytes == bytes[member])
                                    } else {
                                        try #require(stagedBytes == Data("wrong-X".utf8))
                                    }
                                    RemoteFS.use(source, for: root)
                                }
                                if url == member && scenario == "symlink" {
                                    let matching = try scratch.file("matching", url == a ? "first-A" : "other-B")
                                    try FileManager.default.removeItem(at: file)
                                    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: matching)
                                }
                                local.append(file)
                            }
                            if scenario == "persistent" { RemoteFS.use(replacement, for: root) }
                            if scenario == "swapped" { local.swapAt(0, 2) }
                            if scenario == "missing" { local.removeLast() }
                            if scenario == "extra" { local.append(original) }
                            if scenario == "localChanged" { local[1] = try scratch.file("another-local", "first-A") }
                            let result = PreparedSharingItems(urls: local, folder: staging)
                            prepared = result
                            return result
                        },
                        presenter: { session in
                            events.append("present")
                            #expect(session.prepared?.urls == expected)
                            #expect((try? Data(contentsOf: expected[0])) == bytes[a])
                            #expect((try? Data(contentsOf: expected[2])) == bytes[b])
                        },
                        confirm: { urls, requested in
                            events.append("confirm")
                            return urls == selection && requested == mode
                        })
                    defer { coordinator.cancelAll() }
                    let session = try #require(coordinator.share(selection, mode: mode, from: anchor))
                    if let task = session.task { await task.value }
                    try #require(prepared != nil)
                    if scenario == "stable" || scenario == "unrelated" {
                        #expect(events == ["confirm", "prepare", "present"])
                        session.finish()
                    } else {
                        #expect(events == ["confirm", "prepare"])
                    }
                    if transient {
                        #expect(replacement.downloads == [member] && source.downloads == [member == a ? b : a])
                        #expect(RemoteFS.provider(for: member) === source)
                    } else {
                        #expect(source.downloads == [a, b])
                    }
                    #expect(session.finished && session.prepared == nil && coordinator.sessions.isEmpty)
                    #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: staging.path) })
                    withExtendedLifetime(prepared) {}
                    #expect(scratch.read("original") == "first-A")
                    if scenario == "symlink" { #expect(scratch.read("matching") == (member == a ? "first-A" : "other-B")) }
                    if scenario == "localChanged" { #expect(scratch.read("another-local") == "first-A") }
                }
            }
        }
    }

    @Test func secondProviderSwapCannotHideBehindStableFirstRoot() async throws {
        _ = NSApplication.shared
        let anchor = NSView()
        let suffix = UUID().uuidString.lowercased()
        let first = try #require(URL(string: "sftp://first-\(suffix).invalid/one"))
        let second = try #require(URL(string: "sftp://second-\(suffix).invalid/two"))
        let selection = [first, second]
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            for scenario in [
                "stable", "temporary", "persistent", "reinserted",
                "lateTemporary", "latePersistent", "lateReinsert", "lateUnrelated",
                "lateFirstTemporary", "lateFirstPersistent", "lateFirstReinsert",
            ] {
                let late = scenario.hasPrefix("late")
                let affectsFirst = scenario.hasPrefix("lateFirst")
                let firstVerified = Counter()
                let swapped = Counter()
                let unrelated = try #require(URL(string: "sftp://unrelated-\(suffix).invalid/file"))
                let scratch = try Scratch()
                let stage = try scratch.folder("stage")
                let a = VersionedProvider([first], payloads: [first: Data("first-A".utf8)])
                let b = VersionedProvider([second], payloads: [second: Data("other-B".utf8)])
                let other = VersionedProvider([second], payloads: [second: Data("other-B".utf8)])
                let replacement = VersionedProvider([first], payloads: [first: Data("first-A".utf8)])
                RemoteFS.use(a, for: first)
                RemoteFS.use(b, for: second)
                defer {
                    RemoteFS.use(nil, for: first)
                    RemoteFS.use(nil, for: second)
                }
                var events: [String] = []
                var retained: PreparedSharingItems?
                let owner = SharingCoordinator(
                    prepare: { urls, _ in
                        events.append("prepare")
                        try #require(urls == selection && a.count(first) >= 2 && b.count(second) >= 2)
                        let original = try #require(RemoteFS.provider(for: first))
                        let one = try original.download(first, into: stage)
                        if scenario == "reinserted" {
                            RemoteFS.use(nil, for: second)
                            RemoteFS.use(b, for: second)
                        } else if scenario != "stable" && !late {
                            RemoteFS.use(other, for: second)
                        }
                        let actual = try #require(RemoteFS.provider(for: second))
                        let two = try actual.download(second, into: stage)
                        try #require(try Data(contentsOf: two) == Data("other-B".utf8))
                        if scenario == "temporary" { RemoteFS.use(b, for: second) }
                        if late {
                            // Arm only once both matching copies exist. The last
                            // identity lookup returns the original tuple even
                            // though the registration changed before it returned.
                            if affectsFirst {
                                a.afterNextLookup { firstVerified.add() }
                            }
                            b.afterNextLookup {
                                #expect(RemoteFS.provider(for: first) === a && RemoteFS.provider(for: second) === b)
                                switch scenario {
                                case "lateFirstTemporary", "lateFirstPersistent", "lateFirstReinsert":
                                    // The first result has already been computed.
                                    // Wait without holding either provider's lock if
                                    // the two final lookups were scheduled in parallel.
                                    let ready = await poll(timeout: 3) { firstVerified.value == 1 }
                                    #expect(ready && a.count(first) >= 3 && b.count(second) >= 3)
                                    guard ready else { return }
                                    await Task.yield()
                                    if scenario == "lateFirstReinsert" {
                                        RemoteFS.use(nil, for: first)
                                        RemoteFS.use(a, for: first)
                                    } else {
                                        RemoteFS.use(replacement, for: first)
                                        #expect(RemoteFS.provider(for: first) === replacement)
                                        if scenario == "lateFirstTemporary" { RemoteFS.use(a, for: first) }
                                    }
                                    #expect(RemoteFS.provider(for: second) === b)
                                case "lateUnrelated":
                                    RemoteFS.use(other, for: unrelated)
                                    RemoteFS.use(nil, for: unrelated)
                                case "lateReinsert":
                                    RemoteFS.use(nil, for: second)
                                    RemoteFS.use(b, for: second)
                                default:
                                    RemoteFS.use(other, for: second)
                                    #expect(RemoteFS.provider(for: second) === other)
                                    if scenario == "lateTemporary" { RemoteFS.use(b, for: second) }
                                }
                                swapped.add()
                            }
                        }
                        let prepared = PreparedSharingItems(urls: [one, two], folder: stage)
                        retained = prepared
                        return prepared
                    },
                    presenter: { session in
                        events.append("present")
                        #expect(a.count(first) >= 3 && b.count(second) >= 3)
                        #expect(session.prepared?.urls == [scratch.path("stage/one"), scratch.path("stage/two")])
                    },
                    confirm: { urls, requested in
                        events.append("confirm")
                        return urls == selection && mode == requested
                    })
                defer { owner.cancelAll() }
                let session = try #require(owner.share(selection, mode: mode, from: anchor))
                if let task = session.task { await task.value }
                try #require(retained != nil && a.downloads == [first] && replacement.downloads.isEmpty)
                #expect(RemoteFS.provider(for: first) === (scenario == "lateFirstPersistent" ? replacement : a))
                #expect(firstVerified.value == (affectsFirst ? 1 : 0))
                #expect(swapped.value == (late ? 1 : 0))
                if scenario == "stable" || scenario == "lateUnrelated" {
                    #expect(events == ["confirm", "prepare", "present"])
                    session.finish()
                } else {
                    #expect(events == ["confirm", "prepare"])
                }
                if scenario == "temporary" || scenario == "persistent" {
                    #expect(other.downloads == [second] && b.downloads.isEmpty)
                } else {
                    #expect(b.downloads == [second] && other.downloads.isEmpty)
                }
                if scenario == "persistent" || scenario == "latePersistent" {
                    #expect(RemoteFS.provider(for: second) === other)
                } else {
                    #expect(RemoteFS.provider(for: second) === b)
                }
                #expect(session.finished && session.prepared == nil && owner.sessions.isEmpty)
                #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: stage.path) })
                withExtendedLifetime(retained) {}
            }
        }
    }

    private nonisolated static func changeStagedCopy(_ file: URL, original: Data, scenario: String) throws {
        let fm = FileManager.default
        let before = try fm.attributesOfItem(atPath: file.path)
        let inode = try #require(before[.systemFileNumber] as? NSNumber)
        let date = try #require(before[.modificationDate] as? Date)
        try #require(try Data(contentsOf: file) == original)
        guard scenario != "stable" else { return }
        let bytes = scenario == "identical" ? original : Data("changed".utf8)
        try #require(bytes.count == original.count)
        if scenario == "edit" {
            let writer = try FileHandle(forWritingTo: file)
            try writer.write(contentsOf: bytes)
            try writer.close()
        } else {
            // Keep the original inode alive until staging is cleaned up.
            try fm.moveItem(at: file, to: file.appendingPathExtension("previous"))
            try bytes.write(to: file, options: .withoutOverwriting)
        }
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let after = try fm.attributesOfItem(atPath: file.path)
        let next = try #require(after[.systemFileNumber] as? NSNumber)
        try #require((next == inode) == (scenario == "edit"))
        try #require(try Data(contentsOf: file) == bytes)
    }

    @Test func stagedFilesStayVerifiedThroughLastProviderLookup() async throws {
        _ = NSApplication.shared
        let anchor = NSView()
        let suffix = UUID().uuidString.lowercased()
        let first = try #require(URL(string: "sftp://first-\(suffix).invalid/one"))
        let second = try #require(URL(string: "sftp://second-\(suffix).invalid/two"))
        let firstBytes = Data("first-A".utf8), secondBytes = Data("other-B".utf8)
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            for member in [first, second] {
                for scenario in ["stable", "replace", "identical", "edit"] {
                    let scratch = try Scratch()
                    let original = try scratch.file("original", "keep me")
                    let stage = try scratch.folder("stage")
                    let selection = [first, original, second]
                    let a = VersionedProvider([first], payloads: [first: firstBytes])
                    let b = VersionedProvider([second], payloads: [second: secondBytes])
                    RemoteFS.use(a, for: first)
                    RemoteFS.use(b, for: second)
                    defer {
                        RemoteFS.use(nil, for: first)
                        RemoteFS.use(nil, for: second)
                    }
                    let initialA = try #require(RemoteFS.sharingBinding(for: first))
                    let initialB = try #require(RemoteFS.sharingBinding(for: second))
                    try #require(initialA.provider === a && initialB.provider === b)
                    func verifiedRegistrations() throws -> (VersionedProvider, VersionedProvider) {
                        let currentA = try #require(RemoteFS.sharingBinding(for: first))
                        let currentB = try #require(RemoteFS.sharingBinding(for: second))
                        try #require(currentA.provider === initialA.provider && currentA.generation == initialA.generation)
                        try #require(currentB.provider === initialB.provider && currentB.generation == initialB.generation)
                        return (try #require(currentA.provider as? VersionedProvider), try #require(currentB.provider as? VersionedProvider))
                    }
                    var events: [String] = []
                    let firstVerified = Counter(), lastLookup = Counter()
                    var retained: PreparedSharingItems?
                    let local = [scratch.path("stage/one"), original, scratch.path("stage/two")]
                    var delays: [TimeInterval] = []
                    var now: TimeInterval = 0
                    var runDueCleanup: (() -> Void)?
                    func verifyBytes() throws {
                        _ = try verifiedRegistrations()
                        #expect(try Data(contentsOf: local[0]) == firstBytes)
                        #expect(try Data(contentsOf: local[1]) == Data("keep me".utf8))
                        #expect(try Data(contentsOf: local[2]) == secondBytes)
                    }
                    let owner = SharingCoordinator(
                        prepare: { urls, _ in
                            events.append("prepare")
                            try #require(urls == selection && a.count(first) >= 2 && b.count(second) >= 2)
                            let one = try a.download(first, into: stage)
                            let two = try b.download(second, into: stage)
                            let item = member == first ? one : two
                            let bytes = member == first ? firstBytes : secondBytes
                            a.afterNextLookup { firstVerified.add() }
                            b.afterNextLookup {
                                let ready = await poll(timeout: 3) { firstVerified.value == 1 }
                                guard ready else { Issue.record("First post-staging lookup never completed"); return }
                                await Task.yield()
                                do {
                                    try Self.changeStagedCopy(item, original: bytes, scenario: scenario)
                                    lastLookup.add()
                                } catch { Issue.record(error) }
                            }
                            let prepared = PreparedSharingItems(urls: [one, original, two], folder: stage)
                            retained = prepared
                            return prepared
                        },
                        presenter: { session in
                            events.append("present")
                            #expect(lastLookup.value == 1)
                            #expect(session.prepared?.urls == [scratch.path("stage/one"), original, scratch.path("stage/two")])
                            #expect(scratch.read("stage/one") == "first-A" && scratch.read("stage/two") == "other-B")
                        },
                        confirm: { urls, requested in
                            events.append("confirm")
                            return urls == selection && requested == mode
                        },
                        cleanup: { items, delay in
                            #expect(items === retained && items.urls == local)
                            delays.append(delay)
                            if delay == 0 { items.cleanup(); return }
                            let deadline = now + delay
                            runDueCleanup = { if now >= deadline { items.cleanup() } }
                        })
                    defer { owner.cancelAll() }
                    let session = try #require(owner.share(selection, mode: mode, from: anchor))
                    if let task = session.task { await task.value }
                    try #require(retained != nil && firstVerified.value == 1 && lastLookup.value == 1)
                    #expect(a.count(first) >= 3 && b.count(second) >= 3)
                    #expect(RemoteFS.provider(for: first) === a && RemoteFS.provider(for: second) === b)
                    _ = try verifiedRegistrations()
                    #expect(a.downloads == [first] && b.downloads == [second])
                    if scenario == "stable" {
                        try #require(events == ["confirm", "prepare", "present"] && session.prepared?.urls == local)
                        // No service discovery or dispatch. Exercise the real
                        // delegates after full provider and staged-byte validation.
                        let service = NSSharingService(
                            title: "Fixture", image: NSImage(size: NSSize(width: 1, height: 1)),
                            alternateImage: nil
                        ) { Issue.record("Unexpected sharing dispatch") }
                        if mode == .picker {
                            let picker = NSSharingServicePicker(items: local)
                            try #require(session.sharingServicePicker(picker, delegateFor: service) === session)
                            session.sharingServicePicker(picker, didChoose: service)
                        }
                        try #require(!session.finished && owner.sessions[session.id] === session && delays.isEmpty)
                        try verifyBytes()
                        session.sharingService(service, didShareItems: local)
                        try #require(session.finished && session.prepared == nil && owner.sessions.isEmpty)
                        try #require(delays == [600])
                        let advance = try #require(runDueCleanup)
                        try verifyBytes()
                        now = 599
                        advance()
                        try verifyBytes()
                        #expect(delays == [600])
                        now = 600
                        advance()
                    } else {
                        #expect(events == ["confirm", "prepare"] && delays == [0])
                    }
                    #expect(session.finished && session.prepared == nil && owner.sessions.isEmpty)
                    #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: stage.path) })
                    #expect(!FileManager.default.fileExists(atPath: local[0].path))
                    #expect(!FileManager.default.fileExists(atPath: local[2].path))
                    withExtendedLifetime(retained) {}
                    #expect(scratch.read("original") == "keep me")
                    // Consult the registry again after cleanup. The original
                    // object references alone would conceal re-registration.
                    let (currentA, currentB) = try verifiedRegistrations()
                    let check = try scratch.folder("check")
                    let untouchedFirst = try currentA.download(first, into: check)
                    let untouchedSecond = try currentB.download(second, into: check)
                    #expect(try Data(contentsOf: untouchedFirst) == firstBytes)
                    #expect(try Data(contentsOf: untouchedSecond) == secondBytes)
                }
            }
        }
    }

    @Test func localSharingRejectsReplacementAndInPlaceEdits() async throws {
        _ = NSApplication.shared
        let anchor = NSView()
        let keyed = DriveLocation(accountID: UUID(), collection: .folder("selected"), resourceKey: "private-key").url
        let display = SharingCoordinator.displayName(keyed)
        #expect(display.contains("selected") && !display.contains("resourceKey") && !display.contains("private-key"))
        let remote = try #require(URL(string: "sftp://user:secret@files.invalid/selected?token=hidden#private"))
        #expect(SharingCoordinator.displayName(remote) == "sftp://files.invalid/selected")
        let errors = Locked<[String]>([])
        let observer = NotificationCenter.default.addObserver(forName: StatusCenter.message, object: nil, queue: nil) { note in
            if note.userInfo?["error"] as? Bool == true, let text = note.object as? String { errors.append(text) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let fm = FileManager.default
        let timestamp = Date(timeIntervalSince1970: 1_600_000_000)
        func inode(_ url: URL) throws -> UInt64 {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            let number = try #require(attributes[.systemFileNumber] as? NSNumber)
            return number.uint64Value
        }
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            let links = try Scratch()
            let target = try links.file("target", "original")
            let link = try links.symlink("link", to: target.path)
            let blocked = SharingCoordinator(
                prepare: { _, _ in
                    Issue.record("Unexpected preparation")
                    throw CancellationError()
                }, presenter: { _ in Issue.record("Unexpected presentation") },
                confirm: { _, _ in
                    Issue.record("Unexpected confirmation"); return false
                })
            let beforeLink = errors.value.count
            #expect(blocked.share([link], mode: mode, from: anchor) == nil)
            #expect(errors.value.count == beforeLink + 1 && errors.value.last?.contains("symbolic link") == true)
            #expect(blocked.sessions.isEmpty && links.read("target") == "original")
            for index in [0, 1] {
                for stage in ["consent", "prepare", "stable"] {
                    for replace in (stage == "stable" ? [false] : [false, true]) {
                        let scratch = try Scratch()
                        let first = try scratch.file("first", "initial")
                        let second = try scratch.file("second", "initial")
                        let selection = [first, second]
                        let member = selection[index]
                        let sibling = selection[1 - index]
                        let displaced = scratch.path("displaced")
                        let stageFolder = scratch.path("stage")
                        try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: member.path)
                        let before = try inode(member)
                        var events: [String] = []
                        var retained: PreparedSharingItems?
                        var mutationCount = 0
                        var expectedInode = before
                        func mutate() throws {
                            mutationCount += 1
                            if replace {
                                // Keep the old inode alive and recreate the exact bytes at the original path.
                                try fm.moveItem(at: member, to: displaced)
                                try Data("initial".utf8).write(to: member, options: .withoutOverwriting)
                            } else {
                                let writer = try FileHandle(forWritingTo: member)
                                try writer.write(contentsOf: Data("changed".utf8))
                                try writer.close()
                            }
                            try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: member.path)
                            let after = try inode(member)
                            try #require((before != after) == replace)
                            expectedInode = after
                            let attributes = try fm.attributesOfItem(atPath: member.path)
                            try #require(attributes[.modificationDate] as? Date == timestamp)
                            try #require((attributes[.size] as? NSNumber)?.intValue == 7)
                        }
                        // Omit generation injection to exercise the real local validator.
                        let errorCount = errors.value.count
                        let owner = SharingCoordinator(
                            prepare: { urls, _ in
                                events.append("prepare")
                                try #require(urls == selection)
                                _ = try scratch.file("stage/temporary", "staging")
                                let result = PreparedSharingItems(urls: urls, folder: stageFolder)
                                retained = result
                                if stage == "prepare" { try mutate() }
                                return result
                            },
                            presenter: { session in
                                events.append("present")
                                #expect(session.prepared?.urls == selection)
                            },
                            confirm: { urls, requested in
                                events.append("confirm")
                                if stage == "consent" {
                                    do { try mutate() } catch { Issue.record(error); return false }
                                }
                                return urls == selection && requested == mode
                            })
                        defer { owner.cancelAll() }
                        let session = try #require(owner.share(selection, mode: mode, from: anchor))
                        if let task = session.task { await task.value }
                        if stage == "stable" {
                            #expect(errors.value.count == errorCount)
                            #expect(events == ["confirm", "prepare", "present"] && mutationCount == 0)
                            session.finish()
                        } else {
                            #expect(errors.value.count == errorCount + 1 && errors.value.last?.contains("changed") == true)
                            #expect(mutationCount == 1)
                            #expect(events == (stage == "consent" ? ["confirm"] : ["confirm", "prepare"]))
                        }
                        #expect(session.finished && session.prepared == nil && owner.sessions.isEmpty)
                        #expect((retained == nil) == (stage == "consent"))
                        #expect(await poll(timeout: 3) { !fm.fileExists(atPath: stageFolder.path) })
                        withExtendedLifetime(retained) {}
                        let expected = stage == "stable" || replace ? "initial" : "changed"
                        #expect(try Data(contentsOf: member) == Data(expected.utf8))
                        #expect(try Data(contentsOf: sibling) == Data("initial".utf8))
                        #expect(try inode(member) == expectedInode)
                        if replace {
                            #expect(try inode(displaced) == before)
                            #expect(scratch.read("displaced") == "initial")
                        }
                    }
                }
            }
        }
    }

    @Test func remoteSharingRequiresStableProviderIdentity() async throws {
        _ = NSApplication.shared
        let anchor = NSView()
        let root = try #require(URL(string: "sftp://sharing-\(UUID().uuidString.lowercased()).invalid/"))
        let urls = ["one", "two"].map { root.appendingPathComponent($0) }
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            for member in urls {
                for stage in ["initial", "consent", "prepared", "stable"] {
                    let faults =
                        stage == "stable"
                        ? ["none"]
                        : (stage == "initial" ? ["unknown", "missing", "noID", "noVersion"] : ["replaced", "edited", "unknown", "missing"])
                    for fault in faults {
                        let provider = VersionedProvider(urls)
                        RemoteFS.use(provider, for: root)
                        defer { RemoteFS.use(nil, for: root) }
                        try #require(RemoteFS.provider(for: member) === provider)
                        let scratch = try Scratch()
                        let original = try provider.list(root)
                        let staged = try scratch.folder("stage")
                        let copies = try urls.map { try scratch.file("stage/" + $0.lastPathComponent, "content") }
                        var events = [String]()
                        var retained: PreparedSharingItems?
                        if stage == "initial" { provider.replace(member, with: fault) }
                        let coordinator = SharingCoordinator(
                            prepare: { selection, _ in
                                events.append("prepare")
                                #expect(selection == urls && urls.allSatisfy { provider.count($0) >= 2 })
                                if stage == "prepared" { provider.replace(member, with: fault) }
                                let prepared = PreparedSharingItems(urls: copies, folder: staged)
                                retained = prepared
                                return prepared
                            },
                            presenter: { session in
                                events.append("present")
                                #expect(session.prepared?.urls == copies && urls.allSatisfy { provider.count($0) >= 3 })
                            },
                            confirm: { selection, requested in
                                events.append("confirm")
                                #expect(requested == mode && selection == urls && urls.allSatisfy { provider.count($0) >= 1 })
                                if stage == "consent" { provider.replace(member, with: fault) }
                                return true
                            })
                        defer { coordinator.cancelAll() }
                        let session = try #require(coordinator.share(urls, mode: mode, from: anchor))
                        if let task = session.task { await task.value }
                        let current = try provider.list(root)
                        #expect(current.map(\.url) == original.map(\.url))
                        #expect(current.map(\.size) == original.map(\.size))
                        #expect(current.map(\.modificationDate) == original.map(\.modificationDate))
                        if stage == "stable" {
                            #expect(events == ["confirm", "prepare", "present"])
                            session.finish()
                        } else if stage == "prepared" {
                            #expect(events == ["confirm", "prepare"] && provider.count(member) >= 3)
                        } else if stage == "consent" {
                            #expect(events == ["confirm"] && provider.count(member) >= 2)
                        } else {
                            #expect(events.isEmpty && provider.count(member) >= 1)
                        }
                        #expect(session.finished && session.prepared == nil && coordinator.sessions.isEmpty)
                        if let retained {
                            #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: staged.path) })
                            withExtendedLifetime(retained) {}
                        } else {
                            #expect(copies.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                        }
                    }
                }
            }
        }
    }

    @Test func sharingRequiresCurrentConfirmedSelection() async throws {
        _ = NSApplication.shared
        let anchor = NSView(frame: CGRect(x: 0, y: 0, width: 120, height: 36))
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            for member in [0, 1] {
                for stage in ["offline", "declined", "changed", "disconnected", "cancelled", "lost", "replaced", "accepted"] {
                    let scratch = try Scratch()
                    let source = try scratch.file("selected.txt", "local")
                    let remote = try #require(URL(string: "sftp://synthetic.invalid/other"))
                    let selection = [source, remote]
                    let folder = try scratch.folder("stage")
                    let local = try scratch.file("stage/other", "download")
                    var epoch: UInt64? = stage == "offline" ? nil : 7
                    var events = [String]()
                    var observedDisconnect = false
                    var retained: PreparedSharingItems?
                    weak var owner: SharingCoordinator?
                    let coordinator = SharingCoordinator(
                        prepare: { urls, _ in
                            events.append("prepare")
                            #expect(urls == selection)
                            let prepared = PreparedSharingItems(urls: [source, local], folder: folder)
                            retained = prepared
                            if stage == "lost" { epoch = nil }
                            if stage == "replaced" { epoch = 52 }
                            return prepared
                        },
                        presenter: { session in
                            events.append("present")
                            #expect(session.prepared?.urls == [source, local])
                            #expect(FileManager.default.fileExists(atPath: local.path))
                        },
                        confirm: { urls, intended in
                            events.append("confirm")
                            #expect(urls == selection && intended == mode)
                            if stage == "changed" { epoch = 8 }
                            if stage == "disconnected" { epoch = nil }
                            if stage == "cancelled" { owner?.cancelAll() }
                            return stage != "declined"
                        },
                        generation: { url in
                            guard url == selection[member] else { return 0 }
                            if stage == "disconnected" && epoch == nil { observedDisconnect = true }
                            return epoch
                        })
                    owner = coordinator
                    defer { coordinator.cancelAll() }
                    let session = coordinator.share(selection, mode: mode, from: anchor)
                    if stage != "offline" { try #require(session != nil) }
                    if let task = session?.task { await task.value }
                    if stage == "accepted" {
                        #expect(events == ["confirm", "prepare", "present"])
                        #expect(coordinator.sessions.count == 1 && session?.finished == false)
                        session?.finish()
                    } else if stage == "lost" || stage == "replaced" {
                        #expect(events == ["confirm", "prepare"])
                    } else {
                        #expect(events == (stage == "offline" ? [] : ["confirm"]))
                    }
                    if stage == "disconnected" {
                        #expect(observedDisconnect && events == ["confirm"])
                        #expect(retained == nil && session?.prepared == nil && session?.finished == true)
                        #expect(scratch.read("stage/other") == "download")
                    }
                    #expect(coordinator.sessions.isEmpty)
                    if let retained {
                        #expect(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: folder.path) })
                        withExtendedLifetime(retained) {}
                    }
                    #expect(scratch.read("selected.txt") == "local")
                }
            }
        }
    }

    @Test func successfulSharesRetainStagedCopies() async throws {
        _ = NSApplication.shared
        let anchor = NSView(frame: CGRect(x: 0, y: 0, width: 120, height: 36))
        let remote = try #require(URL(string: "sftp://synthetic.invalid/temporary"))
        #expect(SharingSession.successfulShareRetentionInterval == 600)
        #expect(SharingPreparation.successfulShareRetentionInterval == 600)
        for mode in [SharingCoordinator.Mode.picker, .airDrop] {
            let outcomes = ["default", "custom", "failure", "cancel"] + (mode == .picker ? ["pickerCancelled"] : [])
            let cases = outcomes.map { ($0, false) } + outcomes.map { ($0, true) }
            for (terminal, mixed) in cases {
                let scratch = try Scratch()
                let staged = try scratch.folder("stage")
                let file = try scratch.file("stage/file", "pending consumer")
                let local = try scratch.file("file", "original local bytes")
                let originalBytes = try Data(contentsOf: local)
                let selection = mixed ? [local, remote] : [remote]
                let preparedURLs = mixed ? [local, file] : [file]
                func verifyOriginal() throws {
                    let bytes = try Data(contentsOf: local)
                    #expect(bytes == originalBytes)
                }
                var delays = [TimeInterval](), now: TimeInterval = 0
                var release: (() -> Void)?
                var presented: SharingSession?
                let prepare: SharingCoordinator.Preparation = { urls, _ in
                    #expect(urls == selection)
                    return PreparedSharingItems(urls: preparedURLs, folder: staged)
                }
                let confirm: @MainActor ([URL], SharingCoordinator.Mode) async -> Bool = { urls, requested in
                    urls == selection && requested == mode
                }
                let cleanup: (PreparedSharingItems, TimeInterval) -> Void = { items, delay in
                    #expect(items.urls == preparedURLs)
                    delays.append(delay)
                    let deadline = now + delay
                    release = { if now >= deadline { items.cleanup() } }
                }
                let owner: SharingCoordinator
                if terminal == "custom" {
                    owner = SharingCoordinator(
                        prepare: prepare, presenter: { presented = $0 },
                        successfulShareRetention: 23, confirm: confirm, generation: { _ in 0 }, cleanup: cleanup)
                } else {
                    // Omit the argument so this observes the coordinator's actual default.
                    owner = SharingCoordinator(
                        prepare: prepare, presenter: { presented = $0 },
                        confirm: confirm, generation: { _ in 0 }, cleanup: cleanup)
                }
                defer { owner.cancelAll() }
                let session = try #require(owner.share(selection, mode: mode, from: anchor))
                try #require(await poll(timeout: 3) { presented === session })
                try #require(session.prepared?.urls == preparedURLs)
                try verifyOriginal()
                #expect(delays.isEmpty && scratch.read("stage/file") == "pending consumer")
                // Inert delegate arguments only. Never present a picker, look up a service or dispatch it.
                let service = NSSharingService(
                    title: "Fixture", image: NSImage(size: NSSize(width: 1, height: 1)),
                    alternateImage: nil
                ) { Issue.record("Unexpected sharing dispatch") }
                if mode == .picker {
                    let picker = NSSharingServicePicker(items: preparedURLs)
                    if terminal == "pickerCancelled" {
                        session.sharingServicePicker(picker, didChoose: nil)
                        try #require(session.finished && owner.sessions.isEmpty && delays == [0])
                    } else {
                        try #require(session.sharingServicePicker(picker, delegateFor: service) === session)
                        session.sharingServicePicker(picker, didChoose: service)
                        #expect(!session.finished && owner.sessions[session.id] === session)
                        #expect(session.prepared?.urls == preparedURLs && delays.isEmpty)
                        #expect(scratch.read("stage/file") == "pending consumer")
                    }
                }
                switch terminal {
                case "default", "custom": session.sharingService(service, didShareItems: preparedURLs)
                case "cancel": owner.cancelAll()
                case "pickerCancelled": break
                default: session.sharingService(service, didFailToShareItems: preparedURLs, error: CocoaError(.userCancelled))
                }
                let retention: TimeInterval = terminal == "default" ? 600 : (terminal == "custom" ? 23 : 0)
                try #require(session.finished && owner.sessions.isEmpty && session.prepared == nil)
                #expect(delays == [retention])
                session.finish()
                #expect(delays == [retention])
                try verifyOriginal()
                let advance = try #require(release)
                if retention > 0 {
                    now = retention - 1
                    advance()
                    try verifyOriginal()
                    #expect(scratch.read("stage/file") == "pending consumer")
                }
                now = retention
                advance()
                try #require(await poll(timeout: 3) { !FileManager.default.fileExists(atPath: staged.path) })
                try verifyOriginal()
            }
        }
    }
}
#endif

#if M11_ISOLATED
import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import ServiceManagement
import Testing

@testable import Porpoise
@testable import PorpoiseFileSystem

/// Replace the system effects, keeping AppDelegate's actual startup, reopen, session and service decisions.
@MainActor @Suite(.serialized, .isolatedSettings)
struct DesktopLifecycleAcceptanceTests {
    @Test func loginDefersAndRestoresSessionOnce() throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        let folders = try ["one", "two"].map { try scratch.folder($0) }
        let session = SessionState(windows: [WindowLayout(tabs: folders.map { TabLayout(primary: PaneLayout(url: $0)) })])
        let store = Settings.store
        #expect(!Settings.shared.desktopModeEnabled)
        for enabled in [false, true] {
            for recovering in [false, true] {
                store.set(session.stored, forKey: SessionState.key)
                store.set(recovering, forKey: AppDelegate.restoringKey)
                let before = try #require(store.object(forKey: SessionState.key) as? [Data])
                Settings.shared.homeURL = scratch.url
                Settings.shared.startup = .lastSession
                Settings.shared.desktopModeEnabled = enabled
                var effects = [String](), layouts = [WindowLayout]()
                let app = AppDelegate(
                    startupEffects: .init(
                        terminate: { effects.append("quit") }, startDesktop: { effects.append("desktop") },
                        interactive: { effects.append("services") }, activate: { effects.append("activate") },
                        showLayout: { layouts.append($0) }))
                app.routeStartup(login: true, arguments: [])
                app.saveSession()
                #expect(effects == (enabled ? ["desktop"] : ["quit"]))
                #expect(app.desktopOnlyLaunch && app.windows.isEmpty && !app.interactiveServicesStarted && layouts.isEmpty)
                #expect(store.object(forKey: SessionState.key) as? [Data] == before)
                #expect(store.bool(forKey: AppDelegate.restoringKey) == recovering)
                guard enabled && !recovering else { continue }
                #expect(app.reopenDeferredSession())
                #expect(!app.desktopOnlyLaunch && app.interactiveServicesStarted)
                #expect(layouts.count == 1 && layouts.first?.tabs.map { $0.primary.url.path } == folders.map(\.path))
                #expect(effects.filter { $0 == "services" }.count == 1 && effects.contains("activate"))
                let after = effects
                #expect(!app.reopenDeferredSession())
                #expect(effects == after && layouts.count == 1)
            }
        }
        // A regular launch cannot be mistaken for login-only mode.
        var normal = [WindowLayout](), services = 0
        store.removeObject(forKey: AppDelegate.restoringKey)
        let app = AppDelegate(
            startupEffects: .init(
                terminate: { Issue.record("Unexpected termination") }, startDesktop: {},
                interactive: { services += 1 }, activate: {}, showLayout: { normal.append($0) }))
        app.routeStartup(login: false, arguments: [])
        #expect(!app.desktopOnlyLaunch && normal.count == 1 && services == 1)
    }

    @Test func independentRegistrationAndApproval() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        Settings.shared.desktopShowMenuBarIcon = false
        let desktop = DesktopModeController(
            environment: { .ready }, systemSettings: { nil }, observesSystemChanges: false,
            openSettings: { Issue.record("Unexpected system handoff") }, preferencesDirectory: scratch.url,
            makeWindow: {
                DesktopWindowController(
                    location: scratch.url, screenNotifications: NotificationCenter(),
                    displays: { [DesktopDisplay(id: 11, frame: NSRect(x: 0, y: 0, width: 720, height: 480))] },
                    volumes: { [] }, revealDesktop: {}, loadListing: { _ in }, presentSurface: { _ in })
            })
        desktop.start()
        defer { desktop.stop() }
        var status = SMAppService.Status.notRegistered, registers = 0, removals = 0, settings = 0
        let item = DesktopLoginItem(
            available: { true }, status: { status },
            register: {
                registers += 1
                status = .requiresApproval
            },
            unregister: {
                removals += 1
                status = .notRegistered
            }, openSettings: { settings += 1 })
        #expect(!item.isRegistered && !Settings.shared.desktopModeEnabled)
        desktop.setEnabled(true)
        let active = try #require(desktop.windowController?.desktopWindows[11])
        #expect(registers == 0 && !item.isRegistered)
        await item.setEnabled(true)
        #expect(item.isRegistered && registers == 1 && !item.isChanging)
        #expect(item.statusLine.0 == false && item.statusLine.1.contains("Allow Porpoise"))
        item.showSystemSettings()
        status = .enabled
        await item.setEnabled(true)
        #expect(registers == 1 && settings == 1 && item.statusLine.0 == true)
        await item.setEnabled(false)
        #expect(!item.isRegistered && removals == 1 && Settings.shared.desktopModeEnabled)
        #expect(desktop.isEnabled && desktop.windowController?.desktopWindows[11] === active)
        status = .enabled
        desktop.setEnabled(false)
        #expect(!desktop.isEnabled)
        #expect(item.isRegistered && removals == 1)
        await item.setEnabled(false)
        #expect(!item.isRegistered && removals == 2 && !Settings.shared.desktopModeEnabled)
    }

    @Test func displayChangesReconnectAndTearDown() throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        let url = try scratch.file("item", "content")
        let item = FileItem(url: url, name: "item", isDirectory: false)
        let a = DesktopDisplay(id: 11, frame: NSRect(x: 0, y: 0, width: 720, height: 480))
        let b = DesktopDisplay(id: 22, frame: NSRect(x: -900, y: 0, width: 900, height: 660))
        let wider = DesktopDisplay(id: 11, frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        let center = NotificationCenter()
        var screens = [a, b], presentations = 0
        Settings.shared.desktopShowMenuBarIcon = false
        let controller = DesktopWindowController(
            location: scratch.url, screenNotifications: center, displays: { screens },
            volumes: { [] }, revealDesktop: {},
            loadListing: { $0.leadingItems = [item] }, presentSurface: { _ in presentations += 1 })
        defer { controller.close() }
        func refresh(_ next: [DesktopDisplay]) {
            screens = next
            center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        controller.start()
        let first = try #require(controller.desktopWindows[11])
        let removed = try #require(controller.desktopWindows[22])
        let left = try #require(first.collectionView)
        let right = try #require(removed.collectionView)
        #expect(presentations == 2 && left.scope != right.scope)
        #expect(first.window?.isVisible == false && removed.window?.isVisible == false)
        #expect(first.window?.frame == a.frame && removed.window?.frame == b.frame)
        #expect(left.itemKeys == [url.absoluteString] && right.itemKeys == [url.absoluteString])
        left.onRearrange?([url.absoluteString: 1])
        right.onRearrange?([url.absoluteString: 3])
        right.onFreeRearrange?([url.absoluteString: CGPoint(x: 17, y: 29)])
        #expect(left.preferred == [0: 1] && right.preferred == [0: 3])
        refresh([wider])
        #expect(controller.desktopWindows.count == 1 && controller.desktopWindows[11] === first)
        #expect(first.window?.frame == wider.frame && removed.collectionView == nil)
        #expect(left.preferred == [0: 1] && presentations == 2)
        refresh([b, wider])
        let returned = try #require(controller.desktopWindows[22])
        #expect(returned !== removed && returned.collectionView.scope == right.scope && presentations == 3)
        #expect(returned.collectionView.preferred == [0: 3] && left.preferred == [0: 1])
        #expect(returned.collectionView.freeOrigins[url.absoluteString] == CGPoint(x: 17, y: 29))
        let saved = DesktopGridPreferences.load(from: Settings.store)
        #expect(saved.positions[left.scope] == [url.absoluteString: 1] && saved.positions[right.scope] == [url.absoluteString: 3])
        controller.setDesktopPlacementEnabled(false)
        refresh([a])
        #expect(controller.desktopWindows.isEmpty && first.collectionView == nil && returned.collectionView == nil)
        #expect(presentations == 3)
        controller.setDesktopPlacementEnabled(true)
        let restarted = try #require(controller.desktopWindows[11])
        #expect(restarted !== first && restarted.collectionView.preferred == [0: 1] && presentations == 4)
        controller.close()
        refresh([a, b])
        #expect(controller.model == nil && controller.desktopWindows.isEmpty && presentations == 4)
    }

    @Test func recoveryDialogExplainsExactChoices() {
        _ = NSApplication.shared
        for key in DesktopSystemSettings.hiddenKeys + ["CreateDesktop"] {
            for restoring in [false, true] {
                let alert = DesktopModeController.recoveryAlert(
                    key: key, original: nil, current: false, restoring: restoring)
                #expect(alert.buttons.map { $0.title } == ["Cancel", "Keep Current", "Restore Previous"])
                #expect(alert.buttons.first?.keyEquivalent == "\u{1b}")
                #expect(alert.buttons.last?.hasDestructiveAction == true)
                let detail = alert.informativeText
                #expect(detail.contains("Previous — Use macOS default"))
                #expect(detail.contains(key == "CreateDesktop" ? "Current — Hidden" : "Current — Shown"))
                #expect(detail.contains("restart Finder") == (key == "CreateDesktop"))
                #expect(detail.contains("Restoring your settings") == restoring)
                #expect(!alert.window.isVisible)
            }
        }
    }

    @Test func pendingRestoreHasVisibleRetryWithoutTakeover() throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        var journal = [String: Any]()
        var domain = ["CreateDesktop": true, "StandardHideDesktopIcons": false]
        let original = domain
        var deny = false, writes = 0, starts = 0, presentations = 0, windows = 0
        var guardRunning = false
        let recovery = DesktopRecoveryController(
            preferences: DesktopPreferences(
                read: { _, key in domain[key] },
                write: { _, key, value in
                    writes += 1
                    if !deny { domain[key] = value as? Bool }
                },
                synchronize: { true }, relaunchFinder: {}),
            store: DesktopRecoveryStore(
                read: { journal[$0] }, write: { journal[$0] = $1 },
                synchronize: { true }, refresh: { true }, acquire: { true }, release: {}),
            owner: 120,
            startGuard: { _, _ in
                starts += 1; guardRunning = true; return true
            },
            stopGuard: { guardRunning = false },
            startWatch: { _, _ in
                starts += 1; return true
            }, stopWatch: {},
            guardHealthy: { guardRunning },
            setActive: { if $0 { presentations += 1 } })
        recovery.setEnabled(true)
        try #require(recovery.isActive && starts == 2 && presentations == 1 && domain != original)
        deny = true
        recovery.setEnabled(false)
        try #require(!recovery.isActive && recovery.hasPendingRecovery)
        let failed = domain
        let mode = DesktopModeController(
            environment: { .ready }, systemSettings: { nil }, observesSystemChanges: false,
            openSettings: { Issue.record("Unexpected system handoff") }, preferencesDirectory: scratch.url,
            makeWindow: {
                windows += 1
                return DesktopWindowController(
                    location: scratch.url, screenNotifications: NotificationCenter(), displays: { [] },
                    volumes: { [] }, revealDesktop: {}, loadListing: { _ in }, presentSurface: { _ in })
            }, recovery: recovery)
        Settings.shared.desktopShowMenuBarIcon = false
        Settings.shared.desktopModeEnabled = false
        // Use the real settings row in isolation. The other rows query Accessibility.
        let form = FormBuilder()
        SettingsPages.desktopRecovery(form, controller: mode)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func visibleText() -> String {
            descendants(form.stack).compactMap { $0 as? NSTextField }
                .filter { !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 }
                .map { $0.stringValue.lowercased() }.joined(separator: " ")
        }
        for retrySucceeds in [false, true] {
            deny = !retrySucceeds
            #expect(mode.statusLine.0 == false && visibleText().contains("recover"))
            #expect(visibleText().contains(mode.statusLine.1.lowercased()))
            let retry = try #require(
                descendants(form.stack).compactMap { $0 as? NSButton }.first {
                    $0.title.lowercased().contains("retry") && !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 && $0.isEnabled
                })
            let before = writes
            try #require(retry.sendAction(retry.action, to: retry.target))
            #expect(writes > before && starts == 2 && presentations == 1 && windows == 0)
            #expect(!mode.isEnabled && !Settings.shared.desktopModeEnabled && !recovery.isActive)
            #expect(recovery.hasPendingRecovery == !retrySucceeds)
            #expect(domain == (retrySucceeds ? original : failed))
        }
        #expect(journal[DesktopSystemSettings.savedKey] == nil)
        #expect(visibleText().contains(mode.statusLine.1.lowercased()) && visibleText().contains("off"))
        let oldRetry = descendants(form.stack).compactMap { $0 as? NSButton }.contains {
            $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor && $0.title.lowercased().contains("retry")
        }
        #expect(!oldRetry)
    }

    @Test func failedRearmShowsUnprotectedRecoveryAndRetry() throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        Settings.shared.desktopShowMenuBarIcon = false
        Settings.shared.desktopModeEnabled = false
        for failure in ["launch", "readiness"] {
            var journal = [String: Any]()
            let original = ["CreateDesktop": true, "StandardHideDesktopIcons": false]
            var domain = original
            var deny = false, alive = false, starts = 0, waits = 0, presentations = 0
            var activation: UUID?
            var exits: [@MainActor () -> Void] = []
            var retries: [@MainActor () -> Void] = []
            let monitor = DesktopSettingsGuard.Monitor(
                launch: { id, exited in
                    starts += 1
                    if starts == 1 { activation = id }
                    #expect(activation == id)
                    guard starts == 1 || failure != "launch" else { return false }
                    alive = true
                    exits.append(exited)
                    return true
                },
                waitForReady: { timeout in
                    #expect(timeout > 0 && timeout <= 10)
                    waits += 1
                    return starts == 1 ? activation : nil
                }, stopChild: { alive = false }, running: { alive })
            let recovery = DesktopRecoveryController(
                preferences: DesktopPreferences(
                    read: { _, key in domain[key] },
                    write: { _, key, value in if !deny { domain[key] = value as? Bool } },
                    synchronize: { true }, relaunchFinder: {}),
                store: DesktopRecoveryStore(
                    read: { journal[$0] }, write: { journal[$0] = $1 },
                    synchronize: { true }, refresh: { true }, acquire: { true }, release: {}),
                owner: 120, startGuard: { id, lost in monitor.start(id, lost: lost) },
                stopGuard: { monitor.stop() }, startWatch: { _, _ in true }, stopWatch: {},
                guardHealthy: { monitor.healthy },
                scheduleRetry: { retries.append($0) },
                setActive: { if $0 { presentations += 1 } })
            recovery.setEnabled(true)
            try #require(monitor.healthy && recovery.isActive && recovery.isProtected && domain != original)
            let failed = domain
            deny = true
            alive = false
            let exited = try #require(exits.first)
            // OS termination can precede delivery of the queued exit event.
            // A successful handshake alone cannot establish current health.
            #expect(!monitor.healthy)
            #expect(!recovery.isProtected)
            #expect(starts == 1 && retries.isEmpty && domain == failed)
            exited()
            try #require(starts >= 2 && !monitor.healthy && !alive)
            #expect(failure == "launch" ? waits == 1 : waits >= 2)
            try #require(!recovery.isActive && !recovery.isProtected && recovery.hasPendingRecovery)
            #expect(retries.count == 1 && domain == failed && journal[DesktopSystemSettings.savedKey] != nil)
            let mode = DesktopModeController(
                environment: { .ready }, systemSettings: { nil }, observesSystemChanges: false,
                openSettings: { Issue.record("Unexpected system handoff") }, preferencesDirectory: scratch.url,
                makeWindow: {
                    Issue.record("Unexpected desktop window")
                    return DesktopWindowController(
                        location: scratch.url, screenNotifications: NotificationCenter(), displays: { [] },
                        volumes: { [] }, revealDesktop: {}, loadListing: { _ in }, presentSurface: { _ in })
                }, recovery: recovery)
            let form = FormBuilder()
            SettingsPages.desktopRecovery(form, controller: mode)
            func visible(_ view: NSView) -> [NSView] {
                guard !view.isHiddenOrHasHiddenAncestor && view.alphaValue > 0 else { return [] }
                return [view] + view.subviews.flatMap(visible)
            }
            func text() -> String {
                visible(form.stack).compactMap { ($0 as? NSTextField)?.stringValue.lowercased() }.joined(separator: " ")
            }
            let message = mode.statusLine.1.lowercased()
            #expect(mode.statusLine.0 == false && message.contains("unprotected") && message.contains("recover"))
            #expect(text().contains(message))
            let retry = try #require(
                visible(form.stack).compactMap { $0 as? NSButton }.first {
                    $0.isEnabled && $0.title.lowercased().contains("retry")
                })
            deny = false
            try #require(retry.sendAction(retry.action, to: retry.target))
            #expect(!recovery.hasPendingRecovery && !recovery.isProtected && !monitor.healthy)
            #expect(!text().contains("unprotected") && text().contains("off"))
            let retired = retries
            retries.removeAll()
            let attempts = starts
            retired.forEach { $0() }
            exited()
            #expect(starts == attempts && retries.isEmpty && presentations == 1 && !recovery.isActive)
            #expect(domain == original && journal[DesktopSystemSettings.savedKey] == nil)
            #expect(!Settings.shared.desktopModeEnabled)
        }
    }

    @Test func requestedSuiteFailureCannotReachStandardPreferences() {
        let local = MemoryDefaults(), ordinary = MemoryDefaults()
        var attempts = [String](), fallbacks = 0
        func open(_ name: String) -> UserDefaults? {
            attempts.append(name)
            return name == "isolated" ? local : nil
        }
        func standard() -> UserDefaults {
            fallbacks += 1
            return ordinary
        }
        #expect(Settings.isTesting)
        #expect(Settings.resolveStore(requestedSuite: "missing", openSuite: open, standard: standard) == nil)
        #expect(attempts == ["missing"] && fallbacks == 0)
        #expect(Settings.resolveStore(requestedSuite: "", openSuite: open, standard: standard) == nil)
        #expect(attempts == ["missing"] && fallbacks == 0)
        #expect(Settings.resolveStore(requestedSuite: "isolated", openSuite: open, standard: standard) === local)
        #expect(attempts == ["missing", "isolated"] && fallbacks == 0)
        #expect(Settings.resolveStore(requestedSuite: nil, openSuite: open, standard: standard) === ordinary)
        #expect(fallbacks == 1)
        attempts.removeAll()
        fallbacks = 0
        // The child's empty argument represents the ordinary store only if the
        // parent never requested a test suite. An explicit request cannot vanish.
        func sentinel(_ argument: String, requested: String?) -> UserDefaults? {
            DesktopSettingsGuard.sentinelStore(
                suite: argument, requestedSuite: requested, openSuite: open, standard: standard)
        }
        #expect(sentinel("missing", requested: "missing") == nil)
        #expect(sentinel("", requested: "missing") == nil)
        #expect(sentinel("", requested: "") == nil)
        #expect(sentinel("isolated", requested: "missing") == nil)
        #expect(attempts == ["missing"] && fallbacks == 0)
        #expect(sentinel("isolated", requested: nil) == nil)
        #expect(sentinel("missing", requested: nil) == nil)
        #expect(attempts == ["missing"] && fallbacks == 0)
        #expect(sentinel("isolated", requested: "isolated") === local)
        #expect(attempts == ["missing", "isolated"] && fallbacks == 0)
        #expect(sentinel("", requested: nil) === ordinary)
        #expect(fallbacks == 1)
    }

    @Test func sentinelArmsBeforeAcknowledging() {
        for failure in ["registration", "parent", "send", "none"] {
            var events = [String]()
            let id = UUID()
            let ready = DesktopSettingsGuard.armSentinel(
                activation: id,
                install: {
                    events.append("registered")
                    return failure != "registration"
                },
                parentAlive: {
                    events.append("alive")
                    return failure != "parent"
                },
                acknowledge: { actual in
                    #expect(actual == id)
                    events.append("sent")
                    return failure != "send"
                })
            #expect(ready == (failure == "none"))
            let count = failure == "registration" ? 1 : failure == "parent" ? 2 : 3
            #expect(events == Array(["registered", "alive", "sent"].prefix(count)))
        }
    }

    @Test func guardRequiresMatchingReadyAndTracksLoss() {
        for failure in ["launch", "early", "timeout", "wrong", "during", "cancel", "none"] {
            var exit: (@MainActor () -> Void)?
            var losses = 0, stops = 0, waits = 0
            let activation = UUID()
            weak var owner: DesktopSettingsGuard.Monitor?
            let monitor = DesktopSettingsGuard.Monitor(
                launch: { id, ended in
                    #expect(id == activation)
                    exit = ended
                    if failure == "early" { ended() }
                    return failure != "launch"
                },
                waitForReady: { timeout in
                    waits += 1
                    #expect(timeout.isFinite && timeout > 0 && timeout <= 10)
                    if failure == "cancel" { owner?.stop() }
                    if failure == "during" { exit?() }
                    if failure == "timeout" { return nil }
                    return failure == "wrong" ? UUID() : activation
                }, stopChild: { stops += 1 }, running: { failure != "launch" })
            owner = monitor
            let active = monitor.start(activation) { losses += 1 }
            #expect(active == (failure == "none"))
            if failure == "launch" { #expect(waits == 0) }
            if failure == "none" {
                #expect(waits == 1 && stops == 0 && losses == 0)
                exit?()
                #expect(losses == 1)
            }
            if ["timeout", "wrong", "cancel"].contains(failure) { #expect(stops == 1) }
            let previous = losses
            monitor.stop()
            monitor.stop()
            exit?()
            #expect(losses == previous && stops <= 1)
        }
    }

    @Test func exitedGuardCanRearmSameActivation() throws {
        let activation = UUID()
        var exits: [@MainActor () -> Void] = []
        var alive = false, dieWhileWaiting = false
        var waits = 0, losses = 0, stops = 0
        let monitor = DesktopSettingsGuard.Monitor(
            launch: { id, ended in
                #expect(id == activation && !alive)
                alive = true
                exits.append(ended)
                return true
            },
            waitForReady: { timeout in
                #expect(timeout.isFinite && timeout > 0 && timeout <= 10)
                waits += 1
                if dieWhileWaiting { alive = false }
                return activation
            },
            stopChild: {
                stops += 1
                alive = false
            }, running: { alive })
        func start() -> Bool { monitor.start(activation) { losses += 1 } }
        try #require(start() && monitor.healthy && exits.count == 1)
        // The child's exit can precede delivery of its termination callback.
        alive = false
        #expect(!monitor.healthy)
        exits[0]()
        try #require(losses == 1 && !monitor.healthy)
        try #require(start() && monitor.healthy && exits.count == 2 && waits == 2)
        exits[0]()
        #expect(monitor.healthy && alive && losses == 1)
        alive = false
        exits[1]()
        exits[1]()
        #expect(!monitor.healthy && losses == 2)

        // Even a matching acknowledgment cannot stand in for liveness.
        dieWhileWaiting = true
        try #require(!start() && !monitor.healthy && exits.count == 3)
        dieWhileWaiting = false
        let prior = losses
        try #require(start() && monitor.healthy && exits.count == 4 && waits == 4)
        for exit in exits.prefix(3) { exit() }
        #expect(monitor.healthy && alive && losses == prior)
        let beforeStop = stops
        monitor.stop()
        monitor.stop()
        for exit in exits { exit() }
        #expect(!monitor.healthy && !alive && losses == prior && stops == beforeStop + 1)
    }

    @Test func streamLossDuringSetupRejectsReadiness() {
        for phase in ["create", "start"] {
            var releases = 0, losses = 0, starts = 0, changes = 0
            var lost: (@MainActor () -> Void)?
            var send: (@MainActor () -> Void)?
            let watch = FolderWatcher.Startup(
                create: { changed, failure in
                    send = changed
                    lost = failure
                    if phase == "create" { failure() }
                    return true
                },
                startStream: {
                    starts += 1
                    if phase == "start" { lost?() }
                    return true
                }, releaseStream: { releases += 1 })
            let ready = watch.start({ changes += 1 }, { losses += 1 })
            #expect(!ready && releases == 1)
            #expect(starts == (phase == "create" ? 0 : 1))
            let initial = losses
            send?()
            lost?()
            watch.stop()
            watch.stop()
            #expect(changes == 0 && losses == initial && losses <= 1 && releases == 1)
        }
    }

    @Test func streamRequiresSuccessfulStartAndIgnoresRetiredCallbacks() {
        var created = false, started = false, releases = 0, starts = 0, changes = 0, losses = 0
        var send: (@MainActor () -> Void)?, lose: (@MainActor () -> Void)?
        let watch = FolderWatcher.Startup(
            create: { changed, lost in
                send = changed
                lose = lost
                return created
            },
            startStream: {
                starts += 1
                return started
            }, releaseStream: { releases += 1 })
        func start() -> Bool { watch.start({ changes += 1 }, { losses += 1 }) }
        #expect(!start() && starts == 0 && releases == 0)
        created = true
        #expect(!start() && starts == 1 && releases == 1)
        send?()
        lose?()
        #expect(changes == 0 && losses == 0)
        started = true
        #expect(start() && starts == 2)
        let staleChange = send, staleLoss = lose
        send?()
        #expect(changes == 1 && losses == 0)
        watch.stop()
        watch.stop()
        #expect(releases == 2 && start())
        staleChange?()
        staleLoss?()
        #expect(changes == 1 && losses == 0)
        send?()
        lose?()
        lose?()
        #expect(changes == 2 && losses == 1)
        watch.stop()
        #expect(releases == 3)
    }
}
#endif

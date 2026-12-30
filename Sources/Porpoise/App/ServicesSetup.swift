import AppKit
import PorpoiseServices

extension AppDelegate {
    #if DEBUG
    @MainActor private static var effects:
        (drive: () -> CloudBackend, dropbox: () -> CloudBackend, oneDrive: () -> CloudBackend, box: () -> CloudBackend, other: (String) -> Void)?
    @MainActor static func withIsolatedLaunchEffects(
        drive: @escaping () -> CloudBackend, dropbox: @escaping () -> CloudBackend, oneDrive: @escaping () -> CloudBackend,
        box: @escaping () -> CloudBackend, nonCloud: @escaping (String) -> Void, _ body: () -> Void
    ) {
        let old = effects
        defer { effects = old }
        effects = (drive, dropbox, oneDrive, box, nonCloud)
        body()
    }
    #endif
    @MainActor static func productionCloudBackend(
        catalog: @escaping () -> [CloudProviderDescriptor],
        make: @escaping (CloudProvider) -> CloudBackend
    ) -> CompositeCloudBackend {
        var cache = [CloudProvider: CloudBackend]()
        return CompositeCloudBackend(production: {
            var active = [CloudProvider: CloudBackend]()
            for descriptor in catalog() {
                let key = descriptor.provider
                active[key] = descriptor.ifReleased {
                    if let existing = cache[key] { return existing }
                    let backend = make(key)
                    cache[key] = backend
                    return backend
                }
            }
            return active
        })
    }
    @MainActor private func launchEffect(_ name: String, _ action: () -> Void) {
        #if DEBUG
        if let effects = Self.effects { effects.other(name); return }
        #endif
        action()
    }

    /// Gives the services what only the app can do (dialogs, opening files), before anything uses them.
    @MainActor func connectServices() {
        // Subscribe before constructing service owners that can start file operations.
        launchEffect("events") {
            _ = WorkspaceServiceEvents.shared
        }
        launchEffect("metrics") {
            if !Settings.isTesting { MetricKitDiagnostics.shared.start() }
        }
        launchEffect("readers") {
            DocumentReaders.install()
        }
        let startup = SearchIndex.Startup.current
        switch startup {
        case .inert: break
        case .fixtures:
            launchEffect("fixtureIndex") { SearchIndex.shared.startFixtureIndex() }
        case .application:
            launchEffect("applicationIndex") { SearchIndex.shared.startApplicationIndex() }
            launchEffect("privacyObserver") {
                NotificationCenter.default.addObserver(forName: PrivacyAccess.statusChanged, object: nil, queue: .main) { _ in
                    SearchIndex.shared.mountsChanged()
                }
            }
        }
        launchEffect("login") {
            RemoteFS.askLogin = FTPLoginPrompt.ask
            RemoteFS.confirmHostKeyChange = HostKeyChangePrompt.ask
        }
        // Shared ssh connections that a sleep or a network change left dead are dropped, so the next command reconnects.
        launchEffect("monitor") {
            ConnectionMonitor.shared.start()
        }
        launchEffect("files") {
            FileOperationsController.shared.ui = FileOperationsDialogs()
            FileOperationsController.shared.clipboard = SystemClipboard()
            RemoteOpener.openFile = { url in MainActorDelivery.deliver { NSWorkspace.shared.open(url) } }
        }
        CloudEditing.shared.openFile = { RemoteOpener.openFile($0) }
        // Something to decide (a conflict, a save refused): a calm line in the front window with the way to Activity.
        CloudEditing.shared.post = { [weak self] text, attention in
            MainActorDelivery.deliver { [weak self] in
                guard let self else { StatusCenter.post(text); return }
                self.postEditingMessage(text, attention: attention)
            }
        }
        launchEffect("editing") {
            NotificationCenter.default.addObserver(forName: CloudEditing.changed, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { EditDecisionMessage.closeIfDecided() }
            }
        }
        CloudEditing.shared.restoresAtLaunch = true
        // Test instances can show made-up cloud accounts (no network, no browser).
        if Settings.isTesting, TestEnvironment.cloudDemo.isSet {
            CloudAccounts.shared.backend = DemoCloudBackend()
        } else {
            if !CloudProvider.dropbox.descriptor.canConnectInProduction {
                DropboxAccountStore.noteMissingRegistration()
            }
            if !CloudProvider.oneDrive.descriptor.canConnectInProduction {
                OneDriveAccountStore.noteMissingRegistration()
            }
            if !CloudProvider.box.descriptor.canConnectInProduction {
                BoxAccountStore.noteMissingRegistration()
            }
            CloudAccounts.shared.backend = Self.productionCloudBackend(catalog: { CloudProviderDescriptor.catalog }) { provider in
                switch provider {
                case .googleDrive:
                    #if DEBUG
                    if let effects = Self.effects { return effects.drive() }
                    #endif
                    return DriveCloudBackend(store: .shared)
                case .dropbox:
                    #if DEBUG
                    if let effects = Self.effects { return effects.dropbox() }
                    #endif
                    return DropboxCloudBackend(store: .shared)
                case .oneDrive:
                    #if DEBUG
                    if let effects = Self.effects { return effects.oneDrive() }
                    #endif
                    return OneDriveCloudBackend(store: .shared)
                case .box:
                    #if DEBUG
                    if let effects = Self.effects { return effects.box() }
                    #endif
                    return BoxCloudBackend(store: .shared)
                }
            }
        }
        if Settings.isTesting, TestEnvironment.offlineDemo.isSet {
            launchEffect("offlineDemo") { CloudOfflineHub.service = DemoOfflineService() }
        } else {
            launchEffect("offlineService") { CloudOfflineHub.service = CloudOffline.shared }
            launchEffect("offlineRemoval") {
                CloudOffline.shared.removalDenial = { url in
                    guard let entry = CloudEditing.shared.entry(for: url) else { return nil }
                    return "“\(entry.name)” has an open edit session or changes not in \(entry.provider.title) yet."
                }
            }
            launchEffect("offlineActivation") { CloudOffline.shared.activate() }
        }
        launchEffect("workspace") {
            let nc = NSWorkspace.shared.notificationCenter
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in ConnectionMonitor.shared.systemDidWake() }
            for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
                nc.addObserver(forName: n, object: nil, queue: .main) { notification in
                    PlacesModel.shared.refreshDevices()
                    if startup == .application {
                        // Include both mount URLs when a volume is renamed.
                        let paths = notification.userInfo?.values.compactMap { ($0 as? URL)?.path } ?? []
                        SearchIndex.shared.mountsChanged(paths: paths)
                    }
                }
            }
        }
        launchEffect("devices") {
            // Phones are polled while Porpoise is in front only.
            PlacesModel.shared.isActive = NSApp.isActive
            for (n, active) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
                NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in PlacesModel.shared.isActive = active }
            }
        }
        launchEffect("activation") {
            // Cloud accounts look for changes every little while in front only; back in front, changes made meanwhile in
            // the browser or on another device show without a reload.
            for (n, active) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
                NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in CloudAccounts.shared.backend?.setActive(active) }
            }
        }
        launchEffect("appearance") {
            // Increase Contrast and the like change how the theme draws: redraw everything at once.
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    Theme.lookChanged()
                    for w in NSApp.windows { w.contentView?.redrawAll() }
                }
            }
        }
    }

    @MainActor private func postEditingMessage(_ text: String, attention: Bool) {
        guard attention, let w = windows.first(where: { $0.window?.isKeyWindow == true }) ?? windows.first else {
            return StatusCenter.post(text)
        }
        let bar = w.view.messageBar
        bar.show(text, error: false, action: "Review Transfers…") { [weak bar] in
            bar?.dismiss()
            ActivityWindowController.shared.show()
        }
        w.view.needsLayout = true
        EditDecisionMessage.shown(on: w.view.messageBar)
    }

}

/// The message bar line about an edit waiting for a decision (a conflict, a copy to save): it goes by itself once the
/// decision is made in Activity, instead of pointing there for nothing.
@MainActor enum EditDecisionMessage {
    private static weak var bar: MessageBar?
    private static var text = ""

    /// Whether an edit waits for a decision now.
    static var isWaiting: Bool { CloudEditing.shared.entries.contains { $0.mark == .conflict } }

    /// `bar` shows a line just posted: remembered if it is about a decision waiting.
    static func shown(on bar: MessageBar) {
        guard isWaiting else { return }
        self.bar = bar
        text = bar.text
    }

    static func closeIfDecided() {
        guard let bar, !bar.isHidden, bar.text == text, !isWaiting else { return }
        bar.dismiss()
        self.bar = nil
    }
}

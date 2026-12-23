import AppKit
import PorpoiseCore
import PorpoiseServices
import QuartzCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let shared = AppDelegate()
    private let desktopModeOverride: DesktopModeController?
    @MainActor private var desktopMode: DesktopModeController {
        if let desktopModeOverride { return desktopModeOverride }
        return .shared
    }
    private(set) var windows: [MainWindowController] = []
    private var sessionSave: DispatchWorkItem?
    /// The last session wasn't reopened, because reopening it was what went wrong last time.
    private var skippedRestore = false
    private var settingsWindow: SettingsWindowController?
    private var lookObservation: NSKeyValueObservation?
    private var drewInitialWindow = false
    private let ordinaryWindows = NSHashTable<NSWindow>.weakObjects()
    /// Ordinary windows seen on screen since they were last asked for: only these can have been put away.
    private let shownOrdinaryWindows = NSHashTable<NSWindow>.weakObjects()
    private var desktopWindowObservations: [NSObjectProtocol] = []
    private let activationPolicy: () -> NSApplication.ActivationPolicy
    private let setActivationPolicy: (NSApplication.ActivationPolicy) -> Bool
    private(set) var desktopOnlyLaunch = false
    private(set) var interactiveServicesStarted = false
    /// Set while a session is being reopened: still set at the next launch, reopening it crashed or hung, and that launch
    /// opens the home folder instead of trying again.
    static let restoringKey = "session.restoring"
    /// How long after its windows appear a reopened session counts as restored: its folders have listed by then.
    static let restoreSettleTime: TimeInterval = 5

    struct StartupEffects {
        let terminate: () -> Void
        let startDesktop: () -> Void
        let interactive: () -> Void
        let activate: () -> Void
        let showLayout: (WindowLayout) -> Void
        var startDrives: () -> Bool = { false }
    }
    private let startupEffects: StartupEffects?

    init(
        startupEffects: StartupEffects? = nil,
        desktopMode: DesktopModeController? = nil,
        activationPolicy: @escaping () -> NSApplication.ActivationPolicy = { NSApp.activationPolicy() },
        setActivationPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool = { NSApp.setActivationPolicy($0) }
    ) {
        self.startupEffects = startupEffects
        desktopModeOverride = desktopMode
        self.activationPolicy = activationPolicy
        self.setActivationPolicy = setActivationPolicy
        super.init()
    }

    deinit { desktopWindowObservations.forEach(NotificationCenter.default.removeObserver) }

    // MARK: - Launch and quit

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if PORPOISE_TEST_HOOKS
        FocusGuard.install()
        #endif
        // "Show in Finder" requests from other apps, when Porpoise is the default file browser.
        SystemIntegration.installRevealHandlers()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let loginLaunch = DesktopLoginItem.wasLaunchedAtLogin(NSAppleEventManager.shared().currentAppleEvent)
        routeStartup(login: loginLaunch, arguments: Self.folderArguments())
    }

    @MainActor func routeStartup(login loginLaunch: Bool, arguments: [(folder: URL, select: URL?)]) {
        var args = arguments
        desktopOnlyLaunch = loginLaunch && args.isEmpty && windows.isEmpty
        let drivesActive: Bool
        if let startupEffects {
            drivesActive = startupEffects.startDrives()
        } else {
            DriveMenu.shared.start()
            drivesActive = DriveMenu.shared.keepsRunning
        }
        if desktopOnlyLaunch && !Settings.shared.desktopModeEnabled && !drivesActive {
            if let startupEffects { startupEffects.terminate() } else { desktopMode.start(); NSApp.terminate(nil) }
            return
        }
        if startupEffects == nil {
            if desktopOnlyLaunch {
                // Desktop file operations need conflict dialogs and the native clipboard
                // even while indexing, network monitoring and cloud services are deferred.
                _ = WorkspaceServiceEvents.shared
                FileOperationsController.shared.ui = FileOperationsDialogs()
                FileOperationsController.shared.clipboard = SystemClipboard()
            } else {
                prepareBrowser()
            }
            Diagnostics.launched()
            followLook()
            NSApp.mainMenu = buildMainMenu()
            MenuCommandRegistry.shared.start()
            NSApp.registerServicesMenuSendTypes([.fileURL], returnTypes: [])
            VideoPreview.shared.cleanUp()
            // Test hook only in test launches of test and local builds (never in normal use, never in a release).
            #if PORPOISE_TEST_HOOKS
            if Settings.isTesting { DebugBridge.shared.start() }
            #endif
            // Launched by Archive Utility to reveal what it unpacked: macOS doesn't say what (see RevealInference).
            if !desktopOnlyLaunch, args.isEmpty, windows.isEmpty, SystemIntegration.isDefaultBrowser,
                NSAppleEventManager.shared().currentAppleEvent?.eventID == AEEventID(kAEOpenApplication),
                let item = RevealInference.launchItem(folders: RevealInference.folders(shown: savedSessionFolders))
            {
                args = [(item.deletingLastPathComponent(), item)]
            }
        }
        // First launch: the browser window at once, with the welcome as a sheet on it (only when launched plainly).
        let welcome = startupEffects == nil && !desktopOnlyLaunch && args.isEmpty && windows.isEmpty && OnboardingWindowController.shouldShow
        openInitialWindows(args, desktopOnly: desktopOnlyLaunch)
        if let startupEffects {
            startupEffects.startDesktop()
        } else {
            // Generic test hosts must not start watching the real Desktop: a test instance has a desktop only when it is
            // given a folder to stand in for it (PORPOISE_DESKTOP_DIR). The isolated prototype is an attended app.
            if !Settings.isTesting || TestEnvironment.desktopDirectory.isSet || Bundle.main.bundleIdentifier == "app.porpoise.DesktopPrototype" {
                desktopMode.start()
            }
            startDesktopWindowLifecycle(windows: NSApp.windows)
        }
        if welcome { OnboardingWindowController.show(on: windows.first?.window) }
        if !desktopOnlyLaunch { startInteractiveServices() }
    }

    private var browserPrepared = false

    private func prepareBrowser() {
        guard startupEffects == nil, !browserPrepared else { return }
        browserPrepared = true
        MainActor.assumeIsolated { connectServices() }
    }

    private func startInteractiveServices() {
        guard !interactiveServicesStarted else { return }
        interactiveServicesStarted = true
        if let startupEffects { startupEffects.interactive(); return }
        prepareBrowser()
        DispatchQueue.main.async { AppAutomation.shared.start() }
        Updates.shared.start()
        if !Settings.isTesting {
            DispatchQueue.main.async { DriveInstaller.offer() }
        }
        PrivilegedHelper.migrateFromLoginItems()
        // After the windows are up, so the question has something behind it.
        if !Settings.isTesting { DispatchQueue.main.async { [weak self] in self?.offerRecovery() } }
    }

    /// Light or dark as chosen in Settings (as macOS is, by default), and the switch when either changes: what's drawn
    /// follows by itself, layers are given their new colors.
    private func followLook() {
        NSApp.appearance = Theme.appearance
        Theme.dressWindows()
        lookObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { _, _ in
            DispatchQueue.main.async { Theme.lookChanged() }
        }
        // The accent colour (System Settings › Appearance): the native theme's selection, focus and folders follow it.
        NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Theme.lookChanged() }
        }
        NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { n in
            guard n.object == nil || ["appearance", "appearancePreferences"].contains(n.object as? String ?? "") else { return }
            MainActor.assumeIsolated {
                NSApp.appearance = Theme.appearance; Theme.lookChanged()
            }
        }
    }

    func openInitialWindows(_ args: [(folder: URL, select: URL?)], desktopOnly: Bool = false) {
        desktopOnlyLaunch = desktopOnly
        guard !desktopOnly else { return }
        if !args.isEmpty {
            // A file argument opens its folder with the file selected (Dolphin's --select).
            if let startupEffects {
                startupEffects.showLayout(WindowLayout(tabs: args.map { TabLayout(primary: PaneLayout(url: $0.folder)) }))
            } else {
                newWindow(urls: args.map(\.folder))
            }
            if let file = args.first?.select { windows.last?.view.pendingSelect = file }
        } else if !windows.isEmpty {
            // Launched to open folders or reveal files ("Show in Finder" from another app): those windows only.
        } else if Settings.shared.startup == .lastSession, restoreSession() {
            // Restored.
        } else {
            if let startupEffects {
                startupEffects.showLayout(WindowLayout(tabs: [TabLayout(primary: PaneLayout(url: Settings.shared.homeURL))]))
            } else {
                newWindow(at: Settings.shared.homeURL)
            }
            if skippedRestore {
                windows.last?.view.messageBar.show(
                    "Porpoise quit while reopening your last windows, so it opened your home folder instead.", error: false)
            }
        }
        if let startupEffects { startupEffects.activate() } else { NSApp.activate() }
    }

    /// Path arguments: folders open; files open their folder, selected (the first one). Skips "-Key value"
    /// defaults pairs and paths that don't exist.
    private static func folderArguments() -> [(folder: URL, select: URL?)] {
        var out: [(URL, URL?)] = []
        var skipNext = false
        for a in CommandLine.arguments.dropFirst() {
            if skipNext { skipNext = false; continue }
            if a.hasPrefix("-") { skipNext = !a.hasPrefix("--"); continue }
            let path = (a as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let u = URL(fileURLWithPath: path).standardizedFileURL
            out.append(isDir.boolValue ? (u, nil) : (u.deletingLastPathComponent(), u))
        }
        return out
    }

    /// Reopens the windows and tabs of the last session, each one as it was before it is shown (no window first shows
    /// the home folder, or appears elsewhere, before changing); false if there was nothing to restore.
    func restoreSession() -> Bool {
        let store = Settings.store
        if store.bool(forKey: Self.restoringKey) {
            // The last launch didn't get through reopening its session: don't try the same again.
            store.removeObject(forKey: Self.restoringKey)
            skippedRestore = true
            return false
        }
        let (session, missing) = SessionState(stored: store.object(forKey: SessionState.key)).available()
        guard !session.windows.isEmpty else { return false }
        store.set(true, forKey: Self.restoringKey)
        for layout in session.windows {
            if let startupEffects {
                startupEffects.showLayout(layout)
            } else if let wc = MainWindowController(layout: layout) {
                show(add(wc, cascading: layout.frame == nil))
            }
        }
        if let message = SessionState.missingMessage(missing) { windows.last?.view.messageBar.show(message, error: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreSettleTime) { store.removeObject(forKey: Self.restoringKey) }
        return true
    }

    /// The folders of the last session's tabs.
    private var savedSessionFolders: [URL] {
        SessionState(stored: Settings.store.object(forKey: SessionState.key)).windows.flatMap { $0.tabs.map(\.primary.url) }
    }

    func reopenDeferredSession() -> Bool {
        guard desktopOnlyLaunch && !drewInitialWindow else { return false }
        prepareBrowser()
        openInitialWindows([])
        startInteractiveServices()
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Archive Utility revealing what it unpacked arrives as a bare reopen (see RevealInference).
        if revealUnpacked(after: NSAppleEventManager.shared().currentAppleEvent) { return false }
        if reopenDeferredSession() { return false }
        // Minimized windows are brought back by AppKit; a new one only when there is none.
        if windows.isEmpty && (!flag || desktopMode.isEnabled) { newWindow(at: Settings.shared.homeURL) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Dolphin asks before quitting with several tabs open.
        if Settings.shared.confirmCloseTabs, windows.contains(where: { $0.tabs.count > 1 }) {
            let a = NSAlert()
            let tabs = windows.reduce(0) { $0 + $1.tabs.count }
            a.messageText = "Quit Porpoise with \(tabs) tabs open?"
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "Don’t ask again"
            let r = a.runModal()
            if a.suppressionButton?.state == .on { Settings.shared.confirmCloseTabs = false }
            if r != .alertFirstButtonReturn { return .terminateCancel }
        }
        // Quitting ends the Terminal panels' shells too (closing the window asks the same).
        if Settings.shared.confirmCloseTerminal,
            let w = windows.first(where: { $0.showTerminal && $0.terminal.hasRunningProgram })
        {
            let a = NSAlert()
            a.messageText = "Quit Porpoise and stop “\(w.terminal.runningProgramName)”?"
            a.informativeText = "It's still running in the Terminal panel. Quitting ends it."
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        // Copies still running stop where they are and can be resumed next time.
        let running = FileOperationsController.shared.activities.filter { $0.state.isActive || $0.state == .queued }
        if !running.isEmpty {
            let a = NSAlert()
            a.messageText =
                running.count == 1
                ? "A file operation is still running. Quit anyway?" : "\(running.count) file operations are still running. Quit anyway?"
            a.informativeText =
                "Copies and moves stop where they are; Porpoise offers to resume them next time it starts. Deleting is never resumed without asking."
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        if FileDiffWindow.confirmQuitIfNeeded({ [weak self] approved in
            if approved {
                self?.saveSession()
                if self?.finishSharingBeforeQuit({ NSApp.reply(toApplicationShouldTerminate: true) }) == true { return }
            }
            NSApp.reply(toApplicationShouldTerminate: approved)
        }) {
            return .terminateLater
        }
        saveSession()
        if finishSharingBeforeQuit({ NSApp.reply(toApplicationShouldTerminate: true) }) { return .terminateLater }
        return .terminateNow
    }

    @MainActor private func finishSharingBeforeQuit(_ completion: @escaping () -> Void) -> Bool {
        SharingCoordinator.shared.cancelAll()
        return PreparedSharingItems.cleanupBeforeQuit(completion: completion)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // AppKit can ask when a drag-image window disappears after hiding. Hidden or ordered-out browser
        // windows still belong to this session. A selected desktop also keeps setup/retry available while paused.
        !sender.isHidden && windows.isEmpty && !desktopMode.keepsAppRunning && !DriveMenu.shared.keepsRunning
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopDesktopWindowLifecycle()
        desktopMode.stop()
        Diagnostics.quitting()
        FileOperationsController.shared.interruptAll()
        VideoPreview.shared.cleanUp()
        RemoteFS.disconnectAll()
        AndroidTools.stopServerIfOurs()
        saveSession()
        // Quitting while a session reopens isn't a failed restore.
        if !desktopOnlyLaunch || drewInitialWindow { Settings.store.removeObject(forKey: Self.restoringKey) }
        CloudStateWriter.shared.flushAll()
    }

    // MARK: - Opening folders and revealing files

    /// Shows items selected in their folder (Finder's reveal).
    func reveal(_ urls: [URL]) {
        let groups = Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() })
        let folders = groups.keys.sorted { $0.path < $1.path }
        guard !folders.isEmpty else { return }
        let controller: MainWindowController
        if let existing = windows.first, Settings.shared.singleWindow {
            controller = existing
            for folder in folders {
                controller.addTab(url: folder)
                let files = groups[folder] ?? []
                controller.view.pendingAutomationSelection = (folder, Set(files))
                controller.view.pendingSelect = files.first
            }
        } else {
            newWindow(urls: folders)
            guard let created = windows.last else { return }
            controller = created
            for (tab, folder) in zip(controller.tabs, folders) {
                let files = groups[folder] ?? []
                tab.primary.pendingAutomationSelection = (folder, Set(files))
                tab.primary.pendingSelect = files.first
            }
        }
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Reveals what Archive Utility just unpacked when `event` is its reopen; false when it isn't.
    func revealUnpacked(after event: NSAppleEventDescriptor?) -> Bool {
        let shown = windows.flatMap { $0.tabs.map(\.primary.url) }
        guard let event, let item = RevealInference.reopenItem(event, folders: RevealInference.folders(shown: shown)) else { return false }
        reveal([item])
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // Files are revealed in their folder; folders open.
        func isFolder(_ u: URL) -> Bool? {
            var d: ObjCBool = false
            return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) ? d.boolValue : nil
        }
        let files = urls.filter { isFolder($0) == false }
        if !files.isEmpty && files.count == urls.count { reveal(files); return }
        let folders = urls.map { isFolder($0) == true ? $0 : $0.deletingLastPathComponent() }
        // "Keep a single Porpoise window, opening new folders in tabs".
        if let w = windows.first, Settings.shared.singleWindow {
            for f in folders { w.addTab(url: f) }
            w.window?.makeKeyAndOrderFront(nil)
        } else {
            newWindow(urls: folders)
        }
    }

    // MARK: - Windows

    /// With only a desktop, behave like a menu-bar app. Some window managers auto-quit ordinary Dock apps with no
    /// windows; changing our own role avoids advertising that state without refusing anyone's Quit request.
    func startDesktopWindowLifecycle(windows: [NSWindow]) {
        guard desktopWindowObservations.isEmpty else { return }
        for window in windows where isOrdinaryWindow(window) && (window.isVisible || window.isMiniaturized) { ordinaryWindows.add(window) }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification] {
            desktopWindowObservations.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                    MainActor.assumeIsolated { _ = self?.prepareToShowOrdinaryWindow(n.object as? NSWindow) }
                })
        }
        desktopWindowObservations.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated {
                    guard let self, let window = n.object as? NSWindow else { return }
                    self.ordinaryWindows.remove(window)
                    self.updateDesktopActivationPolicy()
                }
            })
        desktopWindowObservations.append(
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateDesktopActivationPolicy() }
            })
        desktopWindowObservations.append(
            center.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
                guard n.object == nil || n.object as? String == "desktopModeEnabled" else { return }
                MainActor.assumeIsolated { self?.updateDesktopActivationPolicy() }
            })
        updateDesktopActivationPolicy()
    }

    func stopDesktopWindowLifecycle() {
        desktopWindowObservations.forEach(NotificationCenter.default.removeObserver)
        desktopWindowObservations = []
        ordinaryWindows.removeAllObjects()
        shownOrdinaryWindows.removeAllObjects()
    }

    /// Restore the Dock role before presentation/activation, including reopening a cached Settings window.
    @discardableResult
    func prepareToShowOrdinaryWindow(_ window: NSWindow?) -> Bool {
        guard !desktopWindowObservations.isEmpty, let window, isOrdinaryWindow(window) else { return false }
        let wasAccessory = activationPolicy() == .accessory
        ordinaryWindows.add(window)
        if !window.isVisible { shownOrdinaryWindows.remove(window) }
        updateDesktopActivationPolicy()
        return wasAccessory && activationPolicy() == .regular
    }

    /// Activity and stand-alone conflict windows order themselves out instead of closing, and call this afterwards:
    /// a window already covered when it is ordered out gets no occlusion change, so nothing else would recount.
    func ordinaryWindowPutAway() {
        guard !desktopWindowObservations.isEmpty else { return }
        updateDesktopActivationPolicy()
    }

    /// Only browser windows, minimized windows and a hidden app keep the Dock role while off screen; anything else
    /// would hold it for good. A window asked for but not yet on screen is about to be shown, so it stays.
    private func forgetWindowsPutAway() {
        for window in ordinaryWindows.allObjects {
            if window.isVisible { shownOrdinaryWindows.add(window); continue }
            guard shownOrdinaryWindows.contains(window), !window.isMiniaturized, !NSApp.isHidden,
                !windows.contains(where: { $0.window === window })
            else { continue }
            ordinaryWindows.remove(window)
        }
    }

    private func isOrdinaryWindow(_ window: NSWindow) -> Bool {
        // AppKit's canBecomeMain is false before a normal window is shown, and while it is minimized.
        window.canBecomeMain || (!(window is NSPanel) && !window.styleMask.intersection([.titled, .resizable]).isEmpty)
    }

    private func updateDesktopActivationPolicy() {
        MainActor.assumeIsolated {
            let current = activationPolicy()
            guard current != .prohibited else { return }
            // Keep windows until they close or are put away. Desktop panels cannot become main.
            forgetWindowsPutAway()
            let desired: NSApplication.ActivationPolicy = desktopMode.keepsAppRunning && ordinaryWindows.allObjects.isEmpty ? .accessory : .regular
            if current != desired { _ = setActivationPolicy(desired) }
        }
    }

    func newWindow(at url: URL, split: URL? = nil) { newWindow(urls: [url], split: [split]) }

    func newWindow(urls: [URL], split: [URL?] = []) {
        if desktopOnlyLaunch || NSApp?.delegate === self { prepareBrowser() }
        show(add(MainWindowController(urls: urls, split: split)))
    }

    /// Desktop-specific opening policy; ordinary browser opens and the global single-window setting are unchanged.
    @discardableResult
    func openDesktopFolders(_ urls: [URL], inTabs: Bool, maximized: Bool, screen: NSScreen? = nil) -> [MainWindowController] {
        guard !urls.isEmpty else { return [] }
        if desktopOnlyLaunch { prepareBrowser() }
        defer { NSApp.activate() }
        if inTabs, let existing = windows.first(where: { $0.window === NSApp.mainWindow }) ?? windows.last {
            for url in urls { existing.addTab(url: url) }
            if let window = existing.window {
                window.deminiaturize(nil)
                if maximized, !window.styleMask.contains(.fullScreen), let target = window.screen ?? screen ?? NSScreen.main {
                    window.setFrame(target.visibleFrame, display: true)
                }
                window.makeKeyAndOrderFront(nil)
            }
            return [existing]
        }
        return (inTabs ? [urls] : urls.map { [$0] }).map { folders in
            let controller = add(MainWindowController(urls: folders))
            if maximized, let window = controller.window, let target = screen ?? window.screen ?? NSScreen.main {
                window.setFrame(target.visibleFrame, display: false)
            }
            show(controller)
            return controller
        }
    }

    /// A window showing `layout` where a new window goes (its saved frame aside); false when it can't be applied.
    func newWindow(layout: WindowLayout) -> Bool {
        if desktopOnlyLaunch { prepareBrowser() }
        var layout = layout
        layout.frame = nil
        guard let wc = MainWindowController(layout: layout) else { return false }
        show(add(wc))
        return true
    }

    /// Keeps `wc` among the browser windows, not shown yet.
    private func add(_ wc: MainWindowController, cascading: Bool = true) -> MainWindowController {
        // Cascade from the previous window, like document windows.
        if cascading, let last = windows.last?.window {
            wc.window?.setFrame(last.frame.offsetBy(dx: 24, dy: -24), display: false)
        }
        windows.append(wc)
        return wc
    }

    private func show(_ wc: MainWindowController) {
        #if PORPOISE_TEST_HOOKS
        // What each window showed when it first appeared (the bridge's `session` reports it).
        firstShown.append(wc.captureLayout())
        #endif
        let restoredDockRole = prepareToShowOrdinaryWindow(wc.window)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        // The accessory-to-regular transition also needs explicit activation after a window exists for keyboard focus.
        if restoredDockRole { NSApp.activate(ignoringOtherApps: true) }
        guard !drewInitialWindow else { return }
        drewInitialWindow = true
        // Present the browser before next-turn Git discovery or background decoding of optional custom tools.
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        wc.window?.contentView?.displayIfNeeded()
        CATransaction.flush()
        if desktopOnlyLaunch { startInteractiveServices() }
        let store = Settings.store
        DispatchQueue.main.async {
            if Settings.store === store { Settings.shared.prepareCustomToolsAfterFirstWindow() }
            SharingPreparation.sweepStaleCopiesAfterLaunch()
            RemoteOpener.sweepStaleCopiesAfterLaunch()
        }
    }

    #if PORPOISE_TEST_HOOKS
    private(set) var firstShown: [WindowLayout] = []
    #endif

    func windowClosed(_ wc: MainWindowController) {
        windows.removeAll { $0 === wc }
    }

    func saveSession() {
        sessionSave?.cancel()
        sessionSave = nil
        let state = SessionState(windows: windows.map { $0.captureLayout() })
        if !state.windows.isEmpty { Settings.store.set(state.stored, forKey: SessionState.key) }
    }

    /// How soon after a change the session is saved: a crash or a forced quit loses at most this much.
    static let sessionSaveDelay: TimeInterval = 2

    /// Saves the session shortly after a change (navigation, tabs, the split, panels, scrolling, the window's frame):
    /// once for a burst of changes, never put off by more of them.
    func sessionChanged() {
        guard sessionSave == nil else { return }
        let w = DispatchWorkItem { [weak self] in self?.saveSession() }
        sessionSave = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionSaveDelay, execute: w)
    }

    /// Cmd+W in windows without tabs (Settings, Properties…) closes the window, as on any Mac.
    @objc func closeCurrentTab(_ sender: Any?) { NSApp.keyWindow?.performClose(sender) }

    /// Every permission, its state and its switch: Settings › Advanced › Permissions.
    @objc func showPermissions(_ sender: Any?) { showSettings(page: "Advanced", section: SettingsPages.permissionsSection) }
    @objc func checkForUpdates(_ sender: Any?) { Updates.shared.checkForUpdates(sender) }
    @objc func supportPorpoise(_ sender: Any?) { if let u = URL(string: AppInfo.sponsorPage) { NSWorkspace.shared.open(u) } }

    @objc func showActivity(_ sender: Any?) { ActivityWindowController.shared.show() }

    private var recoverySummary: RecoverySummary?

    func offerRecovery() {
        let controller = FileOperationsController.shared
        controller.transferStages.recover { retained in
            let plans = controller.recoveryPlans()
            guard !plans.isEmpty || !retained.isEmpty else { return }
            let summary = RecoverySummary(controller: controller, plans: plans, retained: retained) { [weak self] urls in
                self?.application(NSApp, open: urls)
            }
            self.recoverySummary = summary
            summary.window.center()
            summary.window.makeKeyAndOrderFront(nil)
        }
    }

    @objc func showSettings(_ sender: Any?) {
        if desktopOnlyLaunch { prepareBrowser() }
        if settingsWindow == nil { settingsWindow = SettingsWindowController() }
        settingsWindow?.showWindow(nil)
        NSApp.activate()
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
        if desktopOnlyLaunch { startInteractiveServices() }
    }

    /// Settings, on the page with this title (or an old page's), scrolled to `section` when given.
    func showSettings(page: String, section: String? = nil) {
        showSettings(nil)
        settingsWindow?.show(page: page, section: section)
    }

    @objc func configureShortcuts(_ sender: Any?) { showSettings(page: "Keyboard") }

    @objc func exportDiagnostics(_ sender: Any?) { DiagnosticsExportWindowController.show() }

    @objc func showLocationCapabilities(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let location = ProviderLocation(rawValue: key) else { return }
        let alert = NSAlert()
        alert.messageText = location.title + " Capabilities"
        alert.informativeText = location.help
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc func showHelp(_ sender: Any?) {
        if let u = URL(string: AppInfo.homepage) { NSWorkspace.shared.open(u) }
    }
}

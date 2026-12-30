import AppKit
import CoreGraphics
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
    private var desktopWorkspaceObservation: NSObjectProtocol?
    private var desktopActivationScheduled = false
    private var desktopActivationTimer: Timer?
    private var desktopMenuSetupTask: Task<Void, Never>?
    private var preparedDesktopMenus = Set<Int>()
    private let activationPolicy: () -> NSApplication.ActivationPolicy
    private let setActivationPolicy: (NSApplication.ActivationPolicy) -> Bool
    private let activateDesktopApplication: (NSWindow) -> Void
    private let applicationIsActive: () -> Bool
    private let frontmostHasNoWindow: @MainActor () -> Bool
    private let sidebarQuitRequested: () -> Bool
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
        setActivationPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool = { NSApp.setActivationPolicy($0) },
        activateDesktopApplication: @escaping (NSWindow) -> Void = { _ in NSApp.activate() },
        applicationIsActive: @escaping () -> Bool = { NSApp.isActive },
        frontmostHasNoWindow: @escaping @MainActor () -> Bool = {
            guard let frontmost = NSWorkspace.shared.frontmostApplication, frontmost.activationPolicy == .regular else { return false }
            return AppDelegate.canActivateDesktop(
                frontmostBundle: frontmost.bundleIdentifier, frontmostPID: frontmost.processIdentifier,
                windows: CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
        },
        sidebarQuitRequested: @escaping () -> Bool = { AppDelegate.isSidebarQuit(NSAppleEventManager.shared().currentAppleEvent) }
    ) {
        self.startupEffects = startupEffects
        desktopModeOverride = desktopMode
        self.activationPolicy = activationPolicy
        self.setActivationPolicy = setActivationPolicy
        self.activateDesktopApplication = activateDesktopApplication
        self.applicationIsActive = applicationIsActive
        self.frontmostHasNoWindow = frontmostHasNoWindow
        self.sidebarQuitRequested = sidebarQuitRequested
        super.init()
    }

    deinit {
        desktopActivationTimer?.invalidate()
        desktopMenuSetupTask?.cancel()
        desktopWindowObservations.forEach(NotificationCenter.default.removeObserver)
        if let desktopWorkspaceObservation { NSWorkspace.shared.notificationCenter.removeObserver(desktopWorkspaceObservation) }
    }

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
        } else if Settings.shared.startup == .lastSession, restoreSession(on: Self.invocationScreen) {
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
    func restoreSession(on screen: NSScreen? = nil) -> Bool {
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
            if let startupEffects { startupEffects.showLayout(layout); continue }
            let relocate = session.windows.count == 1 && screen != nil
            _ = createBrowser(layout: layout, on: relocate ? screen : nil, cascading: layout.frame == nil && !relocate)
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
        let screen = Self.invocationScreen
        if let wc = frontBrowser {
            show(wc, on: screen)
            return false
        }
        if windows.isEmpty && (!flag || desktopMode.isEnabled) {
            let last = SessionState(stored: Settings.store.object(forKey: SessionState.key)).available().session.windows.last
            let tab = last.flatMap { $0.tabs[safe: $0.activeTab] }
            let previous = tab.map { $0.activeIsSecondary ? $0.secondary?.url ?? $0.primary.url : $0.primary.url }
            let url = Settings.shared.startup == .lastSession ? previous ?? Settings.shared.homeURL : Settings.shared.homeURL
            newWindow(urls: [url], on: screen)
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Sidebar's "quit apps without windows" also targets the desktop's panels.
        // Keep the selected desktop alive; Porpoise's own Quit and system logout still use the normal path.
        if desktopMode.keepsAppRunning && sidebarQuitRequested() { return .terminateCancel }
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

    static func isSidebarQuit(
        _ event: NSAppleEventDescriptor?,
        senderIdentifier: (NSAppleEventDescriptor) -> String? = {
            guard let pid = $0.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value, pid > 0, pid != getpid() else { return nil }
            return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    ) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEQuitApplication)
        else { return false }
        let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
        if [OSType(kAEShutDown), OSType(kAERestart), OSType(kAEReallyLogOut)].contains(where: { $0 == reason }) { return false }
        return senderIdentifier(event) == "at.sidebar.Sidebar"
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
            show(controller, on: Self.invocationScreen)
        } else {
            newWindow(urls: folders)
            guard let created = windows.last else { return }
            controller = created
            for (tab, folder) in zip(controller.tabs, folders) {
                let files = groups[folder] ?? []
                tab.active.pendingAutomationSelection = (folder, Set(files))
                tab.active.pendingSelect = files.first
            }
        }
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
            show(w, on: Self.invocationScreen)
        } else {
            newWindow(urls: folders)
        }
    }

    // MARK: - Windows

    /// Without desktop menus, keep the existing background role. Desktop menus need a stable regular role and a main
    /// desktop window; changing roles on every click leaves AppKit's menu ownership out of sync across displays.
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
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
                self?.finishDesktopActivation()
            })
        desktopWindowObservations.append(
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
                self?.desktopMenuSetupTask?.cancel()
                self?.desktopMenuSetupTask = nil
                self?.preparedDesktopMenus.removeAll()
            })
        desktopWindowObservations.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated {
                    guard let self, let window = n.object as? NSWindow else { return }
                    self.ordinaryWindows.remove(window)
                    self.updateDesktopActivationPolicy()
                    self.scheduleDesktopActivation()
                }
            })
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            desktopWindowObservations.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.updateDesktopActivationPolicy()
                        self?.scheduleDesktopActivation()
                    }
                })
        }
        desktopWindowObservations.append(
            center.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
                guard n.object == nil || ["desktopModeEnabled", "desktopActivateOnClick"].contains(n.object as? String ?? "") else { return }
                MainActor.assumeIsolated {
                    self?.updateDesktopActivationPolicy()
                    self?.scheduleDesktopActivation()
                }
            })
        desktopWindowObservations.append(
            center.addObserver(forName: MainActor.assumeIsolated { DesktopModeController.changed }, object: nil, queue: .main) {
                [weak self] notification in
                MainActor.assumeIsolated {
                    // Settings already handles desktop mode changes. Only desktop menus depend
                    // on whether this controller could actually create its surfaces.
                    guard let self, notification.object as? DesktopModeController === self.desktopMode,
                        Settings.shared.desktopActivateOnClick
                    else { return }
                    self.updateDesktopActivationPolicy()
                    self.scheduleDesktopActivation()
                }
            })
        desktopWorkspaceObservation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.scheduleDesktopActivation() }
        updateDesktopActivationPolicy()
        if applicationIsActive() { finishDesktopActivation() }
        scheduleDesktopActivation()
    }

    func stopDesktopWindowLifecycle() {
        desktopWindowObservations.forEach(NotificationCenter.default.removeObserver)
        desktopWindowObservations = []
        if let desktopWorkspaceObservation { NSWorkspace.shared.notificationCenter.removeObserver(desktopWorkspaceObservation) }
        desktopWorkspaceObservation = nil
        desktopActivationScheduled = false
        desktopActivationTimer?.invalidate()
        desktopActivationTimer = nil
        desktopMenuSetupTask?.cancel()
        desktopMenuSetupTask = nil
        preparedDesktopMenus.removeAll()
        ordinaryWindows.removeAllObjects()
        shownOrdinaryWindows.removeAllObjects()
    }

    /// Restore the Dock role before presentation/activation, including reopening a cached Settings window.
    @discardableResult
    func prepareToShowOrdinaryWindow(_ window: NSWindow?) -> Bool {
        guard !desktopWindowObservations.isEmpty, let window, isOrdinaryWindow(window) else { return false }
        desktopMenuSetupTask?.cancel()
        desktopMenuSetupTask = nil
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
        if window.windowController is DesktopSurfaceWindowController { return false }
        // AppKit's canBecomeMain is false before a normal window is shown, and while it is minimized.
        return window.canBecomeMain || (!(window is NSPanel) && !window.styleMask.intersection([.titled, .resizable]).isEmpty)
    }

    /// Give AppKit a real main/key desktop window and its file-list responder before selecting our menus.
    func activateDesktop(_ window: NSWindow, preparingMenus: Bool = false) {
        MainActor.assumeIsolated {
            guard !desktopWindowObservations.isEmpty, Settings.shared.desktopActivateOnClick, desktopMode.isEnabled,
                let surface = desktopMode.windowController?.desktopWindows.values.first(where: { $0.window === window })
            else { return }
            updateDesktopActivationPolicy()
            guard activationPolicy() == .regular else { return }
            if !preparingMenus {
                desktopMenuSetupTask?.cancel()
                desktopMenuSetupTask = nil
            }
            window.makeMain()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(surface.collectionView)
            activateDesktopApplication(window)
        }
    }

    private func finishDesktopActivation() {
        MainActor.assumeIsolated {
            guard desktopMenuSetupTask == nil, applicationIsActive(),
                !desktopWindowObservations.isEmpty, Settings.shared.desktopActivateOnClick, desktopMode.isEnabled,
                let surfaces = desktopMode.windowController?.desktopWindows.values
            else { return }
            let current = NSApp.keyWindow ?? NSApp.mainWindow
            if let current, !surfaces.contains(where: { $0.window === current }) { return }
            guard
                let selected = surfaces.first(where: { $0.window === current })?.window
                    ?? (ordinaryWindows.allObjects.allSatisfy(\.isMiniaturized)
                        ? (surfaces.first(where: { $0.window?.screen === NSScreen.main }) ?? surfaces.first)?.window : nil)
            else { return }
            let windows = surfaces.compactMap(\.window)
            preparedDesktopMenus.formIntersection(windows.map(\.windowNumber))
            let pending = windows.filter { $0 !== selected && !preparedDesktopMenus.contains($0.windowNumber) }
            guard !pending.isEmpty || !preparedDesktopMenus.contains(selected.windowNumber) else { return }
            // Keep each display's request on separate event-loop turns before restoring the selected desktop.
            // Prepare each surface once per foreground activation, rather than switching on every metadata check.
            desktopMenuSetupTask = Task { @MainActor [weak self] in
                defer { if !Task.isCancelled { self?.desktopMenuSetupTask = nil } }
                var expected = current
                for window in pending + [selected] {
                    guard let self, !Task.isCancelled, self.applicationIsActive(),
                        Settings.shared.desktopActivateOnClick, self.desktopMode.isEnabled,
                        self.desktopMode.windowController?.desktopWindows.values.contains(where: { $0.window === window }) == true
                    else { return }
                    if let current = NSApp.keyWindow ?? NSApp.mainWindow, current !== expected { return }
                    self.activateDesktop(window, preparingMenus: true)
                    expected = window
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    guard self.applicationIsActive() else { return }
                    self.preparedDesktopMenus.insert(window.windowNumber)
                }
            }
        }
    }

    /// A minimized app can stay frontmost without passing focus to Finder. Only take over when it has no visible
    /// window or panel. Window titles and contents are not read, and no Accessibility permission is needed.
    static func canActivateDesktop(frontmostBundle: String?, frontmostPID: pid_t, windows: [[String: Any]]?) -> Bool {
        guard let frontmostBundle, !frontmostBundle.isEmpty, frontmostBundle != "app.porpoise.Porpoise",
            frontmostPID > 0, let windows
        else { return false }
        return !windows.contains {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == frontmostPID
                && (($0[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) >= 0
                && (($0[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0
        }
    }

    private func scheduleDesktopActivation() {
        guard !desktopWindowObservations.isEmpty, !desktopActivationScheduled else { return }
        desktopActivationScheduled = true
        // Workspace notifications can arrive before its frontmost-app cache and the window animation have settled.
        // Coalesce the transition once; this is not a polling timer and focus is checked again when it runs.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self else { return }
            self.desktopActivationScheduled = false
            MainActor.assumeIsolated { self.activateDesktopIfNeeded() }
            if self.applicationIsActive() { self.finishDesktopActivation() }
        }
    }

    @MainActor func activateDesktopIfNeeded() {
        guard !desktopWindowObservations.isEmpty, Settings.shared.desktopActivateOnClick, desktopMode.isEnabled else { return }
        guard frontmostHasNoWindow(), !hasVisibleOrdinaryWindow,
            let surfaces = desktopMode.windowController?.desktopWindows.values,
            let window = (surfaces.first(where: { $0.window?.screen === NSScreen.main }) ?? surfaces.first)?.window
        else { return }
        preparedDesktopMenus.removeAll()
        activateDesktop(window)
    }

    @MainActor private var hasVisibleOrdinaryWindow: Bool {
        ordinaryWindows.allObjects.contains {
            $0.isVisible && !$0.isMiniaturized && !NSApp.isHidden && $0.occlusionState.contains(.visible)
        }
    }

    private func updateDesktopActivationPolicy() {
        MainActor.assumeIsolated {
            let current = activationPolicy()
            guard current != .prohibited else { return }
            // Keep ordinary windows until they close or are put away. Desktop menus retain the regular role even
            // while another app is active, so the native menu bar remains usable on every display.
            forgetWindowsPutAway()
            let desktopMenus = Settings.shared.desktopActivateOnClick && desktopMode.isEnabled
            if desktopMenus, desktopActivationTimer == nil, !desktopWindowObservations.isEmpty {
                // Workspace has no public notification for another app minimizing its last window. Check only
                // window metadata while this option is on; stop as soon as the desktop or the option is disabled.
                let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.scheduleDesktopActivation() }
                timer.tolerance = 0.2
                RunLoop.main.add(timer, forMode: .common)
                desktopActivationTimer = timer
            } else if !desktopMenus {
                desktopActivationTimer?.invalidate()
                desktopActivationTimer = nil
                desktopMenuSetupTask?.cancel()
                desktopMenuSetupTask = nil
                preparedDesktopMenus.removeAll()
            }
            let desired: NSApplication.ActivationPolicy =
                desktopMode.keepsAppRunning && ordinaryWindows.allObjects.isEmpty && !desktopMenus ? .accessory : .regular
            if current != desired { _ = setActivationPolicy(desired) }
        }
    }

    func newWindow(at url: URL) { newWindow(urls: [url]) }

    func newWindow(at url: URL, split: URL?) { newWindow(urls: [url], split: [split]) }

    /// Every ordinary opening uses the current browser's presentation, or the last closed one's. Only an explicit
    /// split or saved workspace overrides its panes; the startup preference is the fallback for a first window.
    @discardableResult
    func newWindow(urls: [URL], split: [URL?] = [], on screen: NSScreen? = nil, maximized: Bool? = nil) -> MainWindowController? {
        if desktopOnlyLaunch || NSApp?.delegate === self { prepareBrowser() }
        let urls = urls.isEmpty ? [Settings.shared.homeURL] : urls
        var layout = browserPresentation
        if let previous = layout, let tab = previous.tabs[safe: previous.activeTab] {
            layout?.tabs = urls.enumerated().map { index, url in
                let explicit = split.indices.contains(index)
                let secondary = explicit ? split[index] : (tab.secondary == nil ? nil : url)
                return TabLayout(
                    primary: PaneLayout(url: url), secondary: secondary.map { PaneLayout(url: $0) },
                    activeIsSecondary: !explicit && tab.activeIsSecondary, splitFraction: tab.splitFraction)
            }
            layout?.activeTab = 0
        }
        return createBrowser(urls: urls, split: split, layout: layout, on: screen ?? Self.invocationScreen, maximized: maximized)
    }

    private var frontBrowser: MainWindowController? {
        MainActor.assumeIsolated {
            AppAutomation.browserWindow(key: NSApp.keyWindow, main: NSApp.mainWindow, ordered: NSApp.orderedWindows, known: windows)
        }
    }

    private var browserPresentation: WindowLayout? {
        (frontBrowser?.captureLayout() ?? SessionState(stored: Settings.store.object(forKey: SessionState.key)).windows.last)?.normalized
    }

    private static var invocationScreen: NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    /// The single construction point for browser windows. Explicit layouts retain their contents; ordinary opens
    /// supply fresh locations with the common presentation above. Session restoration alone can retain saved screens.
    @discardableResult
    private func createBrowser(
        urls: [URL] = [], split: [URL?] = [], layout: WindowLayout? = nil, on screen: NSScreen?, maximized: Bool? = nil,
        cascading: Bool = false
    ) -> MainWindowController? {
        var layout = layout
        if let maximized { layout?.maximized = maximized }
        let wc: MainWindowController
        if let layout {
            guard let restored = MainWindowController(layout: layout, on: screen) else { return nil }
            wc = restored
        } else {
            wc = MainWindowController(urls: urls, split: split, on: screen)
            if maximized == true, let window = wc.window, let screen { window.setFrame(screen.visibleFrame, display: false) }
        }
        show(add(wc, cascading: cascading))
        return wc
    }

    private func positionBrowser(_ wc: MainWindowController, presentation: WindowLayout?, on screen: NSScreen?) {
        guard let window = wc.window, !window.styleMask.contains(.fullScreen), let screen else { return }
        let frame = presentation?.frame.map { NSRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) } ?? window.frame
        let maximized = presentation?.maximized ?? NSScreen.screens.contains { Self.browserFramesMatch(frame, $0.visibleFrame) }
        if maximized, let requested = wc.requestedMaximizedFrame, Self.browserFramesMatch(requested, screen.visibleFrame) { return }
        window.setFrame(Self.browserFrame(frame, maximized: maximized, on: screen.visibleFrame), display: false)
    }

    /// Move to the invoking screen without carrying another display's dimensions into a maximized window.
    static func browserFrame(_ saved: NSRect, maximized: Bool, on visible: NSRect) -> NSRect {
        if maximized { return visible }
        if visible.contains(saved) { return saved }
        let size = NSSize(width: min(saved.width, visible.width), height: min(saved.height, visible.height))
        return NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
    }

    static func browserIsMaximized(_ window: NSWindow) -> Bool {
        if window.isZoomed || (window.windowController as? MainWindowController)?.requestedMaximizedFrame != nil { return true }
        guard let screen = window.screen else { return false }
        let visible = screen.visibleFrame
        if browserFramesMatch(window.frame, visible) { return true }
        guard abs(window.frame.width - visible.width) < 1 || abs(window.frame.height - visible.height) < 1 else { return false }
        // Docky's opt-in reservation shrinks maximized windows through AX, which clears AppKit's zoomed state.
        // Compare with its actual edge strip; ordinary sizes and half/quarter tiles must remain ordinary sizes.
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "gt.quintero.Docky").map(\.processIdentifier))
        guard !pids.isEmpty, let top = NSScreen.screens.first?.frame.maxY,
            let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let docks = info.compactMap { entry -> NSRect? in
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid),
                (entry[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            else { return nil }
            return NSRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return browserFramesMatch(window.frame, browserWorkArea(visible, reserving: docks))
    }

    static func browserFramesMatch(_ frame: NSRect, _ expected: NSRect) -> Bool {
        abs(frame.minX - expected.minX) < 1 && abs(frame.minY - expected.minY) < 1
            && abs(frame.width - expected.width) < 1 && abs(frame.height - expected.height) < 1
    }

    static func browserWorkArea(_ visible: NSRect, reserving docks: [NSRect]) -> NSRect {
        var area = visible
        for dock in docks {
            let strip = dock.intersection(visible)
            guard !strip.isEmpty else { continue }
            if strip.width == visible.width && strip.height < visible.height / 4 {
                if strip.minY == visible.minY {
                    area = area.intersection(NSRect(x: visible.minX, y: strip.maxY, width: visible.width, height: visible.maxY - strip.maxY))
                }
                if strip.maxY == visible.maxY {
                    area = area.intersection(NSRect(x: visible.minX, y: visible.minY, width: visible.width, height: strip.minY - visible.minY))
                }
            } else if strip.height == visible.height && strip.width < visible.width / 4 {
                if strip.minX == visible.minX {
                    area = area.intersection(NSRect(x: strip.maxX, y: visible.minY, width: visible.maxX - strip.maxX, height: visible.height))
                }
                if strip.maxX == visible.maxX {
                    area = area.intersection(NSRect(x: visible.minX, y: visible.minY, width: strip.minX - visible.minX, height: visible.height))
                }
            }
        }
        return area
    }

    /// Desktop-specific opening policy; ordinary browser opens and the global single-window setting are unchanged.
    @discardableResult
    func openDesktopFolders(_ urls: [URL], inTabs: Bool, maximized: Bool, screen: NSScreen? = nil) -> [MainWindowController] {
        guard !urls.isEmpty else { return [] }
        if desktopOnlyLaunch { prepareBrowser() }
        defer { NSApp.activate() }
        if inTabs, let existing = frontBrowser {
            for url in urls { existing.addTab(url: url) }
            show(existing, on: screen ?? Self.invocationScreen, maximized: maximized ? true : nil)
            return [existing]
        }
        return (inTabs ? [urls] : urls.map { [$0] }).compactMap { folders in
            newWindow(urls: folders, on: screen, maximized: maximized ? true : nil)
        }
    }

    /// A window showing `layout` where a new window goes (its saved frame aside); false when it can't be applied.
    func newWindow(layout: WindowLayout) -> Bool {
        if desktopOnlyLaunch { prepareBrowser() }
        var layout = layout
        let presentation = browserPresentation
        layout.frame = presentation?.frame
        layout.maximized = presentation?.maximized
        return createBrowser(layout: layout, on: Self.invocationScreen) != nil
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

    private func show(_ wc: MainWindowController, on screen: NSScreen? = nil, maximized: Bool? = nil) {
        if let screen {
            var presentation = wc.captureLayout()
            if let maximized { presentation.maximized = maximized }
            positionBrowser(wc, presentation: presentation, on: screen)
        }
        if wc.window?.isMiniaturized == true { wc.window?.deminiaturize(nil) }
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

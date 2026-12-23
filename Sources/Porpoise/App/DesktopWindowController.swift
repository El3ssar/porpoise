import AppKit
import CoreGraphics
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

/// Owns the desktop surfaces; construction alone never reads Desktop or creates windows.
@MainActor final class DesktopModeController: NSObject {
    static let shared = DesktopModeController()
    static let changed = Notification.Name("PorpoiseDesktopModeChanged")
    private let makeWindow: @MainActor () -> DesktopWindowController
    private let readEnvironment: @MainActor () -> DesktopEnvironment
    private let systemSettings: @MainActor () -> DesktopSystemSettings?
    private let openSettings: @MainActor () -> Void
    private let observesSystemChanges: Bool
    private let preferencesDirectory: URL
    private var settingsObservation: NSObjectProtocol?
    private var environmentObservations: [(NotificationCenter, NSObjectProtocol)] = []
    private var recovery: DesktopRecoveryController?
    var pendingRecovery: Bool { recovery?.hasPendingRecovery == true }
    private var presentingRecovery = false
    var recoveryActionTitle: String {
        recovery?.ambiguity == nil ? "Retry Recovery" : "Review Changes…"
    }
    private var freshConsent = false
    private(set) var environment = DesktopEnvironment(conflicts: [.unreadable])
    /// macOS kept some of the settings (a managed Mac): they aren't written again until the user asks (Check Again) or
    /// selects the desktop again. Writing and putting back on every recheck would make Finder's icons flicker.
    private var refused = false
    private(set) var pausedStatusItem: NSStatusItem?
    private(set) var windowController: DesktopWindowController?
    var isEnabled: Bool { windowController != nil }
    var keepsAppRunning: Bool { settingsObservation != nil && Settings.shared.desktopModeEnabled }

    init(
        environment: @escaping @MainActor () -> DesktopEnvironment = { DesktopEnvironment.current() },
        systemSettings: @escaping @MainActor () -> DesktopSystemSettings? = { DesktopSystemSettings.current() },
        observesSystemChanges: Bool = (!Settings.isTesting || Bundle.main.bundleIdentifier == "app.porpoise.DesktopPrototype")
            && !TestEnvironment.desktopEnvironment.isSet,
        openSettings: @escaping @MainActor () -> Void = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") { NSWorkspace.shared.open(url) }
        },
        preferencesDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences", isDirectory: true),
        makeWindow: @escaping @MainActor () -> DesktopWindowController = {
            // A test instance shows the folder it was given, never the real Desktop.
            TestEnvironment.desktopDirectory.value().map { DesktopWindowController(location: URL(fileURLWithPath: $0, isDirectory: true)) }
                ?? DesktopWindowController()
        }, recovery: DesktopRecoveryController? = nil
    ) {
        readEnvironment = environment
        self.systemSettings = systemSettings
        self.observesSystemChanges = observesSystemChanges
        self.openSettings = openSettings
        self.preferencesDirectory = preferencesDirectory
        self.makeWindow = makeWindow
        self.recovery = recovery
        super.init()
        observeRecovery()
    }

    private func observeRecovery() {
        recovery?.scheduledRetryFinished = { [weak self] in self?.refreshRecoveryStatus() }
    }

    private func refreshRecoveryStatus() {
        if pausedStatusItem != nil { updatePausedStatusItem() }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    deinit {
        if let settingsObservation { NotificationCenter.default.removeObserver(settingsObservation) }
        environmentObservations.forEach { $0.0.removeObserver($0.1) }
        if let pausedStatusItem { NSStatusBar.system.removeStatusItem(pausedStatusItem) }
    }

    func start() {
        if settingsObservation == nil {
            settingsObservation = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
                let keys = ["desktopModeEnabled", "desktopShowMenuBarIcon", "desktopMonochromeMenuBarIcon"]
                guard n.object == nil || (n.object as? String).map(keys.contains) == true else { return }
                MainActor.assumeIsolated { self?.checkEnvironment() }
            }
        }
        checkEnvironment()
    }

    /// Quitting tears down this session without changing the user's choice for the next launch. Finder's desktop items
    /// come back until Porpoise's desktop starts again.
    func stop() {
        if let settingsObservation { NotificationCenter.default.removeObserver(settingsObservation) }
        settingsObservation = nil
        stopEnvironmentObservation()
        applyEnabled(false)
        recovery?.stop()
        removePausedStatusItem()
    }

    func setEnabled(_ enabled: Bool) {
        refused = false
        freshConsent = enabled
        if Settings.shared.desktopModeEnabled != enabled { Settings.shared.desktopModeEnabled = enabled }
        start()
    }

    var statusLine: (Bool?, String) {
        if pendingRecovery {
            let state = recovery?.isProtected == true ? "pending" : "unprotected"
            if recovery?.ambiguity != nil {
                return (false, "Desktop recovery is \(state). Review a setting that may have changed outside Porpoise.")
            }
            return (false, "Desktop recovery is \(state). Retry to restore your previous settings.")
        }
        if !Settings.shared.desktopModeEnabled { return (nil, "macOS desktop selected. Porpoise is off.") }
        if isEnabled { return (true, "Porpoise desktop active. Finder's desktop items and widgets are hidden while it is on.") }
        if recovery?.monitorFailed == true { return (false, "Desktop monitoring failed. Retry to enable protection.") }
        if refused && !environment.isReady {
            return (false, "macOS kept these desktop settings.\n" + environment.conflicts.map(\.instruction).joined(separator: "\n"))
        }
        return (
            false,
            "Porpoise desktop paused. Check settings and protection before trying again.\n"
                + environment.conflicts.map(\.instruction).joined(separator: "\n")
        )
    }

    private func configureRecovery() {
        guard recovery == nil, let system = systemSettings() else { return }
        let guardProcess = DesktopSettingsGuard.Monitor.live()
        let stream = FolderWatcher.Startup.watching([preferencesDirectory], matching: DesktopEnvironment.isPreferenceChange)
        let live = system.preferences === DesktopPreferences.system
        // A sandboxed preference store may opt into the same file-event path.
        // Live settings always require both the watcher and the guard process.
        let watchFiles = live || observesSystemChanges
        recovery = DesktopRecoveryController(
            preferences: system.preferences, store: .live(system.store), owner: getpid(),
            startGuard: { id, lost in !live || guardProcess.start(id, lost: lost) },
            stopGuard: { guardProcess.stop() },
            startWatch: { [weak self] changed, lost in
                !watchFiles
                    || stream.start(
                        {
                            changed()
                            self?.windowController?.refreshVolumes()
                        }, lost)
            },
            stopWatch: { stream.stop() },
            watchHealthy: { !watchFiles || stream.healthy },
            guardHealthy: { !live || guardProcess.healthy },
            setActive: { [weak self] active in
                guard let self else { return }
                self.applyEnabled(active)
                if !active && self.settingsObservation != nil && Settings.shared.desktopModeEnabled {
                    self.refused = true
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.keepsAppRunning && !self.isEnabled { self.updatePausedStatusItem() }
                    NotificationCenter.default.post(name: Self.changed, object: self)
                }
            })
        observeRecovery()
    }

    @objc func checkEnvironment() {
        guard settingsObservation != nil else { return }
        configureRecovery()
        if !Settings.shared.desktopModeEnabled {
            refused = false
            stopEnvironmentObservation()
            applyEnabled(false)
            recovery?.stop()
            removePausedStatusItem()
            return
        }
        observeEnvironment()
        if let recovery {
            if recovery.isActive {
                recovery.reconcile()
            } else if !refused {
                if freshConsent { recovery.setEnabled(true) } else { recovery.startIfPreviouslyEnabled(true) }
                refused = !recovery.isActive
            }
            freshConsent = false
            applyEnabled(recovery.isActive)
        }
        environment = readEnvironment()
        if recovery == nil { applyEnabled(environment.isReady) }
        windowController?.refreshVolumes()
        updatePausedStatusItem()
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    @objc func openDesktopSettings() { openSettings() }

    /// Recovery never grants permission to take over the desktop again.
    @objc func retryRecovery() {
        guard !presentingRecovery, pendingRecovery, let recovery else { return }
        presentingRecovery = true
        defer {
            presentingRecovery = false
            refreshRecoveryStatus()
        }
        // Never translate a generic retry into permission to overwrite an uncertain value.
        if recovery.ambiguity == nil { recovery.restore(onlyFor: nil, activation: nil) }
        guard let proposal = recovery.ambiguity else { return }
        let alert = Self.recoveryAlert(
            key: proposal.key, original: proposal.original,
            current: proposal.current, restoring: proposal.restoring)
        let response = alert.runModal()
        guard self.recovery === recovery else { return }
        switch response {
        case .alertSecondButtonReturn: recovery.resolve(proposal, as: .keepCurrent)
        case .alertThirdButtonReturn: recovery.resolve(proposal, as: .restoreOriginal)
        default: break
        }
    }

    static func recoveryAlert(key: String, original: Bool?, current: Bool?, restoring: Bool) -> NSAlert {
        let name =
            [
                "StandardHideDesktopIcons": "Desktop items",
                "HideDesktop": "Desktop items in Stage Manager",
                "StandardHideWidgets": "Desktop widgets",
                "StageManagerHideWidgets": "Desktop widgets in Stage Manager",
                "CreateDesktop": "Finder desktop",
            ][key] ?? key
        func description(_ flag: Bool?) -> String {
            guard let flag else { return "Use macOS default" }
            return (key == "CreateDesktop" ? flag : !flag) ? "Shown" : "Hidden"
        }
        let alert = NSAlert()
        alert.messageText = "Review " + name
        let event = restoring ? "Restoring your settings was interrupted." : "Enabling Desktop Mode was interrupted."
        let restart = key == "CreateDesktop" ? " Restoring may restart Finder." : ""
        alert.informativeText = """
            \(event) Porpoise can’t tell whether you changed this setting afterward. Restoring it could replace your change.\(restart)

            Current — \(description(current))
            Previous — \(description(original))

            Cancel to decide later. Desktop Mode will stay paused.
            """
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Keep Current")
        alert.addButton(withTitle: "Restore Previous").hasDestructiveAction = true
        return alert
    }

    @objc func retry() {
        guard !pendingRecovery else { return }
        freshConsent = true
        refused = false
        checkEnvironment()
    }

    @objc private func showSetup() { AppDelegate.shared.showSettings(page: "Advanced", section: "Experiments") }
    @objc private func useMacOSDesktop() { setEnabled(false) }

    private func observeEnvironment() {
        guard observesSystemChanges, environmentObservations.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let logout = workspace.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        environmentObservations.append((workspace, logout))
        for (center, names) in [
            (NotificationCenter.default, [NSApplication.didBecomeActiveNotification]),
            (NSWorkspace.shared.notificationCenter, [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification]),
        ] {
            for name in names {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.checkEnvironment() }
                }
                environmentObservations.append((center, token))
            }
        }
    }

    private func stopEnvironmentObservation() {
        environmentObservations.forEach { $0.0.removeObserver($0.1) }
        environmentObservations = []
    }

    private func removePausedStatusItem() {
        if let pausedStatusItem { NSStatusBar.system.removeStatusItem(pausedStatusItem) }
        pausedStatusItem = nil
    }

    /// A login launch can need setup without having any browser windows. Keep its recovery controls accessible, even
    /// when the menu-bar icon is turned off: an existing opt-in paused by an update would otherwise just lose its desktop.
    private func updatePausedStatusItem() {
        guard !isEnabled else { removePausedStatusItem(); return }
        let item = pausedStatusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = DesktopWindowController.menuBarIcon(monochrome: Settings.shared.desktopMonochromeMenuBarIcon)
        item.button?.toolTip = statusLine.1
        item.button?.setAccessibilityLabel("Porpoise Desktop Mode — Setup Required")
        let menu = NSMenu()
        menu.addItem(withTitle: "Desktop Mode paused — setup required", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        for entry in [
            NSMenuItem.make("Desktop Mode Settings…", #selector(showSetup), icon: "configure"),
            .make("Open macOS Desktop Settings…", #selector(openDesktopSettings), icon: "configure"),
            .make(
                pendingRecovery ? recoveryActionTitle : "Enable Desktop Mode Again",
                pendingRecovery ? #selector(retryRecovery) : #selector(retry), icon: "view-refresh"),
            .make("Use macOS Desktop", #selector(useMacOSDesktop), icon: "tab-close"),
        ] {
            entry.target = self; menu.addItem(entry)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem.make("Quit Porpoise", #selector(NSApplication.terminate(_:)), key: "q")
        quit.target = NSApp; menu.addItem(quit)
        item.menu = menu
        pausedStatusItem = item
    }

    private func applyEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            let controller = makeWindow()
            windowController = controller
            controller.onDisable = { [weak self] in self?.setEnabled(false) }
            controller.start()
        } else {
            let controller = windowController
            windowController = nil
            controller?.onDisable = nil
            controller?.close()
        }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}

/// All desktop surfaces share this listing; there is no separate preview or control window.
final class DesktopWindowController: NSResponder, ItemListViewDelegate, NSMenuItemValidation, NSMenuDelegate {
    private(set) var model: DirectoryModel?
    private(set) var statusText = "Loading…"
    private let statusEntry = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
    private(set) var gridPreferences: DesktopGridPreferences
    private let preferenceStore: UserDefaults
    private let layoutScope: String
    private(set) var desktopPlacementEnabled = false
    private(set) var desktopWindows: [CGDirectDisplayID: DesktopSurfaceWindowController] = [:]
    private let loadListing: ((DirectoryModel) -> Void)?
    private let presentSurface: @MainActor (NSWindow) -> Void
    private let displays: @MainActor () -> [DesktopDisplay]
    private let screenNotifications: NotificationCenter
    private var screenObservation: NSObjectProtocol?
    private var cutObservation: NSObjectProtocol?
    private var settingsObservation: NSObjectProtocol?
    private var volumeObservations: [NSObjectProtocol] = []
    private let volumes: @Sendable () -> [FileItem]
    private static let volumeQueue = DispatchQueue(label: "app.porpoise.desktop-volumes", qos: .userInitiated)
    private var listingVolumes = false, volumesStale = false
    private let revealDesktop: @MainActor () -> Void
    /// Tests record what would be ejected instead.
    var ejectVolumes: @MainActor ([URL]) -> Void = { VolumeEject.eject($0) }
    var isEjectable: (URL) -> Bool = { DesktopVolumes.isEjectable($0) }
    var trashFiles: @MainActor ([URL]) -> Void = { FileOperationsController.shared.trash($0, window: nil) }
    private(set) var statusItem: NSStatusItem?
    var onDisable: (() -> Void)?
    weak var activeGrid: DesktopGridView?
    var spacePreview: SpacePreviewPanel?
    var localFileOpening = LocalFileOpening()
    var itemRenaming = ItemRenaming()
    private var changingView = false

    var grids: [DesktopGridView] { desktopWindows.values.compactMap(\.collectionView) }

    init(
        location: URL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0],
        screenNotifications: NotificationCenter = .default,
        displays: @escaping @MainActor () -> [DesktopDisplay] = { DesktopDisplay.current() },
        volumes: @escaping @Sendable () -> [FileItem] = { DesktopPreferences.current().map { DesktopVolumes.current($0) } ?? [] },
        revealDesktop: @escaping @MainActor () -> Void = { DesktopReveal.wallpaperClicked() },
        loadListing: ((DirectoryModel) -> Void)? = nil, presentSurface: @escaping @MainActor (NSWindow) -> Void = { $0.orderFrontRegardless() }
    ) {
        self.loadListing = loadListing
        self.presentSurface = presentSurface
        self.displays = displays
        self.volumes = volumes
        self.revealDesktop = revealDesktop
        self.screenNotifications = screenNotifications
        preferenceStore = Settings.store
        layoutScope = location.absoluteString
        gridPreferences = DesktopGridPreferences.load(from: Settings.store)
        let model = DirectoryModel(location: location, prefetchFolders: false)
        var props = gridPreferences.viewProperties ?? model.props
        props.mode = .icons
        props.groupRole = nil
        props.groupSameAsSort = false
        model.props = props
        self.model = model
        super.init()

        model.onChange = { [weak self] in self?.updateListing() }
        model.onLoaded = { [weak self] in self?.updateListing() }
        model.onMetadataLoaded = { [weak self] in self?.grids.forEach { $0.needsDisplay = true } }
        model.onSelectionChanged = { [weak self] in
            self?.grids.forEach {
                $0.needsDisplay = true; $0.accessibilitySelectionChanged()
            }
        }
        model.onPropsChanged = { [weak self] in
            guard let self, let model = self.model else { return }
            self.gridPreferences.viewProperties = model.props
            self.gridPreferences.save(to: self.preferenceStore)
        }
        if let loadListing { loadListing(model); return }
        cutObservation = NotificationCenter.default.addObserver(forName: FileOperationsController.cutChanged, object: nil, queue: .main) {
            [weak self] _ in
            self?.grids.forEach {
                $0.cutURLs = FileOperationsController.shared.cutURLs; $0.needsDisplay = true
            }
        }
        settingsObservation = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
            let keys = ["desktopShowMenuBarIcon", "desktopMonochromeMenuBarIcon"]
            if n.object == nil || (n.object as? String).map(keys.contains) == true { self?.updateStatusItem() }
            if n.object == nil || n.object as? String == "desktopActivateOnClick" { self?.reconcileDesktopWindows() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        volumeObservations = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification]
            .map { name in
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshVolumes() }
                    // macOS announces a rename before its list of mounted disks has the new name: look again shortly.
                    guard name == NSWorkspace.didRenameVolumeNotification else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        MainActor.assumeIsolated { self?.refreshVolumes() }
                    }
                }
            }
        refreshVolumes()
        reload()
    }

    /// The disks Finder would show on its desktop come first, in the top right corner until moved.
    /// Listed off the main thread, one listing at a time: a stale network mount can take long to answer, and rechecks
    /// meanwhile only ask for one more listing after it.
    func refreshVolumes() {
        guard loadListing == nil else { return }
        guard !listingVolumes else { volumesStale = true; return }
        listingVolumes = true
        let list = volumes
        Self.volumeQueue.async { [weak self] in
            let found = list()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.listingVolumes = false
                    self.model?.leadingItems = found
                    if self.volumesStale {
                        self.volumesStale = false
                        self.refreshVolumes()
                    }
                }
            }
        }
    }

    private func stopVolumeObservation() {
        volumeObservations.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        volumeObservations = []
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let screenObservation { screenNotifications.removeObserver(screenObservation) }
        if let cutObservation { NotificationCenter.default.removeObserver(cutObservation) }
        if let settingsObservation { NotificationCenter.default.removeObserver(settingsObservation) }
        volumeObservations.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    private func configureGrid(_ view: DesktopGridView, scope: String) {
        view.scope = scope
        view.delegate = self
        view.onBackgroundClick = { [weak self] in self?.revealDesktop() }
        view.onRearrange = { [weak self] positions in
            guard let self, self.model != nil else { return }
            self.gridPreferences.positions[scope] = positions
            self.gridPreferences.save(to: self.preferenceStore)
            self.updateListing()
        }
        view.onFreeRearrange = { [weak self] origins in
            guard let self, self.model != nil else { return }
            self.gridPreferences.freePositions = (self.gridPreferences.freePositions ?? [:])
                .merging([scope: origins.mapValues { [Double($0.x), Double($0.y)] }]) { $1 }
            self.gridPreferences.save(to: self.preferenceStore)
            self.updateListing()
        }
    }

    var snapsToGrid: Bool { gridPreferences.snapToGrid ?? true }

    /// Snap to Grid off keeps every icon where it is now, as free positions. On again, each goes to the cell nearest
    /// to it (the first one there keeps it; the others take the next free cells).
    func setSnapToGrid(_ snaps: Bool) {
        guard model != nil, snaps != snapsToGrid else { return }
        for grid in grids {
            if snaps {
                let nearest = Dictionary(
                    uniqueKeysWithValues: grid.baseFrames.enumerated().compactMap { index, frame in
                        grid.geometry.slot(at: NSPoint(x: frame.midX, y: frame.midY)).map { (index, $0) }
                    })
                let slots = grid.geometry.slots(count: grid.itemKeys.count, preferred: nearest)
                gridPreferences.positions[grid.scope] = Dictionary(uniqueKeysWithValues: zip(grid.itemKeys, slots))
            } else {
                let origins = grid.baseFrames.map { grid.mirrored($0.origin) }
                gridPreferences.freePositions = (gridPreferences.freePositions ?? [:])
                    .merging([grid.scope: Dictionary(uniqueKeysWithValues: zip(grid.itemKeys, origins.map { [Double($0.x), Double($0.y)] }))]) { $1 }
            }
        }
        if snaps { gridPreferences.freePositions = nil }
        gridPreferences.snapToGrid = snaps
        gridPreferences.save(to: preferenceStore)
        updateListing()
    }

    @objc func toggleSnapToGrid(_ sender: Any?) { setSnapToGrid(!snapsToGrid) }

    func setGridCorner(_ corner: DesktopGridCorner) {
        guard model != nil else { return }
        gridPreferences.corner = corner
        gridPreferences.save(to: preferenceStore)
        updateListing()
    }

    @objc func menuCorner(_ sender: NSMenuItem) { setGridCorner(DesktopGridCorner.allCases[sender.tag]) }
    @objc func showInPorpoise(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { AppDelegate.shared.reveal([url]) }
    }
    @objc func showPorpoise() {
        AppDelegate.shared.openDesktopFolders(
            [model?.location ?? Settings.shared.homeURL], inTabs: Settings.shared.desktopFoldersInTabs,
            maximized: Settings.shared.desktopOpenMaximized, screen: activeGrid?.window?.screen)
    }

    func start() { setDesktopPlacementEnabled(true) }

    func setDesktopPlacementEnabled(_ enabled: Bool) {
        guard model != nil, enabled != desktopPlacementEnabled else { return }
        desktopPlacementEnabled = enabled
        if enabled {
            updateStatusItem()
            screenObservation = screenNotifications.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reconcileDesktopWindows() }
            }
            reconcileDesktopWindows()
        } else {
            removeStatusItem()
            if let screenObservation { screenNotifications.removeObserver(screenObservation) }
            screenObservation = nil
            let closing = desktopWindows.values
            desktopWindows.removeAll()
            for controller in closing { controller.close() }
            updateListing()
        }
    }

    private func removeStatusItem() {
        if let statusItem {
            statusItem.menu?.removeItem(statusEntry)
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
    }

    private func updateStatusItem() {
        guard desktopPlacementEnabled, Settings.shared.desktopShowMenuBarIcon else { removeStatusItem(); return }
        let image = Self.menuBarIcon(monochrome: Settings.shared.desktopMonochromeMenuBarIcon)
        if let statusItem { statusItem.button?.image = image; return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = image
        item.button?.toolTip = "Porpoise Desktop Mode"
        item.button?.setAccessibilityLabel("Porpoise Desktop Mode")
        let menu = NSMenu()
        menu.delegate = self
        fillStatusMenu(menu)
        item.menu = menu
        statusItem = item
    }

    /// Keep the native background commands available in the optional menu-bar menu as well.
    private func fillStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(statusEntry)
        menu.addItem(.separator())
        let show = NSMenuItem.make("Show in Porpoise", #selector(showPorpoise), icon: "document-open-folder")
        show.target = self; menu.addItem(show)
        menu.addItem(.separator())
        let background = desktopMenu(for: nil)
        for entry in background.items {
            background.removeItem(entry); menu.addItem(entry)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem.make("Quit Porpoise", #selector(NSApplication.terminate(_:)), key: "q")
        quit.target = NSApp; menu.addItem(quit)
        MenuCommandRegistry.shared.apply(to: menu)
    }

    /// As when the background menu opened: the Paste title, the sort marks and the start corner are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusItem?.menu { fillStatusMenu(menu) }
    }

    /// The existing app mark, as a black/clear template so the menu bar supplies its native contrast.
    static func menuBarIcon(monochrome: Bool) -> NSImage? {
        let image: NSImage?
        if monochrome {
            let svg = """
                <svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="180 300 664 460">
                <path d="M 203.00 595.75 A 434.98 434.98 0 0 1 330.34 506.67 A 145.89 145.89 0 0 0 376.65 473.03 A 236.05 236.05 0 0 0 434.56 359.50 A 34.44 34.44 0 0 1 480.52 334.08 A 381.95 381.95 0 0 1 655.61 468.60 A 145.89 145.89 0 0 0 708.30 513.73 A 434.98 434.98 0 0 1 821.00 595.75 A 381.95 381.95 0 0 1 748.05 585.34 A 999.95 999.95 0 0 0 275.95 585.34 A 381.95 381.95 0 0 1 203.00 595.75 Z" fill="black"/><path d="M 203.00 651.53 A 437.67 437.67 0 0 0 289.10 639.49 A 944.22 944.22 0 0 1 734.90 639.49 A 437.67 437.67 0 0 0 821.00 651.53" fill="none" stroke="black" stroke-width="34.4" stroke-linecap="round"/><path d="M 321.03 724.60 A 854.05 854.05 0 0 1 702.97 724.60" fill="none" stroke="black" stroke-width="21.3" stroke-linecap="round"/>
                </svg>
                """
            image = NSImage(data: Data(svg.utf8))
        } else {
            image = NSApp.applicationIconImage.copy() as? NSImage
        }
        image?.size = NSSize(width: 18, height: 18)
        image?.isTemplate = monochrome
        return image
    }

    private func reconcileDesktopWindows() {
        guard desktopPlacementEnabled, model != nil else { return }
        let level = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
        guard level < Int(CGWindowLevelForKey(.normalWindow)) else {
            setDesktopPlacementEnabled(false)
            statusText = "Desktop placement isn’t available on this system."
            StatusCenter.post(statusText)
            return
        }
        // Stable display IDs survive geometry and scale changes. Never retain NSScreen instances across notifications.
        let current = Dictionary(displays().filter { !$0.frame.isEmpty }.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for id in desktopWindows.keys.filter({ current[$0] == nil }) { desktopWindows.removeValue(forKey: id)?.close() }
        for display in current.values {
            // NSPanel's nonactivating style is a Window Server creation flag. Recreate the surface when it changes
            // rather than changing styleMask on an existing panel, which leaves its activation behavior behind.
            if let window = desktopWindows[display.id]?.window,
                window.styleMask.contains(.nonactivatingPanel) == Settings.shared.desktopActivateOnClick
            {
                desktopWindows.removeValue(forKey: display.id)?.close()
            }
            if let controller = desktopWindows[display.id] {
                controller.window?.setFrame(display.frame, display: true)
            } else {
                let controller = DesktopSurfaceWindowController(display: display, level: level, model: model!, delegate: self)
                controller.window?.nextResponder = self
                configureGrid(controller.collectionView, scope: layoutScope + "|display:\(display.id)")
                desktopWindows[display.id] = controller
                if let window = controller.window { presentSurface(window) }
            }
        }
        updateListing()
    }

    @objc func reload() {
        if let loadListing, let model { loadListing(model) } else { model?.reload() }
        updateListing()
    }

    @objc func disableMode() {
        if let onDisable { onDisable() } else { Settings.shared.desktopModeEnabled = false; close() }
    }

    private func updateListing() {
        guard let model else { return }
        for view in grids {
            let apply = {
                view.corner = self.gridPreferences.corner
                view.snapsToGrid = self.snapsToGrid
                view.freeOrigins = (self.gridPreferences.freePositions?[view.scope] ?? [:]).compactMapValues { pair in
                    pair.count == 2 ? CGPoint(x: pair[0], y: pair[1]) : nil
                }
                let saved = self.gridPreferences.positions[view.scope] ?? [:]
                view.preferred = Dictionary(
                    uniqueKeysWithValues: view.itemKeys.enumerated().compactMap { index, key in
                        saved[key].map { (index, $0) }
                    })
                view.relayout()
            }
            if changingView { apply() } else { view.transitions.change(.reflow, pictures: false, apply) }
            view.transitions.itemsDelivered(loading: model.isLoading)
        }
        if let error = model.loadError {
            statusText =
                model.blockedByPrivacy
                ? "macOS blocked access to Desktop. Check Privacy & Security → Files and Folders for this test app, then Refresh."
                : "Couldn’t read Desktop: \(error)"
        } else if model.isLoading {
            statusText = "Loading…"
        } else {
            statusText = model.rows.isEmpty ? "Desktop is empty." : "\(model.rows.count) items"
        }
        if desktopPlacementEnabled { statusText += " · \(desktopWindows.count) displays" }
        statusEntry.title = statusText
        statusItem?.button?.toolTip = statusText
    }

    func close() {
        setDesktopPlacementEnabled(false)
        if let cutObservation { NotificationCenter.default.removeObserver(cutObservation) }
        cutObservation = nil
        if let settingsObservation { NotificationCenter.default.removeObserver(settingsObservation) }
        settingsObservation = nil
        stopVolumeObservation()
        // Releasing the model cancels its loads and stops its FSEvents watcher, including during an in-flight load.
        model?.onChange = nil
        model?.onLoaded = nil
        model?.onSelectionChanged = nil
        model?.onPropsChanged = nil
        model?.onMetadataLoaded = nil
        model = nil
        spacePreview?.close()
        spacePreview = nil
    }

    func renamedPosition(from old: URL, to new: URL) {
        for scope in gridPreferences.positions.keys {
            if let slot = gridPreferences.positions[scope]?.removeValue(forKey: old.absoluteString) {
                gridPreferences.positions[scope]?[new.absoluteString] = slot
            }
        }
        for scope in (gridPreferences.freePositions ?? [:]).keys {
            if let origin = gridPreferences.freePositions?[scope]?.removeValue(forKey: old.absoluteString) {
                gridPreferences.freePositions?[scope]?[new.absoluteString] = origin
            }
        }
        gridPreferences.save(to: preferenceStore)
    }

    func arrangeGrid(_ update: (inout ViewProperties) -> Void) {
        guard let model else { return }
        changeView {
            // Sorting arranges the icons again: hand-placed spots, free ones too, give way to the order.
            for grid in grids {
                gridPreferences.positions.removeValue(forKey: grid.scope)
                gridPreferences.freePositions?.removeValue(forKey: grid.scope)
            }
            var props = model.props
            update(&props)
            gridPreferences.viewProperties = props
            gridPreferences.save(to: preferenceStore)
            if props == model.props { updateListing() } else { model.props = props }
        }
    }

    func changeView(_ change: () -> Void) {
        let views = grids
        func animate(_ index: Int) {
            if index < views.count {
                views[index].transitions.change(.reflow, pictures: false) { animate(index + 1) }
            } else {
                changingView = true; change(); changingView = false
            }
        }
        animate(0)
    }
}

struct DesktopDisplay {
    let id: CGDirectDisplayID
    let frame: NSRect

    @MainActor static func current() -> [DesktopDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return DesktopDisplay(id: number.uint32Value, frame: screen.visibleFrame)
        }
    }
}

/// An interactive desktop grid above Finder's desktop layer and below ordinary application windows.
final class DesktopSurfaceWindowController: NSWindowController {
    private(set) var collectionView: DesktopGridView!

    init(display: DesktopDisplay, level: Int, model: DirectoryModel, delegate: ItemListViewDelegate) {
        collectionView = DesktopGridView(model: model)
        collectionView.onDesktop = true
        collectionView.delegate = delegate
        let style: NSWindow.StyleMask = Settings.shared.desktopActivateOnClick ? [.borderless] : [.borderless, .nonactivatingPanel]
        let window = DesktopSurfaceWindow(contentRect: display.frame, styleMask: style, backing: .buffered, defer: false)
        window.title = "Desktop Mode — Display \(display.id)"
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: level)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        window.acceptsMouseMovedEvents = true
        // Hiding the browser app must leave its desktop surfaces in place.
        window.canHide = false
        window.isOpaque = false
        // The preflight requires macOS's desktop items to be hidden. Porpoise owns empty-space clicks too:
        // retain the native background menu and rubber-band selection without an opaque wallpaper overlay.
        window.backgroundColor = NSColor.black.withAlphaComponent(1.0 / 255)
        window.hasShadow = false
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        // The desktop is a container, not a document window. AppKit promotes its accessible file list to the
        // application's children while omitting this container from AXWindows (used by dock/window switchers).
        window.setAccessibilityElement(false)
        window.tabbingMode = .disallowed
        window.animationBehavior = .none
        super.init(window: window)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.documentView = collectionView
        window.contentView = scroll
    }

    required init?(coder: NSCoder) { fatalError() }

    override func close() {
        collectionView?.stopPresentation()
        collectionView?.delegate = nil
        window?.contentView = nil
        collectionView = nil
        super.close()
    }
}

private final class DesktopSurfaceWindow: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { AppDelegate.shared.activateDesktop(self) }
        super.sendEvent(event)
    }

    override func performClose(_ sender: Any?) {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { !styleMask.contains(.nonactivatingPanel) }
}

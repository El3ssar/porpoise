import AppKit
import PorpoiseCore
import PorpoiseServices

final class MainWindowController: NSWindowController, NSWindowDelegate, ViewContainerDelegate, BreadcrumbDelegate,
    TabBarDelegate, PlacesPanelDelegate, NSSplitViewDelegate
{

    var localFileOpening = LocalFileOpening()
    var itemRenaming = ItemRenaming()
    var fileOperations = FileOperationsController.shared
    var quickActions = FinderQuickActions()
    let customToolAvailability = CustomToolAvailabilityCache()
    var spacePreview: SpacePreviewPanel?
    let root = RootView()
    let toolbar = ToolbarView()
    let tabBar = TabBarView()
    let tabHost = NSView()
    /// Center column: Dolphin's tab bar sits above the views only (not above the Places panel).
    let centerColumn = CenterColumnView()
    let outer = ThinSplitView()  // [full-height sidebar, main column]
    let mainColumn = MainColumnView()
    let vSplit = ThinSplitView()  // [hSplit, terminal]  (inside the main column)
    /// [center column, information]: the Information panel sits at the window's right, beside both panes of a split,
    /// and stays there whichever pane is active (the operator's call, W-248).
    let hSplit = ThinSplitView()
    weak var lastSyncedView: ViewContainer?
    let leftStack = ThinSplitView()  // [navigator (Places | Folders), shelf]
    /// Sidebar host: translucent Desert-tinted material behind Places/Folders (Finder-style).
    let sidebar = NSView()
    let sidebarSurface = DesignSurface()
    let sidebarMaterial = TintedMaterialView(material: .sidebar, tint: Theme.sidebarBackground, alpha: 0.70)
    let placesScroll = NSScrollView()
    let places = PlacesPanel()
    let sidebarTrash = PlacesPanel(frame: .zero, isFooter: true)
    lazy var folders = FoldersPanel()
    let navigator = SidebarNavigator()
    lazy var information = InformationPanel()
    lazy var terminal = TerminalPanel()
    lazy var shelf: ShelfPanel = {
        let p = ShelfPanel()
        p.currentFolder = { [weak self] in self.map { $0.view.url } }
        p.openFolder = { [weak self] u in self?.view.setURL(u) }
        return p
    }()

    // Changed only by the tab functions (MainWindowController+Tabs).
    var tabs: [PorpoiseTab] = []
    var current = 0
    var closedTabs: [(url: URL, split: URL?)] = []
    /// Block-based notification observers, removed when the window closes.
    private var observers: [NSObjectProtocol] = []

    var tab: PorpoiseTab { tabs[current] }
    var view: ViewContainer { tab.active }

    // Panel visibility (Dolphin defaults: only Places visible).
    /// Places and Folders are two tabs of the sidebar's navigator: the one chosen last (kept while it's hidden) and
    /// whether the navigator shows. Settings from before the tabs, with both panels on, start on Places.
    var sidebarTab =
        SidebarNavigator.Tab(rawValue: Settings.store.string(forKey: "panel.sidebarTab") ?? "")
        ?? (Settings.store.bool(forKey: "panel.folders") && Settings.store.object(forKey: "panel.places") as? Bool == false ? .folders : .places)
    var showNavigator = (Settings.store.object(forKey: "panel.places") as? Bool ?? true) || Settings.store.bool(forKey: "panel.folders")
    /// Places shows (its tab, in the shown navigator). Turned on, it's the tab shown; turned off, the navigator hides
    /// if Places was its tab, so toggling the panel that isn't shown switches to it (F9, F7, View › Show Panels).
    var showPlaces: Bool {
        get { showNavigator && sidebarTab == .places }
        set { showTab(.places, newValue) }
    }
    var showFolders: Bool {
        get { showNavigator && sidebarTab == .folders }
        set { showTab(.folders, newValue) }
    }
    var showInformation = Settings.store.bool(forKey: "panel.info")
    var showTerminal = Settings.store.bool(forKey: "panel.terminal")
    var showShelf = Settings.store.bool(forKey: "panel.shelf")

    private func showTab(_ t: SidebarNavigator.Tab, _ shown: Bool) {
        if shown {
            sidebarTab = t
            showNavigator = true
        } else if sidebarTab == t {
            showNavigator = false
        }
    }

    // Panel layout state (see MainWindowController+Panels).
    var rebuildingPanels = false
    var animatingPanels = false
    let panelAnimator = Animator(name: "panel")
    /// What to do when the running panel slide ends (apply a hide); also run when another slide interrupts it.
    var pendingSlideCompletion: (() -> Void)?
    /// Size of each panel split and of its panel when it last resized its subviews, to tell window resizes from
    /// divider drags.
    var splitStates: [ObjectIdentifier: (size: CGSize, panel: CGFloat?)] = [:]
    var fittingPanels = false

    convenience init(urls: [URL], split: [URL?] = [], on screen: NSScreen? = nil) {
        self.init(window: Self.browserWindow(on: screen))
        setUpWindow(restoringFrame: screen == nil)
        // In the given order, not each one after the current tab.
        for (i, u) in (urls.isEmpty ? [Settings.shared.homeURL] : urls).enumerated() {
            addTab(url: u, select: i == 0, split: split[safe: i] ?? nil, afterCurrent: false)
        }
        if split.isEmpty && Settings.shared.splitViewOnStartup && !tab.isSplit { tab.openSplit() }
        showTab(0)
        if screen == nil, window?.frame.origin == .zero { window?.center() }
    }

    /// A window showing `layout` (a restored session's window): its tabs are the only ones it ever has, so nothing
    /// else is listed or shown first. Nil when the layout can't be applied (no tabs, a newer format).
    convenience init?(layout: WindowLayout, on screen: NSScreen? = nil) {
        guard let presentation = layout.normalized else { return nil }
        self.init(window: Self.browserWindow(presentation: presentation, on: screen))
        setUpWindow(restoringFrame: screen == nil)
        applyLayout(layout, frame: screen == nil)
        if screen == nil, window?.frame.origin == .zero { window?.center() }
    }

    private static func browserWindow(presentation: WindowLayout? = nil, on screen: NSScreen? = nil) -> DolphinWindow {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        var content = NSRect(x: 0, y: 0, width: 1180, height: 760)
        if let screen {
            let visible = screen.visibleFrame
            let size = NSWindow.frameRect(forContentRect: content, styleMask: style).size
            let saved =
                presentation?.frame.map { NSRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
                ?? NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
            let maximized = presentation?.maximized ?? NSScreen.screens.contains { AppDelegate.browserFramesMatch(saved, $0.visibleFrame) }
            let frame = AppDelegate.browserFrame(saved, maximized: maximized, on: visible)
            content = NSWindow.contentRect(forFrameRect: frame, styleMask: style)
                .offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        }
        return DolphinWindow(contentRect: content, styleMask: style, backing: .buffered, defer: false, screen: screen)
    }

    private func setUpWindow(restoringFrame: Bool = true) {
        guard let w = window else { return }
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = false
        w.backgroundColor = Theme.windowBackground
        w.minSize = NSSize(width: 520, height: 320)
        w.tabbingMode = .disallowed
        // An explicitly positioned window must never publish an old display's autosaved frame to window managers.
        if restoringFrame {
            if !Settings.isTesting { w.setFrameAutosaveName("PorpoiseMainWindow") }
        } else {
            shouldCascadeWindows = false
        }
        w.delegate = self
        w.isRestorable = false
        w.contentView = root
        root.controller = self
        setupViews()
    }

    // MARK: - Setup

    private func setupViews() {
        placesScroll.documentView = places
        placesScroll.drawsBackground = false
        placesScroll.hasVerticalScroller = true
        placesScroll.autohidesScrollers = true
        places.setFrameSize(NSSize(width: 160, height: places.frame.height))  // height: the panel sizes itself to its rows
        places.autoresizingMask = [.width]
        places.delegate = self
        navigator.onChoose = { [weak self] t in self?.chooseSidebarTab(t) }
        leftStack.isVertical = false
        leftStack.dividerStyle = .thin
        sidebar.addSubview(sidebarMaterial)
        sidebar.addSubview(sidebarSurface)
        sidebar.addSubview(leftStack)
        sidebar.addSubview(navigator.compactPicker)
        sidebar.addSubview(sidebarTrash)
        sidebarTrash.delegate = self
        places.footer = sidebarTrash
        sidebarMaterial.autoresizingMask = [.width, .height]
        leftStack.autoresizingMask = [.width, .height]
        hSplit.isVertical = true
        vSplit.separatesPanels = true
        hSplit.dividerStyle = .thin
        hSplit.delegate = self
        outer.isVertical = true
        outer.dividerStyle = .thin
        outer.delegate = self
        Theme.whenChanged(self) { [weak self] in
            guard let self else { return }
            outer.dividerColorOverride =
                DesignStyle.current != nil
                ? .clear : Theme.color(dark: NSColor.black.withAlphaComponent(0.35), light: NSColor.black.withAlphaComponent(0.12))
            sidebarSurface.apply(to: sidebarMaterial)
            root.needsLayout = true
            mainColumn.needsLayout = true
            centerColumn.needsLayout = true
            tabBar.needsLayout = true
            layoutSidebar()
        }
        mainColumn.content = vSplit
        mainColumn.addSubview(vSplit)
        vSplit.isVertical = false
        vSplit.dividerStyle = .thin
        vSplit.delegate = self
        tabHost.wantsLayer = true
        centerColumn.tabBar = tabBar
        centerColumn.host = tabHost
        centerColumn.addSubview(tabBar)
        centerColumn.pathBar = toolbar.pathBar
        centerColumn.addSubview(toolbar.pathBar)
        centerColumn.addSubview(tabHost)
        tabBar.delegate = self
        root.addSubview(toolbar)
        root.addSubview(outer)
        wireToolbar()
        folders.onNavigate = { [weak self] url, newTab in
            guard let self else { return }
            if newTab { self.addTab(url: url, select: false) } else if url != self.view.url { self.view.setURL(url) }
        }
        terminal.onDirectoryChange = { [weak self] url in
            guard let self, url.standardizedFileURL != self.view.url.standardizedFileURL else { return }
            self.view.setURL(url)
        }
        rebuildPanels()
        observeNotifications()
    }

    private func observe(_ name: Notification.Name, _ handler: @escaping (MainWindowController, Notification) -> Void) {
        observers.append(
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                if let self { handler(self, n) }
            })
    }

    private func observeNotifications() {
        observe(Settings.changed) { me, note in me.settingsChanged(key: note.object as? String) }
        observe(PlacesModel.changed) { me, _ in me.placesChanged() }
        observe(RemoteFS.titlesChanged) { me, _ in me.placesChanged() }
        observe(.terminalExited) { me, n in
            // Like Dolphin: typing `exit` closes the Terminal panel; F4 opens a fresh shell.
            guard (n.object as? TerminalPanel) === me.terminal, me.showTerminal else { return }
            me.animatePanel(.terminal, show: false) { me.showTerminal = false }
            me.window?.makeFirstResponder(me.view.list)
        }
        observe(.splitResized) { me, n in
            // Only the visible tab's split moves the toolbar's navigators.
            if me.tabs.indices.contains(me.current), n.object as? PorpoiseTab === me.tab { me.alignNavigators() }
            // Opened, closed or dragged: the split goes with the session.
            if me.tabs.contains(where: { $0 === n.object as? PorpoiseTab }) { AppDelegate.shared.sessionChanged() }
        }
        observe(.focusView) { me, n in
            guard (n.object as? NSWindow) === me.window else { return }
            me.window?.makeFirstResponder(me.view.list)
        }
        observe(FileOperationsController.cutChanged) { me, _ in
            me.allContainers.forEach {
                $0.list.cutURLs = FileOperationsController.shared.cutURLs
                $0.list.needsDisplay = true
            }
        }
        observe(ViewContainer.listingReloaded) { me, note in
            // A restored selection may precede the matching rows and won't emit another selection change.
            guard me.tabs.indices.contains(me.current), note.object as? ViewContainer === me.view, me.hasSelection else { return }
            me.toolbar.updateSharingAvailability(in: me)
        }
        observe(.hoverChanged) { me, n in
            guard me.tabs.indices.contains(me.current), let c = n.object as? ViewContainer, c === me.view else { return }
            if me.showInformation && Settings.shared.infoShowHovered {
                // Only the highlighted pane owns the inspector; hovering another pane must not replace it.
                let hovered = n.userInfo?["url"] as? URL
                me.information.show(hovered: hovered, container: hovered == nil ? me.view : c)
            }
        }
    }

    /// Every view of every tab in this window.
    var allContainers: [ViewContainer] { tabs.flatMap(\.containers) }

    private func wireToolbar() {
        toolbar.back.menuProvider = { [weak self] in self?.historyMenu(back: true) }
        toolbar.forward.menuProvider = { [weak self] in self?.historyMenu(back: false) }
        toolbar.viewMode.onClick = { [weak self] in self?.cycleViewMode() }
        toolbar.viewMode.menuProvider = { [weak self] in self?.viewSettingsMenu() }
        toolbar.split.menuProvider = { [weak self] in
            guard let self, self.tab.isSplit else { return nil }
            return self.splitMenu()
        }
        toolbar.hamburger.onClick = { [weak self] in
            guard let self else { return }
            self.hamburgerMenu().popUp(positioning: nil, at: CGPoint(x: 0, y: self.toolbar.hamburger.bounds.height + 4), in: self.toolbar.hamburger)
        }
    }

    // MARK: - Layout

    var tabBarVisible: Bool { tabs.count > 1 || Settings.shared.alwaysShowTabBar }

    func layoutRoot() {
        let b = root.bounds
        (window as? DolphinWindow)?.positionTrafficLights()
        tabBar.isHidden = !tabBarVisible
        centerColumn.needsLayout = true
        // Full-height sidebar: the split spans the whole window, under the (transparent) title bar.
        outer.frame = b
        layoutSidebar()
        layoutToolbar()
        if tabs.indices.contains(current) { tab.frame = tabHost.bounds }
        alignNavigators()
        toolbar.refreshShortcutTooltips()
    }

    /// The toolbar lives inside the (enlarged) title bar, over the main column only; in full screen the title bar
    /// auto-hides, so it moves into the main column instead.
    func layoutToolbar() {
        let th = Theme.toolbarHeight
        let fullScreen = window?.styleMask.contains(.fullScreen) == true
        let sidebarShown = outer.arrangedSubviews.first === sidebar
        let x = sidebarShown ? mainColumn.frame.minX : 0
        // Without the sidebar, the toolbar starts at the window edge and must clear the traffic lights.
        toolbar.leftInset = sidebarShown ? 12 : (fullScreen ? 10 : 84)
        if !fullScreen, let titlebar = window?.standardWindowButton(.closeButton)?.superview {
            if toolbar.superview !== titlebar {
                toolbar.removeFromSuperview()
                titlebar.addSubview(toolbar, positioned: .below, relativeTo: nil)
            }
            toolbar.autoresizingMask = []
            toolbar.frame = CGRect(x: x, y: titlebar.bounds.height - th, width: max(0, titlebar.bounds.width - x), height: th)
        } else {
            if toolbar.superview !== mainColumn {
                toolbar.removeFromSuperview()
                mainColumn.addSubview(toolbar)
            }
            toolbar.frame = CGRect(x: 0, y: 0, width: mainColumn.bounds.width, height: th)
        }
        toolbar.needsLayout = true
    }

    func alignNavigators() {
        guard tabs.indices.contains(current) else { return }
        toolbar.navigatorViews = tab.isSplit ? tab.navigators : [tab.navigators[0]]
        toolbar.paneRanges = tab.isSplit ? tab.paneRanges : []
        toolbar.needsLayout = true
    }

    /// Places were added, removed or renamed: navigators, tab titles and the window title show them.
    private func placesChanged() {
        for t in tabs {
            for n in t.navigators {
                n.places = PlacesModel.shared.allEntries
                n.refresh()
            }
        }
        if tabs.indices.contains(current) { syncToActiveView() }
    }

    /// Every setting applies immediately to open windows (no restart needed). A nil `key` means every setting
    /// may have changed (Settings › Restore Defaults).
    private func settingsChanged(key: String? = nil) {
        let s = Settings.shared
        func changed(_ k: String) -> Bool { key == nil || key == k }
        for t in tabs {
            for n in t.navigators {
                n.places = PlacesModel.shared.allEntries
                n.refresh()
                if changed("editableUrl") {
                    if s.editableLocation && !n.isEditing && n.superview != nil { n.beginEditing(selectAll: false) }
                    if !s.editableLocation && n.isEditing { n.endEditing() }
                }
            }
            for c in t.containers {
                if changed("folderSize") || changed("folderDepth") { c.model.resetFolderSizes() }
                if changed("filterBar") { c.filterBar.isHidden = !s.showFilterBarOnStartup && c.filterBar.field.stringValue.isEmpty }
                c.statusBar.mode = s.statusBarMode
                c.needsLayout = true
            }
        }
        if changed("appearancePreferences"), !animatingPanels, !rebuildingPanels, !fittingPanels {
            fitPanel(of: outer)
            mainColumn.needsLayout = true
        }
        tabBar.needsLayout = true
        layoutRoot()
        updateTabBar()
        if tabs.indices.contains(current) {
            syncToActiveView()
            if showInformation { information.refresh() }
        }
    }

    // MARK: - Active view sync

    /// Updates everything that mirrors the active view: navigator, toolbar, window title, panels.
    func syncToActiveView() {
        guard tabs.indices.contains(current) else { return }
        let t = tab
        t.navigators[0].url = t.primary.url
        if let s = t.secondary { t.navigators[1].url = s.url }
        let v = view
        syncInformationPanel()
        if lastSyncedView !== v {
            lastSyncedView = v
            refreshQuickLook()
        }
        toolbar.updateAvailability(in: self)
        toolbar.viewMode.iconName = v.showsApps ? ViewMode.icons.iconName : v.model.props.mode.iconName
        toolbar.viewMode.toolTip = v.showsApps ? "App Library — Choose a File View" : "Change View Mode"
        toolbar.viewMode.setAccessibilityLabel(v.showsApps ? "App Library, choose a file view" : "Change View Mode")
        toolbar.updateLinkedBrowsing(linked: t.linkedRoots != nil, missingCounterpart: t.missingCounterpart != nil)
        for (index, navigator) in t.navigators.enumerated() {
            navigator.missingTail = t.missingCounterpart != nil && (index == 1) == t.missingOnRight
            if let roots = t.linkedRoots {
                let names = LinkedBrowsing.sideNames(roots.left, roots.right)
                let label = index == 0 ? names.0 : names.1, root = index == 0 ? roots.left : roots.right
                navigator.preferredAncestorName = label != root.lastPathComponent ? label : nil
            } else {
                navigator.preferredAncestorName = nil
            }
        }
        updateSplitButton(for: t)
        toolbar.search.isToggled = !v.searchBar.isHidden
        toolbar.needsLayout = true
        places.currentURL = v.url
        window?.title =
            Settings.shared.showFullPathInTitle && v.url.isFileURL
            ? v.url.path
            : (PlacesModel.shared.title(for: v.url) ?? t.plainTitle)
        window?.representedURL = v.url.isFileURL ? v.url : nil
        updateTabBar()
        if showFolders { folders.currentURL = v.url }
        if showInformation { information.show(hovered: nil, container: v) }
        if showTerminal { terminal.follow(v.url) }
        alignNavigators()
    }

    /// Split button: "Split", or "Close" for the active side with the split menu (Dolphin's split action).
    private func updateSplitButton(for t: PorpoiseTab) {
        let b = toolbar.split
        b.isToggled = false
        b.showsMenuIndicator = t.isSplit
        b.isSplitButton = t.isSplit
        if t.isSplit {
            b.iconName = t.activeIsSecondary ? "view-right-close" : "view-left-close"
            b.title = "Close"
            toolbar.splitTooltipTitle = t.activeIsSecondary ? "Close right view" : "Close left view"
        } else {
            b.iconName = "view-split-left-right"
            b.title = "Split"
            toolbar.splitTooltipTitle = "Split view"
        }
        // Icon only: what it does now is in its tooltip, and VoiceOver reads the same.
        b.setAccessibilityLabel(toolbar.splitTooltipTitle)
        toolbar.refreshShortcutTooltips()
    }

    // MARK: - Window

    // Stage Manager may reserve a strip only when AppKit first orders the window on screen.
    // Remember that exact adjustment, never infer maximization from an arbitrary tall window.
    private var adjustedMaximization: (requested: NSRect, shown: NSRect)?

    override func showWindow(_ sender: Any?) {
        let requested: NSRect? = window.flatMap { $0.isVisible ? nil : $0.frame }
        super.showWindow(sender)
        guard let requested, let window, let visible = window.screen?.visibleFrame,
            AppDelegate.browserFramesMatch(requested, visible)
        else { return }
        let shown = window.frame
        guard shown != requested, visible.contains(shown), shown.height == visible.height,
            shown.width > visible.width * 0.75, shown.minX == visible.minX || shown.maxX == visible.maxX
        else { return }
        adjustedMaximization = (requested, shown)
    }

    var requestedMaximizedFrame: NSRect? {
        guard let fit = adjustedMaximization, let window, window.frame == fit.shown,
            let visible = window.screen?.visibleFrame, AppDelegate.browserFramesMatch(fit.requested, visible)
        else { return nil }
        return fit.requested
    }

    func windowDidResize(_ notification: Notification) {
        if requestedMaximizedFrame == nil { adjustedMaximization = nil }
        (window as? DolphinWindow)?.positionTrafficLights()
        alignNavigators()
        AppDelegate.shared.sessionChanged()
    }

    func windowDidMove(_ notification: Notification) {
        if requestedMaximizedFrame == nil { adjustedMaximization = nil }
        AppDelegate.shared.sessionChanged()
    }

    func windowDidEnterFullScreen(_ notification: Notification) { layoutRoot() }
    func windowDidExitFullScreen(_ notification: Notification) { layoutRoot() }
    func windowDidBecomeKey(_ notification: Notification) {
        (window as? DolphinWindow)?.positionTrafficLights()
        refreshSelectionAppearance()
    }

    private func refreshSelectionAppearance() {
        places.needsDisplay = true
        sidebarTrash.needsDisplay = true
        allContainers.forEach { $0.list.needsDisplay = true }
    }
    func windowDidResignKey(_ notification: Notification) { refreshSelectionAppearance() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if tabs.count > 1 && Settings.shared.confirmCloseTabs {
            let a = NSAlert()
            a.messageText = "Close this window with \(tabs.count) tabs open?"
            a.addButton(withTitle: "Close All Tabs")
            a.addButton(withTitle: "Cancel")
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "Don’t ask again"
            let r = a.runModal()
            if a.suppressionButton?.state == .on { Settings.shared.confirmCloseTabs = false }
            if r != .alertFirstButtonReturn { return false }
        }
        if showTerminal, terminal.hasRunningProgram, Settings.shared.confirmCloseTerminal {
            let a = NSAlert()
            a.messageText = "Close this window and stop “\(terminal.runningProgramName)”?"
            a.informativeText = "It's still running in the Terminal panel. Closing the window ends it."
            a.addButton(withTitle: "Close Window")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return false }
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        spacePreview?.close()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        AppDelegate.shared.saveSession()
        terminal.terminate()
        AppDelegate.shared.windowClosed(self)
    }

    /// History menu for the Back/Forward dropdowns.
    func historyMenu(back: Bool) -> NSMenu {
        let m = NSMenu()
        let list = back ? view.history.backList : view.history.forwardList
        for (i, u) in list.prefix(15).enumerated() {
            let title = PlacesModel.shared.title(for: u) ?? u.folderName
            let it = m.addItem(withTitle: title, action: #selector(historyJump(_:)), keyEquivalent: "")
            it.target = self
            it.tag = back ? -(i + 1) : (i + 1)
            it.image = Icons.shared.menuIcon(u.isFileURL ? IconTheme.folderIconName(u) : "document-open-recent")
            it.toolTip = u.path
        }
        return m
    }

    @objc private func historyJump(_ s: NSMenuItem) {
        if s.tag < 0 { view.goBack(-s.tag) } else { view.goForward(s.tag) }
    }
}

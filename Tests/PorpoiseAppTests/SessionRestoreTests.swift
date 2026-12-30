import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

/// The session: how it is stored, how earlier sessions read, what is left out when a location is gone, and windows
/// that come back as they were before they are shown (Tests/UI/restore_after_kill.py does it across a SIGKILL).
@MainActor @Suite(.serialized, .isolatedSettings) struct SessionRestoreTests {
    init() { NSApplication.shared.setActivationPolicy(.prohibited) }

    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
    private func pane(_ p: String) -> PaneLayout { PaneLayout(url: p.contains(":") ? URL(string: p)! : url(p)) }

    /// Ask an independent native window how AppKit places a full-size request on this display.
    /// With Stage Manager, the visible frame can still include the strip reserved on first show.
    private func shownMaximizedFrame(on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let content = NSWindow.contentRect(forFrameRect: visible, styleMask: style)
            .offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let reference = NSWindow(contentRect: content, styleMask: style, backing: .buffered, defer: false, screen: screen)
        reference.isReleasedWhenClosed = false
        reference.tabbingMode = .disallowed
        defer { reference.close() }
        #expect(AppDelegate.browserFramesMatch(reference.frame, visible))
        reference.orderFront(nil)
        return reference.frame
    }

    @Test func aChosenDisplaySetsTheWindowFrameBeforeSetupAndFirstShow() throws {
        let scratch = try Scratch()
        let source = try #require(NSScreen.screens.first)
        let layout = WindowLayout(
            tabs: [TabLayout(primary: PaneLayout(url: scratch.url))],
            frame: [source.visibleFrame.minX, source.visibleFrame.minY, source.visibleFrame.width, source.visibleFrame.height].map(Double.init),
            maximized: true)
        for screen in NSScreen.screens {
            let wc = try #require(MainWindowController(layout: layout, on: screen))
            defer { wc.window?.close() }
            let window = try #require(wc.window)
            #expect(window.frameAutosaveName.isEmpty && !wc.shouldCascadeWindows)
            #expect(AppDelegate.browserFramesMatch(window.frame, screen.visibleFrame))
            let before = wc.captureLayout().frame
            wc.showWindow(nil)
            #expect(AppDelegate.browserFramesMatch(window.frame, shownMaximizedFrame(on: screen)))
            #expect(AppDelegate.browserIsMaximized(window))
            #expect(wc.captureLayout().frame == before)
            let normal = screen.visibleFrame.insetBy(dx: 60, dy: 60)
            window.setFrame(normal, display: false)
            #expect(!AppDelegate.browserIsMaximized(window))
            #expect(wc.requestedMaximizedFrame == nil)
        }
    }

    @Test func maximizedFrameComparisonAllowsRetinaRoundingButRejectsDifferentSizes() {
        let visible = NSRect(x: 2560, y: 16, width: 1496, height: 939.5)
        #expect(AppDelegate.browserFramesMatch(NSRect(x: 2560, y: 16, width: 1496, height: 939), visible))
        #expect(!AppDelegate.browserFramesMatch(NSRect(x: 2560, y: 16, width: 2560, height: 939), visible))
        #expect(!AppDelegate.browserFramesMatch(NSRect(x: 2560, y: 16, width: 1496, height: 937), visible))
    }

    @Test(arguments: [StartupLocation.home, .lastSession], [false, true])
    func reopeningAfterClosingKeepsThePresentationButUsesTheStartupFolder(startup: StartupLocation, split: Bool) throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        let home = try scratch.folder("Home"), previous = try scratch.folder("Previous"), active = try scratch.folder("Active")
        let screen = try #require(NSScreen.main)
        Settings.shared.homeURL = home
        Settings.shared.startup = startup
        Settings.shared.splitViewOnStartup = !split
        Settings.shared.confirmCloseTabs = false
        app.newWindow(at: previous)
        defer { app.windows.forEach { $0.window?.close() } }
        let original = try #require(app.windows.last)
        original.addTab(url: active)
        if split { original.tab.openSplit(url: previous, animated: false) }
        original.showInformation = true
        original.showPlaces = false
        original.rebuildPanels()
        original.window?.setFrame(screen.visibleFrame, display: false)
        let expectedFolder = startup == .home ? home : original.view.url
        original.window?.close()
        #expect(app.windows.isEmpty)
        #expect(SessionState(stored: Settings.store.object(forKey: SessionState.key)).windows.last?.maximized == true)
        _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        let reopened = try #require(app.windows.last)
        #expect(reopened.tabs.count == 1 && reopened.tab.isSplit == split)
        #expect(reopened.view.url.path == expectedFolder.path)
        #expect(reopened.showInformation && !reopened.showPlaces)
        let reopenedWindow = try #require(reopened.window)
        let reopenedScreen = try #require(reopenedWindow.screen)
        #expect(reopenedWindow.frame == shownMaximizedFrame(on: reopenedScreen))
        #expect(Settings.shared.splitViewOnStartup == !split)
        // The same presentation is used by every ordinary new window.
        app.newWindow(at: home)
        #expect(app.windows.last?.tab.isSplit == split)
    }

    enum OpeningRoute: CaseIterable { case newWindow, openURLs, reveal, arguments, reopen, desktop }

    @Test(arguments: OpeningRoute.allCases, [false, true])
    func ordinaryOpeningRoutesShareTheLastPresentation(route: OpeningRoute, split: Bool) async throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        try #require(app.windows.isEmpty)
        defer { app.windows.forEach { $0.window?.close() } }
        let previous = try scratch.folder("Previous"), requested = try scratch.folder("Requested")
        let file = try scratch.file("Requested/item.txt")
        let point = NSEvent.mouseLocation
        let target = try #require(NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)
        let oldFrame = (NSScreen.screens.first { $0 !== target } ?? target).visibleFrame
        let saved = WindowLayout(
            tabs: [
                TabLayout(
                    primary: PaneLayout(url: previous), secondary: split ? PaneLayout(url: previous) : nil,
                    activeIsSecondary: split, splitFraction: 0.3)
            ], panels: PanelLayout(places: false, information: true),
            frame: [oldFrame.minX, oldFrame.minY, oldFrame.width, oldFrame.height].map(Double.init), maximized: true)
        Settings.store.set(SessionState(windows: [saved]).stored, forKey: SessionState.key)
        Settings.shared.splitViewOnStartup = !split
        Settings.shared.homeURL = requested
        Settings.shared.startup = .home
        Settings.shared.singleWindow = false
        switch route {
        case .newWindow: app.newWindow(at: requested)
        case .openURLs: app.application(NSApp, open: [requested])
        case .reveal: app.reveal([file])
        case .arguments: app.openInitialWindows([(folder: requested, select: file)])
        case .reopen: _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        case .desktop: _ = app.openDesktopFolders([requested], inTabs: false, maximized: false)
        }
        let opened = try #require(app.windows.last), window = try #require(opened.window)
        #expect(app.windows.count == 1 && opened.tabs.count == 1 && opened.tab.isSplit == split)
        #expect(opened.view.url.path == requested.path && opened.showInformation && !opened.showPlaces)
        #expect(AppDelegate.browserFramesMatch(window.frame, shownMaximizedFrame(on: target)))
        #expect(AppDelegate.shared.firstShown.last?.frame == opened.captureLayout().frame)
        #expect(Settings.shared.splitViewOnStartup == !split)
        if route == .reveal {
            try #require(await eventually { !opened.view.model.isLoading && opened.view.model.selection == [file] })
        }
    }

    @Test func aLiveBrowsersPresentationTakesPriorityOverTheDelayedSessionSave() throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        try #require(app.windows.isEmpty)
        defer { app.windows.forEach { $0.window?.close() } }
        let saved = WindowLayout(
            tabs: [TabLayout(primary: PaneLayout(url: scratch.url), secondary: PaneLayout(url: scratch.url))],
            panels: PanelLayout(places: false, information: true))
        Settings.store.set(SessionState(windows: [saved]).stored, forKey: SessionState.key)
        Settings.shared.splitViewOnStartup = true
        app.newWindow(at: scratch.url)
        let original = try #require(app.windows.last), window = try #require(original.window)
        original.tab.closeSplit(animated: false)
        original.showInformation = false
        original.showPlaces = true
        original.rebuildPanels()
        let screen = try #require(window.screen)
        window.setFrame(NSRect(x: screen.visibleFrame.midX - 450, y: screen.visibleFrame.midY - 300, width: 900, height: 600), display: false)
        // A new request can arrive before the debounced session save sees the user's changes.
        Settings.store.set(SessionState(windows: [saved]).stored, forKey: SessionState.key)
        app.newWindow(at: try scratch.folder("Requested"))
        let opened = try #require(app.windows.last)
        #expect(!opened.tab.isSplit && !opened.showInformation && opened.showPlaces)
        #expect(opened.window?.frame.size == window.frame.size && Settings.shared.splitViewOnStartup)
    }

    @Test(arguments: [OpeningRoute.openURLs, .reveal])
    func externalOpensMoveAReusedBrowserToTheInvokingScreen(route: OpeningRoute) async throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        try #require(app.windows.isEmpty)
        defer { app.windows.forEach { $0.window?.close() } }
        let requested = try scratch.folder("Requested"), file = try scratch.file("Requested/item.txt")
        let target = try #require(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)
        let source = NSScreen.screens.first { $0 !== target } ?? target
        Settings.shared.singleWindow = true
        Settings.shared.splitViewOnStartup = false
        let original = try #require(app.newWindow(urls: [scratch.url], on: source, maximized: true))
        Settings.shared.splitViewOnStartup = true
        if route == .reveal { app.reveal([file]) } else { app.application(NSApp, open: [requested]) }
        #expect(app.windows.count == 1 && app.windows.first === original && original.tabs.count == 2)
        #expect(!original.tab.isSplit && original.view.url.path == requested.path)
        #expect(AppDelegate.browserFramesMatch(try #require(original.window).frame, shownMaximizedFrame(on: target)))
        if route == .reveal {
            try #require(await eventually { !original.view.model.isLoading && original.view.model.selection == [file] })
        }
    }

    @Test(arguments: [false, true]) func aFirstWindowUsesTheStartupSplitPreference(split: Bool) throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        try #require(app.windows.isEmpty)
        defer { app.windows.forEach { $0.window?.close() } }
        Settings.shared.splitViewOnStartup = split
        app.newWindow(at: scratch.url)
        #expect(app.windows.last?.tab.isSplit == split)
    }

    @Test func explicitlyRequestedPanesOverrideTheCommonPresentation() throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        try #require(app.windows.isEmpty)
        defer { app.windows.forEach { $0.window?.close() } }
        let right = try scratch.folder("Right")
        Settings.shared.splitViewOnStartup = true
        app.newWindow(at: scratch.url, split: nil)
        #expect(app.windows.last?.tab.isSplit == false)
        app.newWindow(at: scratch.url, split: right)
        #expect(app.windows.last?.tab.secondary?.url.path == right.path)
        app.newWindow(at: scratch.url, split: nil)
        #expect(app.windows.last?.tab.isSplit == false && Settings.shared.splitViewOnStartup)
    }

    @Test func theCommonFactoryPlacesWindowsOnEachDisplayBeforeShowingThem() throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        try #require(app.windows.isEmpty)
        defer { app.windows.forEach { $0.window?.close() } }
        let saved = WindowLayout(tabs: [TabLayout(primary: PaneLayout(url: scratch.url))], maximized: true)
        Settings.store.set(SessionState(windows: [saved]).stored, forKey: SessionState.key)
        for screen in NSScreen.screens {
            let opened = try #require(app.newWindow(urls: [scratch.url], on: screen)), window = try #require(opened.window)
            #expect(AppDelegate.browserFramesMatch(window.frame, shownMaximizedFrame(on: screen)))
            #expect(app.firstShown.last?.frame == opened.captureLayout().frame)
            #expect(window.frameAutosaveName.isEmpty && !opened.shouldCascadeWindows)
            window.close()
        }
    }

    @Test func windowPlacementUsesTheInvokingDisplaysBoundsAndKeepsNormalSizes() {
        let external = NSRect(x: 0, y: 30, width: 2560, height: 1050)
        let laptop = NSRect(x: -1496, y: 28, width: 1496, height: 939)
        let regular = NSRect(x: 300, y: 200, width: 900, height: 600)
        #expect(AppDelegate.browserFrame(external, maximized: true, on: laptop) == laptop)
        #expect(AppDelegate.browserFrame(laptop, maximized: true, on: external) == external)
        #expect(AppDelegate.browserFrame(regular, maximized: false, on: external) == regular)
        let moved = AppDelegate.browserFrame(regular, maximized: false, on: laptop)
        #expect(laptop.contains(moved) && moved.size == regular.size)
        let fitted = AppDelegate.browserFrame(external, maximized: false, on: laptop)
        #expect(laptop.contains(fitted) && fitted.size == laptop.size)
    }

    @Test func homeStartupKeepsANormalWindowSizeWithoutReopeningOldTabs() throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        let home = try scratch.folder("Home")
        Settings.shared.startup = .home
        Settings.shared.homeURL = home
        app.newWindow(at: scratch.url)
        defer { app.windows.forEach { $0.window?.close() } }
        let original = try #require(app.windows.last), window = try #require(original.window)
        let screen = try #require(window.screen)
        window.setFrame(NSRect(x: screen.visibleFrame.midX - 450, y: screen.visibleFrame.midY - 300, width: 900, height: 600), display: false)
        original.tab.openSplit(animated: false)
        window.close()
        #expect(SessionState(stored: Settings.store.object(forKey: SessionState.key)).windows.last?.maximized == false)
        app.openInitialWindows([])
        let reopened = try #require(app.windows.last), restored = try #require(reopened.window)
        #expect(reopened.tabs.count == 1 && reopened.tab.isSplit && reopened.view.url.path == home.path)
        #expect(restored.frame.size == NSSize(width: 900, height: 600))
        #expect(restored.screen?.visibleFrame.contains(restored.frame) == true)
    }

    @Test func dockReservationSubtractsOnlyThinEdgeStripsOnTheSameDisplay() {
        let visible = NSRect(x: 0, y: 0, width: 2560, height: 1050)
        let bottom = NSRect(x: 0, y: 0, width: 2560, height: 84)
        let area = AppDelegate.browserWorkArea(visible, reserving: [bottom])
        #expect(area == NSRect(x: 0, y: 84, width: 2560, height: 966))
        #expect(
            AppDelegate.browserWorkArea(visible, reserving: [NSRect(x: 0, y: 1000, width: 2560, height: 50)])
                == NSRect(x: 0, y: 0, width: 2560, height: 1000))
        #expect(
            AppDelegate.browserWorkArea(visible, reserving: [NSRect(x: 0, y: 0, width: 84, height: 1050)])
                == NSRect(x: 84, y: 0, width: 2476, height: 1050))
        #expect(
            AppDelegate.browserWorkArea(visible, reserving: [NSRect(x: 2476, y: 0, width: 84, height: 1050)])
                == NSRect(x: 0, y: 0, width: 2476, height: 1050))
        // Another display, a tooltip, and a floating dock don't reserve an edge of this screen.
        #expect(
            AppDelegate.browserWorkArea(
                visible,
                reserving: [
                    NSRect(x: 2560, y: 16, width: 1496, height: 84), NSRect(x: 20, y: 0, width: 100, height: 40),
                    NSRect(x: 0, y: 100, width: 2560, height: 84),
                ]) == visible)
        // A tiled Settings window belonging to Docky isn't its dock strip.
        #expect(AppDelegate.browserWorkArea(visible, reserving: [NSRect(x: 0, y: 0, width: 1280, height: 1050)]) == visible)
        #expect(AppDelegate.browserWorkArea(visible, reserving: [NSRect(x: 0, y: 0, width: 2560, height: 525)]) == visible)
    }

    @Test func anIconReopenRestoresTheExistingMinimizedWindowWithoutReplacingItsTabs() async throws {
        let scratch = try Scratch(), app = AppDelegate.shared
        app.newWindow(at: scratch.url)
        defer { app.windows.forEach { $0.window?.close() } }
        let wc = try #require(app.windows.last), window = try #require(wc.window)
        let tab = wc.tab
        window.animationBehavior = .none
        window.miniaturize(nil)
        await expectEventually { window.isMiniaturized }
        #expect(!app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true))
        await expectEventually { !window.isMiniaturized && window.isVisible }
        #expect(app.windows.count == 1 && app.windows.first === wc && wc.tab === tab)
    }

    @Test func storedOneLayoutPerWindowAndReadsOlderSessions() throws {
        let session = SessionState(windows: [
            WindowLayout(
                tabs: [
                    TabLayout(primary: PaneLayout(url: url("/tmp/a"), scroll: [0, 840])),
                    TabLayout(primary: pane("/tmp/b"), secondary: pane("/tmp/c"), activeIsSecondary: true, splitFraction: 0.35),
                ], activeTab: 1, panels: PanelLayout(places: false, information: true), frame: [400, 220, 1000, 640]),
            WindowLayout(tabs: [TabLayout(primary: pane("ftp://example.com/pub/"))]),
        ])
        #expect(SessionState(stored: session.stored) == session)
        // A window that can't be read (a newer format) leaves the others.
        var newer = try #require(try JSONSerialization.jsonObject(with: session.stored[0]) as? [String: Any])
        newer["version"] = WindowLayout.currentVersion + 1
        let mixed = [try JSONSerialization.data(withJSONObject: newer), session.stored[1]]
        #expect(SessionState(stored: mixed).windows == [session.windows[1]])

        // What earlier versions saved: tabs, splits, the frame and the active tab; the panels last shown.
        Settings.store.set(true, forKey: "panel.info")
        let old: [[[String: String]]] = [
            [
                ["url": "file:///tmp/a/", "frame": "{{10, 20}, {800, 600}}", "active": "2"], ["split": "file:///tmp/x/"],
                ["url": "file:///tmp/b/", "split": "file:///tmp/c/"],
            ], [],
        ]
        let read = SessionState(stored: old)
        #expect(read.windows.count == 1)
        let w = try #require(read.windows.first)
        // The unreadable second tab is left out; the active one is still the third.
        #expect(w.tabs.map(\.primary.url.lastPathComponent) == ["a", "b"] && w.activeTab == 1)
        #expect(w.tabs[1].secondary?.url.path == "/tmp/c" && !w.tabs[1].activeIsSecondary)
        #expect(w.frame == [10, 20, 800, 600] && w.panels.places && w.panels.information && !w.panels.folders)
        #expect(SessionState(stored: "nonsense").windows.isEmpty && SessionState(stored: nil).windows.isEmpty)
    }

    @Test func goneLocationsAreLeftOutAndNamed() {
        let gone: Set<String> = ["/Volumes/Ejected/Work", "/tmp/deleted"]
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let session = SessionState(windows: [
            WindowLayout(
                tabs: [
                    TabLayout(primary: pane("/tmp/a")), TabLayout(primary: pane("/Volumes/Ejected/Work")),
                    TabLayout(primary: pane("/tmp/b"), secondary: pane("/tmp/deleted"), activeIsSecondary: true, splitFraction: 0.3, linked: true),
                    TabLayout(primary: pane("sftp://offline.example/home/")),
                ], activeTab: 2, frame: [3000, 100, 900, 600]),
            WindowLayout(tabs: [TabLayout(primary: pane("/tmp/deleted"))], frame: [100, 100, 900, 600]),
        ])
        let (kept, missing) = session.available(exists: { !gone.contains($0.path) }, screens: [screen])
        // The ejected disk's tab closes, the deleted split side closes, the offline server stays (it says so itself).
        #expect(kept.windows.count == 1)
        let w = kept.windows[0]
        #expect(w.tabs.map(\.primary.url.lastPathComponent) == ["a", "b", "home"])
        #expect(w.tabs[1].secondary == nil && !w.tabs[1].activeIsSecondary && !w.tabs[1].linked)
        // The active tab is still the one that was active; a frame on a display that's gone isn't kept.
        #expect(w.activeTab == 1 && w.frame == nil)
        #expect(missing == ["Work", "deleted", "deleted"])
        #expect(SessionState.missingMessage(["Work"]) == "“Work” is no longer available, so it wasn't reopened.")
        #expect(SessionState.missingMessage(missing)?.hasPrefix("3 folders") == true && SessionState.missingMessage([]) == nil)
        #expect(SessionState.exists(URL(string: "ftp://example.com/")!) && !SessionState.exists(url("/nonexistent/\(UUID())")))
    }

    @Test(arguments: [false, true]) func missingPrimaryKeepsTheSurvivingSplitAndTabSelection(activeRight: Bool) throws {
        var right = pane("sftp://offline.example/work/")
        right.scroll = [10, 250]
        right.filterBarShown = true
        let tabs = [
            TabLayout(primary: pane("/tmp/first")),
            TabLayout(primary: pane("/gone/left"), secondary: pane("/gone/right")),
            TabLayout(primary: pane("/gone/disk"), secondary: right, activeIsSecondary: activeRight, splitFraction: 0.4, title: "Work", linked: true),
            TabLayout(primary: pane("/tmp/last")),
        ]
        let session = SessionState(windows: [WindowLayout(tabs: tabs, activeTab: 2), WindowLayout(tabs: tabs, activeTab: 3)])
        let (kept, missing) = session.available(exists: { !$0.path.hasPrefix("/gone/") }, screens: [])
        #expect(missing == ["left", "right", "disk", "left", "right", "disk"])
        #expect(kept.windows.map(\.activeTab) == [1, 2])
        for window in kept.windows {
            #expect(window.tabs == [tabs[0], TabLayout(primary: right, title: "Work"), tabs[3]])
        }
    }

    enum FramePosition: CaseIterable { case original, inside, offEdge }

    @Test(arguments: FramePosition.allCases) func aWindowComesBackAsItWasBeforeItIsShown(position: FramePosition) async throws {
        let screen = try #require(NSScreen.screens.first)
        let visible = screen.visibleFrame
        let savedFrame: NSRect
        switch position {
        case .original: savedFrame = NSRect(x: 300, y: 200, width: 900, height: 600)
        case .inside:
            let size = NSSize(width: min(900, visible.width), height: min(600, visible.height))
            savedFrame = NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
        case .offEdge: savedFrame = NSRect(x: visible.maxX - 450, y: visible.maxY - 300, width: 900, height: 600)
        }
        let s = try Scratch()
        let big = try s.folder("Big"), left = try s.folder("Left"), right = try s.folder("Right")
        for i in 0..<300 { _ = try s.file("Big/file \(i).txt") }
        Settings.shared.homeURL = try s.folder("Home")
        var details = ViewStyleStore().style(for: big)
        details.mode = .details
        let layout = WindowLayout(
            tabs: [
                TabLayout(primary: PaneLayout(url: big, props: details, scroll: [0, 1200])),
                TabLayout(primary: PaneLayout(url: left), secondary: PaneLayout(url: right), activeIsSecondary: true, splitFraction: 0.3),
            ], activeTab: 1, panels: PanelLayout(places: false, information: true),
            frame: [savedFrame.minX, savedFrame.minY, savedFrame.width, savedFrame.height].map(Double.init))
        Settings.store.set(SessionState(windows: [layout]).stored, forKey: SessionState.key)
        let before = AppDelegate.shared.windows.count
        #expect(AppDelegate.shared.restoreSession())
        defer { AppDelegate.shared.windows.dropFirst(before).forEach { $0.window?.close() } }
        let wc = try #require(AppDelegate.shared.windows.last)
        #expect(AppDelegate.shared.windows.count == before + 1)
        // A restore is under way until its windows have settled: a launch that dies meanwhile doesn't try again.
        #expect(Settings.store.bool(forKey: AppDelegate.restoringKey))
        // Shown as it was, and only so: the frame, the split tab with its right side active, the panels.
        #expect(AppDelegate.shared.firstShown.last?.tabs.map(\.primary.url.lastPathComponent) == ["Big", "Left"])
        let window = try #require(wc.window)
        // AppKit constrains the saved frame, including adjustments made by setFrame itself. An independent native
        // window is the screen-dependent oracle; it never reads or restores a Porpoise session.
        let reference = NSWindow(contentRect: .zero, styleMask: window.styleMask, backing: .buffered, defer: false)
        reference.isReleasedWhenClosed = false
        defer { reference.close() }
        reference.minSize = window.minSize
        reference.setFrame(reference.constrainFrameRect(savedFrame, to: screen), display: false)
        let expectedFrame = reference.frame
        if position == .offEdge { #expect(expectedFrame != savedFrame, "the off-edge case must exercise AppKit's screen constraint") }
        #expect(window.frame == expectedFrame)
        #expect(
            AppDelegate.shared.firstShown.last?.frame
                == [expectedFrame.minX, expectedFrame.minY, expectedFrame.width, expectedFrame.height].map(Double.init))
        #expect(wc.current == 1 && wc.tab.activeIsSecondary && abs(wc.tab.splitShare - 0.3) < 0.001)
        #expect(wc.showInformation && !wc.showPlaces && !wc.showFolders)
        #expect(wc.view.url.path == right.path)
        // The tab in the background is in Details, scrolled where it was.
        wc.showTab(0)
        await expectEventually { wc.view.list.visibleRect.minY == 1200 }
        #expect(wc.view.model.props.mode == .details && wc.captureLayout().tabs[0].primary.scroll == [0, 1200])
    }

    @Test func aRestoreThatDiedIsNotTriedAgain() {
        Settings.store.set(SessionState(windows: [WindowLayout(tabs: [TabLayout(primary: pane("/tmp"))])]).stored, forKey: SessionState.key)
        Settings.store.set(true, forKey: AppDelegate.restoringKey)
        let before = AppDelegate.shared.windows.count
        #expect(!AppDelegate.shared.restoreSession())
        #expect(AppDelegate.shared.windows.count == before && !Settings.store.bool(forKey: AppDelegate.restoringKey))
    }

    @Test func changesAreSavedWithinMomentsWithoutQuitting() async throws {
        let s = try Scratch()
        Settings.store.removeObject(forKey: SessionState.key)
        AppDelegate.shared.newWindow(at: s.url)
        let wc = try #require(AppDelegate.shared.windows.last)
        defer { wc.window?.close() }
        wc.addTab(url: try s.folder("Second"))
        // A burst of changes saves once, never later than the delay after the first.
        for _ in 0..<5 { AppDelegate.shared.sessionChanged() }
        await expectEventually(timeout: AppDelegate.sessionSaveDelay + 3) {
            SessionState(stored: Settings.store.object(forKey: SessionState.key)).windows.last?.tabs.count == 2
        }
    }
}

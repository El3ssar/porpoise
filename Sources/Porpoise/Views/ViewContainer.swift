import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

@MainActor protocol ViewContainerDelegate: AnyObject {
    func containerDidBecomeActive(_ c: ViewContainer)
    func containerDidChangeURL(_ c: ViewContainer)
    func containerSelectionChanged(_ c: ViewContainer)
    func container(_ c: ViewContainer, open items: [FileItem], inNewTab: Bool)
    func container(_ c: ViewContainer, menuFor item: FileItem?) -> NSMenu?
    func container(_ c: ViewContainer, drop urls: [URL], onto folder: URL, operation: NSDragOperation)
    func container(_ c: ViewContainer, rename item: FileItem, to name: String)
    func container(_ c: ViewContainer, middleClicked item: FileItem)
    func containerAirDropPeer(_ c: ViewContainer) -> ViewContainer?
    func container(_ c: ViewContainer, shareWithAirDrop urls: [URL], from anchor: NSView)
    func containerQuickLook(_ c: ViewContainer)
    /// The search bar was shown or hidden (the toolbar's Search button follows it).
    func containerSearchVisibilityChanged(_ c: ViewContainer)
}

extension ViewContainerDelegate {
    func containerAirDropPeer(_ c: ViewContainer) -> ViewContainer? { nil }
    func container(_ c: ViewContainer, shareWithAirDrop urls: [URL], from anchor: NSView) {}
}

/// Dolphin's DolphinViewContainer: one view with its history, filter bar, search bar and status bar.
final class ViewContainer: NSView, ItemListViewDelegate, FilterBarDelegate, SearchBarDelegate {
    // A request for the top can be a no-op at either entry point. The document
    // can defer scrolling during compact layout, and callers can scroll the clip directly.
    private final class PaneList: ItemListView {
        override func scroll(_ point: NSPoint) {
            (delegate as? ViewContainer)?.requestedOrigin(point)
            super.scroll(point)
        }
    }

    private final class PaneClip: NSClipView {
        weak var pane: ViewContainer?

        override func scroll(to newOrigin: NSPoint) {
            pane?.requestedOrigin(newOrigin)
            super.scroll(to: newOrigin)
        }
    }

    weak var delegate: ViewContainerDelegate?
    let model: DirectoryModel
    let list: ItemListView
    let scroll = NestedScrollView()
    let header = DetailsHeaderView()
    let statusBar = StatusBarView()
    let filterBar = FilterBar()
    let searchBar = SearchBar()
    let messageBar = MessageBar()
    /// The folder's rows changed (the object is the container): what shows its items can catch up.
    static let listingReloaded = Notification.Name("PorpoiseListingReloaded")
    /// What the list says when it shows nothing: empty, still loading, or why it failed and what to do.
    let listState = ListStateView()
    /// The search that last finished failed, in its own words ("Nothing found" would be wrong then).
    private var searchError: String?
    /// Items the message bar says went to a cloud Trash (its Undo); Edit › Undo of them clears the message.
    var cloudTrashNotice: Set<URL> = []
    /// The account whose offline message shows (it goes, and the folder is read again, when the account is back).
    var offlineNotice: String?
    var reconnectReload: ((URL) -> Void)?
    var reconnectVisit: (location: URL, account: String)?
    var shareOperations = FileOperationsController.shared
    var mountEffects: NetworkMounts.Effects?
    /// The cloud service's search running for the search bar (in a cloud folder).
    private(set) var cloudSearch: CloudSearch?
    var driveReloadPending: Int?
    /// A saved listing shows while the service is asked again, for long enough to say so ("Updating…"): a quick
    /// answer changes nothing in the status bar.
    private var showsUpdating = false
    private var refreshCheck: DispatchWorkItem?

    private func noteRefreshing() {
        refreshCheck?.cancel()
        guard model.isRefreshing else { showsUpdating = false; return }
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.model.isRefreshing else { return }
            self.showsUpdating = true
            self.updateStatus()
        }
        refreshCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
    }
    let selectionTop = SelectionTopBar()
    let selectionBottom = SelectionBottomBar()
    var preservesMissingLocation = false
    private(set) var historyTraversal = 0
    var selectionMode = false {
        didSet {
            selectionTop.isHidden = !selectionMode
            selectionBottom.isHidden = !selectionMode
            list.selectionModeActive = selectionMode
            if !selectionMode { selectionTop.prompt = nil }
            needsLayout = true
        }
    }
    var history: NavigationHistory
    var isActive = true {
        didSet {
            list.isActiveView = isActive
            columnBrowser?.shareLook()
            needsDisplay = true
        }
    }
    /// Column view's columns, while the pane shows them (`ViewContainer+Columns`).
    var columnBrowser: ColumnBrowserView?
    /// A share asked for when the pane had been sent somewhere `asked` times was mounted (or not): the pane goes
    /// there (`go`) or shows the error, unless it was sent elsewhere meanwhile; then it stays where it is, and can
    /// still go to the share from its message bar.
    func mounted(_ result: Result<URL, Error>, asked: Int, go: (ViewContainer, URL) -> Void) {
        switch result {
        case .success(let local) where navigations == asked: go(self, local)
        case .success(let local):
            messageBar.show("“\(local.lastPathComponent)” is connected.", error: false, action: "Open") { [weak self] in self?.setURL(local) }
        case .failure(let e) where navigations == asked: messageBar.show(e.localizedDescription, error: true)
        case .failure: return
        }
        needsLayout = true
    }

    /// The browser window in front (the main one, even while a panel or another kind of window is key).
    nonisolated(unsafe) static var frontBrowserWindow: () -> NSWindow? = {
        frontBrowser(main: NSApp.mainWindow, ordered: NSApp.orderedWindows, all: AppDelegate.shared.windows.compactMap(\.window))
    }

    /// The main window if it's a browser, else the frontmost browser on screen; with none on screen (every one
    /// minimised or on another Space), the first one, so a message isn't lost.
    static func frontBrowser(main: NSWindow?, ordered: [NSWindow], all: [NSWindow]) -> NSWindow? {
        if let main, main.windowController is MainWindowController { return main }
        return ordered.first { $0.windowController is MainWindowController } ?? all.first
    }

    /// How many times the pane was sent somewhere: work that ends later (mounting a share, extracting an archive)
    /// goes there only if the pane wasn't sent elsewhere since.
    private(set) var navigations = 0
    /// Column view's columns at each history entry (by its index), for Back and Forward.
    var columnSnapshots: [Int: ColumnBrowserView.Snapshot] = [:]
    // Column view's → sets this after setURL returns. A synchronous empty
    // listing is already finished and must not arm a future reload.
    private var firstRowRequest: (navigation: Int, mode: ViewMode, intent: UInt64)?
    var selectsFirstOnLoad: Bool {
        get {
            guard let request = firstRowRequest else { return false }
            return request.navigation == navigations && request.mode == model.props.mode
                && request.intent == model.selectionIntentRevision
        }
        set {
            firstRowRequest =
                newValue && (model.isLoading || model.isRefreshing)
                ? (navigations, model.props.mode, model.selectionIntentRevision) : nil
        }
    }
    /// Split view: a 2 pt accent line along the top of the active pane, so which side keys and menus act on is plain
    /// at a glance (the tab sets it; one pane alone has none).
    var showsActiveEdge = false { didSet { activeEdge.isHidden = !showsActiveEdge } }
    private let activeEdge = NSView()
    private var hoverItem: FileItem?
    private var searchQuery: SearchRunner?
    private var searchState = PaneSearchState()
    /// Which search is running: results of an earlier one (stopped, or replaced) are dropped when they land.
    var searchGeneration: Int { searchState.version.generation }
    #if PORPOISE_TEST_HOOKS
    /// Select an isolated search backend in integration tests, before the real runner starts.
    var receivedSearchForTesting: ((SearchRunner, [FileItem], Bool) -> Void)?
    var willSortSearchForTesting: (([FileItem]) -> Void)?
    var beforeSearchCommitForTesting: (([FileItem]) -> Void)?
    var didSearchCommitForTesting: (([FileItem]) -> Void)?
    var configureSearchForTesting: ((SearchRunner) -> Void)?
    var startCloudSearchForTesting: ((CloudSearch) -> Void)?
    #endif
    private var observers: [NSObjectProtocol] = []
    /// The list is laid out again only when its scroll view changes size (layout() also runs for status bar text).
    private var laidOutScrollSize: NSSize?
    /// Free space of the shown volume, re-read at most every few seconds (`updateStatus` runs on every hover).
    private var capacityCache = VolumeCapacityCache()

    var url: URL { model.location }

    /// The Applications folder as an app library (created the first time it's shown).
    private(set) var apps: AppsView?
    private(set) var airDropPage: AirDropPage?
    private var previousAirDropSelection: [URL] = []
    private var airDropVisit = UUID()
    private var airDropValidation: Task<Void, Never>?
    private var airDropSendCheck: Task<Void, Never>?
    nonisolated private static func airDropFilesExist(_ urls: [URL], priority: TaskPriority) async -> Bool {
        let check = Task.detached(priority: priority) {
            urls.allSatisfy { !Task.isCancelled && (!$0.isFileURL || FileManager.default.fileExists(atPath: $0.path)) }
        }
        return await withTaskCancellationHandler {
            await check.value
        } onCancel: {
            check.cancel()
        }
    }
    private func validatePreviousAirDropSelection() {
        guard showsAirDrop, !previousAirDropSelection.isEmpty else { return }
        let urls = previousAirDropSelection, visit = airDropVisit
        airDropValidation?.cancel()
        airDropValidation = Task { [weak self] in
            let exists = await Self.airDropFilesExist(urls, priority: .utility)
            guard !Task.isCancelled, let self, self.airDropVisit == visit else { return }
            if !exists { self.previousAirDropSelection = []; self.airDropPage?.refreshSelection() }
        }
    }
    func sendAirDrop(_ urls: [URL], from anchor: NSView, using share: (([URL], NSView) -> Void)? = nil) {
        let visit = airDropVisit
        airDropPage?.selectionAllowed = false; airDropPage?.refreshSelection()
        airDropSendCheck?.cancel()
        airDropSendCheck = Task { [weak self, weak anchor] in
            let exists = await Self.airDropFilesExist(urls, priority: .userInitiated)
            guard !Task.isCancelled, let self, let anchor, self.showsAirDrop, self.airDropVisit == visit, anchor.window?.isVisible == true else {
                return
            }
            guard exists else {
                self.previousAirDropSelection = []
                self.airDropPage?.refreshSelection()
                self.messageBar.show("The selection is no longer available. Choose files again. Nothing was shared.", error: true)
                self.needsLayout = true
                return
            }
            self.airDropPage?.selectionAllowed = true; self.airDropPage?.refreshSelection()
            if let share { share(urls, anchor) } else { self.delegate?.container(self, shareWithAirDrop: urls, from: anchor) }
        }
    }
    var showsAirDrop: Bool { LocationKind.of(url) == .airDrop }
    func refreshAirDropSelection() {
        airDropPage?.selectionAllowed = true
        airDropPage?.refreshSelection()
    }
    private func airDropSelection() -> [URL] {
        if let peer = delegate?.containerAirDropPeer(self), !peer.model.selection.isEmpty { return peer.model.selectedItems.map(\.url) }
        return previousAirDropSelection
    }
    var showsApps: Bool { model.appLibraryPresentationEnabled && AppLibrary.isActive(for: url) && !model.isSearching }
    /// What the zoom (slider, Cmd+= / Cmd+-, the View menu) acts on: the app library when it shows, else the list.
    var zoomView: ZoomableView { showsApps ? apps?.grid ?? list : list }

    /// `loadsWhenShown`: list the folder only once the pane is in a window (a workspace's tab on a server connects
    /// when it's opened, not all at once).
    init(url: URL, loadsWhenShown: Bool = false, workspaceNotifications: NotificationCenter? = nil) {
        self.workspaceNotifications = workspaceNotifications ?? NSWorkspace.shared.notificationCenter
        waitsToLoad = loadsWhenShown
        model = DirectoryModel(location: url)
        list = PaneList(model: model)
        history = NavigationHistory(start: url)
        super.init(frame: .zero)
        DesignStyle.stylePane(self)
        clipsToBounds = true
        list.delegate = self
        let clip = PaneClip(frame: scroll.contentView.frame)
        clip.pane = self
        scroll.contentView = clip
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.viewBackground
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.horizontalScrollElasticity = .automatic
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(liveScroll), name: NSScrollView.didLiveScrollNotification, object: scroll)
        header.list = list
        filterBar.delegate = self
        filterBar.isHidden = !Settings.shared.showFilterBarOnStartup
        searchBar.delegate = self
        searchBar.isHidden = true
        messageBar.isHidden = true
        messageBar.onDismiss = { [weak self] in self?.needsLayout = true }
        statusBar.onZoom = { [weak self] level in
            self?.zoomView.previewZoom(ZoomLevels.size(forContinuousLevel: level), anchor: nil, commitAfter: 0.6)
        }
        statusBar.onZoomCommit = { [weak self] in self?.zoomView.commitZoom() }
        statusBar.onDiskClick = { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.open(Self.storagePage(for: self.url))
        }
        for v in [scroll, listState, header, searchBar, messageBar, selectionTop, selectionBottom, filterBar, statusBar] as [NSView] {
            addSubview(v)
        }
        activeEdge.wantsLayer = true
        activeEdge.isHidden = true
        activeEdge.setAccessibilityElement(false)
        Theme.whenChanged(activeEdge) { [weak self] in self?.activeEdge.layer?.backgroundColor = Theme.accent.cgColor }
        addSubview(activeEdge)
        listState.isHidden = true
        listState.onAction = { [weak self] action in self?.perform(action) }
        list.onZoomPreview = { [weak self] size in
            self?.statusBar.zoomLevel = ZoomLevels.continuousLevel(for: size)
        }
        selectionTop.isHidden = true
        selectionBottom.isHidden = true
        selectionTop.onExit = { [weak self] in self?.selectionMode = false }
        selectionBottom.actions = [
            ("Copy", "edit-copy", #selector(MainWindowController.copy(_:))),
            ("Cut", "edit-cut", #selector(MainWindowController.cut(_:))),
            ("Move to Trash", "user-trash", #selector(MainWindowController.moveToTrash(_:))),
            ("Rename", "edit-rename", #selector(MainWindowController.renameItem(_:))),
            ("Duplicate", "edit-duplicate", #selector(MainWindowController.duplicateItem(_:))),
            ("Copy Location", "link", #selector(MainWindowController.copyLocation(_:))),
            ("Get Info", "document-properties", #selector(MainWindowController.properties(_:))),
        ]

        model.onChange = { [weak self] in
            guard let self else { return }
            self.modelChanged()
            // Rows rebuilt (a listing, or a watched change applied): what shows an item can catch up.
            NotificationCenter.default.post(name: Self.listingReloaded, object: self)
        }
        model.onIncomingProgressChanged = { [weak self] in
            self?.list.redrawIncomingProgress()
        }
        model.onRemoteUpdate = { [weak self] apply in
            guard let self else { return apply() }
            self.animatingRemoteChange(apply)
        }
        model.onMetadataLoaded = { [weak self] in
            guard let self else { return }
            if self.model.props.roles(for: .compact).contains(.tags) { self.list.invalidateCompactMetadata() }
            // A Tags column or label sizes itself to the tags just read.
            if self.model.props.roles(for: self.model.props.mode).contains(.tags) { self.list.relayout() } else { self.list.needsDisplay = true }
        }
        model.onSelectionChanged = { [weak self] in
            guard let self else { return }
            self.list.needsDisplay = true
            self.list.accessibilitySelectionChanged()
            self.apps?.grid.needsDisplay = true
            self.updateStatus()
            self.selectionBottom.enabled = !self.model.selection.isEmpty
            self.columnBrowser?.syncAfter()
            self.delegate?.containerSelectionChanged(self)
        }
        model.onPropsChanged = { [weak self] in
            guard let self else { return }
            // Switching back before delivery must not revive the request.
            if let request = self.firstRowRequest, request.mode != self.model.props.mode {
                self.firstRowRequest = nil
            }
            self.layoutSubtreeIfNeeded()
            self.layout()  // now: the Details header comes or goes, which resizes the scroll view
            self.list.relayout()
            self.columnBrowser?.shareLook()
            // Keep the current item in view across mode changes (Dolphin does); a zoom keeps its own position.
            // A listing can also apply its own style while a visit is pending.
            // setMode handles an explicit change before updating the properties.
            if !self.list.committingZoom, !self.restoringVisitScroll {
                if let c = self.model.currentURL ?? self.model.selection.first ?? self.modeAnchor, let i = self.model.index(of: c) {
                    self.list.scrollToItem(i)
                } else {
                    self.list.scroll(.zero)
                }
            }
            self.updateStatus()
        }
        model.onLoaded = { [weak self] in
            guard let self else { return }
            let navigation = self.navigations
            self.list.transitions.itemsDelivered(loading: false)
            self.noteRefreshing()
            self.updateStatus()
            if let once = self.onNextLoad {
                self.onNextLoad = nil
                once()
            }
            // A synchronous callback may have started a different visit.
            guard navigation == self.navigations else { return }
            // The folder shown was moved or deleted: go to the nearest one left, as Dolphin does.
            if self.model.locationVanished && !self.preservesMissingLocation {
                let gone = self.model.location
                self.setURL(DirectoryModel.nearestExisting(gone))
                self.messageBar.show("“\(gone.lastPathComponent)” was moved or deleted.", error: false)
                return
            }
            if PlacesModel.isCloud(self.model.location) {
                self.showCloudState()
            } else if let e = self.model.loadError {
                // With nothing listed, the list itself says what happened (`listState`); this is a failure after some.
                if !self.model.rows.isEmpty || e.localizedCaseInsensitiveContains("offline") { self.messageBar.show(e, error: true) }
            } else if self.messageBar.text.hasPrefix("This share is offline.") {
                self.messageBar.dismiss()
            } else if self.model.location.scheme == "network" {
                // Local Network is asked for here, at the first visit, rather than at first launch.
                SystemIntegration.FirstNeed.localNetwork { [weak self] in
                    self?.messageBar.show(
                        "Porpoise isn't allowed to look for servers on your network.", error: false, action: "Open Local Network Settings…"
                    ) { SystemIntegration.openPrivacyPane("Privacy_LocalNetwork") }
                }
            }
            // A folder load can finish after the list has switched to search
            // results. Even a matching URL then belongs to a different list.
            guard !self.model.isSearching else { return }
            // Match synchronous Back: reveal the child first, then apply the
            // saved column range. Validate intent before our own child selection
            // advances it. An unrelated pending selection takes precedence.
            let columns = self.pendingSelect == self.pendingVisitChild ? self.currentColumnSelection : nil
            self.pendingColumnSelection = nil
            self.restoreVisit()
            guard navigation == self.navigations, !self.model.isSearching else { return }
            if let columns, columns.mode == self.model.props.mode {
                columns.browser?.restoreSelection(columns.snapshot)
            }
            if let selection = self.pendingAutomationSelection, selection.folder == self.url {
                self.model.selection = selection.paths
                self.pendingAutomationSelection = nil
            }
            if let r = self.pendingRename, let i = self.model.index(of: self.listedURL(matching: r.url)) {
                self.pendingRename = nil
                if self.window?.firstResponder === self.list, self.list.userActions == r.userActions {
                    self.list.beginRename(self.model.rows[i].item.url)
                }
            }
            guard navigation == self.navigations else { return }
            if self.selectsFirstOnLoad, self.model.selection.isEmpty, let first = self.model.rows.first {
                self.firstRowRequest = nil
                self.list.select(first.item.url)
            } else if !self.model.isRefreshing {
                self.firstRowRequest = nil
            }
        }
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: DirectoryModel.gitStatusChanged, object: model, queue: .main) { [weak self] _ in self?.updateStatus() })
        observers.append(
            center.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
                // This observer has always treated malformed payloads as a full refresh.
                self?.settingsChanged(SettingsChange(n) ?? .all)
            })
        observers.append(
            center.addObserver(forName: StatusCenter.message, object: nil, queue: .main) { [weak self] n in
                // Only the pane the person is looking at: the active one of the front browser window's tab.
                guard let self, self.isActive, let w = self.window, w === Self.frontBrowserWindow(), !self.isHiddenOrHasHiddenAncestor,
                    let text = n.object as? String
                else { return }
                if n.userInfo?["error"] != nil {
                    self.messageBar.show(text, error: true); self.needsLayout = true
                } else {
                    self.statusBar.showMessage(text)
                }
            })
        observers.append(
            center.addObserver(forName: NetworkBrowser.changed, object: nil, queue: .main) { [weak self] _ in
                if self?.url.scheme == "network" { self?.model.reload() }
            })
        observers.append(
            center.addObserver(forName: CloudAccounts.changed, object: nil, queue: .main) { [weak self] _ in self?.cloudAccountsChanged() })
        observers.append(
            center.addObserver(forName: CloudEditing.changed, object: nil, queue: .main) { [weak self] _ in
                guard let self, PlacesModel.isCloud(self.model.location) || self.model.isSearching else { return }
                self.list.needsDisplay = true
                self.updateStatus()
            })
        observers.append(
            center.addObserver(forName: CloudOfflineHub.changed, object: nil, queue: .main) { [weak self] _ in
                // Badges come from memory: a redraw shows the new states and progress.
                guard let self, PlacesModel.isCloud(self.model.location) || self.model.isSearching else { return }
                self.list.needsDisplay = true
                self.updateStatus()
            })
        observers.append(
            center.addObserver(forName: CloudAccounts.remoteChanged, object: nil, queue: .main) { [weak self] n in
                guard let self, let id = n.object as? String else { return }
                self.driveChanged(account: id)
            })
        observers.append(
            center.addObserver(forName: CloudAccounts.changeReverted, object: nil, queue: .main) { [weak self] n in
                guard let self, let urls = n.object as? [URL], !urls.isEmpty else { return }
                if !self.cloudTrashNotice.isEmpty, self.cloudTrashNotice == Set(urls) {
                    self.cloudTrashNotice = []
                    self.messageBar.dismiss()
                    // Back from the Trash: selected, as Finder does.
                    if n.userInfo?["kind"] as? String == "trashed" { self.pendingSelect = urls[0]; self.model.selection = Set(urls) }
                }
            })
        observers.append(
            center.addObserver(forName: FileOperationsController.foldersChanged, object: nil, queue: .main) { [weak self] n in
                guard let self, let paths = n.userInfo?["paths"] as? Set<String> else { return }
                if self.showsAirDrop { self.validatePreviousAirDropSelection() }
                let mine = ([self.model.location] + Array(self.model.expanded)).map {
                    $0.isFileURL ? FilePath.canonical($0.path) : $0.path
                }
                let appRoots = self.showsApps ? AppLibrary.roots.map { FilePath.canonical($0.path) } : []
                if (mine + appRoots).contains(where: paths.contains) || self.model.isSearching { self.model.reload() }
            })
        statusBar.mode = Settings.shared.statusBarMode
        if !waitsToLoad { model.reload() }
    }

    /// Not listed yet: the pane lists its folder when it's first shown.
    private(set) var waitsToLoad: Bool

    private var mountObservers: [NSObjectProtocol] = []
    private let workspaceNotifications: NotificationCenter

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if waitsToLoad, window != nil {
            waitsToLoad = false
            model.reload()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        searchQuery?.stop()
        cloudSearch?.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        mountObservers.forEach(workspaceNotifications.removeObserver)
    }

    override var isFlipped: Bool { true }

    /// Item to select once the folder has loaded (e.g. the folder we came from after "Up").
    var pendingAutomationSelection: (folder: URL, paths: Set<URL>)?
    var pendingSelect: URL?
    /// Item to rename once a load lists it (a new copy or folder), unless the list has lost focus or been used
    /// (`userActions` then) by then; going elsewhere first forgets it.
    var pendingRename: (url: URL, userActions: Int)?
    /// Counts the folders gone to: a command finishing later can tell the pane went elsewhere meanwhile, even back.
    private(set) var visits = 0

    /// The listed URL for `u`, even when the paths differ by a symlink (/tmp vs /private/tmp): such an item is
    /// matched by name when its parent resolves to the shown folder.
    private func listedURL(matching u: URL) -> URL {
        if let i = model.index(of: u) { return model.rows[i].item.url }
        guard u.isFileURL, model.location.isFileURL,
            u.deletingLastPathComponent().resolvingSymlinksInPath() == model.location.resolvingSymlinksInPath()
        else { return u }
        return model.rows.first { $0.depth == 0 && $0.item.name == u.lastPathComponent }?.item.url ?? u
    }

    // MARK: Layout (Dolphin's grid rows: search, message, view, filter, status)

    override func layout() {
        super.layout()
        activeEdge.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 2)
        if subviews.last !== activeEdge { addSubview(activeEdge, positioned: .above, relativeTo: nil) }
        var y: CGFloat = 0
        var bottom = bounds.height
        if !searchBar.isHidden {
            searchBar.frame = CGRect(x: 0, y: y, width: bounds.width, height: searchBar.preferredHeight)
            y += searchBar.preferredHeight
        }
        if !messageBar.isHidden {
            let height = messageBar.preferredHeight(for: bounds.width)
            messageBar.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
        if selectionMode {
            selectionTop.frame = CGRect(x: 0, y: y, width: bounds.width, height: 38)
            y += 38
        }
        let statusMode: StatusBarMode = showsAirDrop && DesignStyle.option("status", "full") == "minimal" ? .disabled : Settings.shared.statusBarMode
        if statusMode == .fullWidth {
            statusBar.isHidden = false
            statusBar.frame = CGRect(x: 0, y: bottom - StatusBarView.height, width: bounds.width, height: StatusBarView.height)
            bottom -= StatusBarView.height
        }
        if selectionMode {
            selectionBottom.frame = CGRect(x: 0, y: bottom - 40, width: bounds.width, height: 40)
            bottom -= 40
        }
        if !filterBar.isHidden {
            let height = filterBar.preferredHeight
            filterBar.frame = CGRect(x: 0, y: bottom - height, width: bounds.width, height: height)
            bottom -= height
        }
        let airDropHadFocus =
            airDropPage.map { page in
                (window?.firstResponder as? NSView)?.isDescendant(of: page) == true
            } ?? false
        airDropPage?.isHidden = !showsAirDrop
        if showsAirDrop {
            if airDropPage == nil {
                let page = AirDropPage(frame: .zero)
                page.selection = { [weak self] in self?.airDropSelection() ?? [] }
                page.selectionAvailable = { [weak self] in
                    guard let self else { return false }
                    return self.delegate?.containerAirDropPeer(self)?.model.selection.isEmpty == false || !self.previousAirDropSelection.isEmpty
                }
                page.onActivate = { [weak self] in
                    guard let self else { return }
                    self.delegate?.containerDidBecomeActive(self)
                }
                page.onSend = { [weak self] urls, anchor in
                    guard let self else { return }
                    self.sendAirDrop(urls, from: anchor)
                }
                addSubview(page, positioned: .above, relativeTo: scroll)
                airDropPage = page
            }
            layoutColumns(in: .zero)
            scroll.isHidden = true; header.isHidden = true; apps?.isHidden = true; listState.show(nil)
            if !filterBar.isHidden { bottom += filterBar.preferredHeight; filterBar.frame.origin.y = bounds.height }
            airDropPage?.isHidden = false
            airDropPage?.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bottom - y))
            list.focusRedirect = airDropPage?.chooseButton
            airDropPage?.refreshSelection()
            if window?.firstResponder === list { window?.makeFirstResponder(airDropPage?.chooseButton) }
            layoutStatusBar(bottom: bottom, mode: statusMode)
            return
        }
        if airDropHadFocus { window?.makeFirstResponder(list) }
        // Applications: the app library takes the place of the list (and of the filter bar: it has its own search).
        if showsApps {
            if apps == nil {
                let a = AppsView(model: model)
                a.host = self
                a.onShowFiles = { [weak self] in self?.setMode(.details) }
                a.grid.onZoomPreview = { [weak self] size in self?.statusBar.zoomLevel = ZoomLevels.continuousLevel(for: size) }
                addSubview(a, positioned: .above, relativeTo: scroll)
                apps = a
            }
            // Hiding the focused list would hand focus to the next view (Places): give it to the grid instead.
            let listHadFocus = window?.firstResponder === list
            layoutColumns(in: .zero)
            apps?.isHidden = false
            scroll.isHidden = true
            header.isHidden = true
            if !filterBar.isHidden { bottom += filterBar.preferredHeight; filterBar.frame.origin.y = bounds.height }
            apps?.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bottom - y))
            list.focusRedirect = apps?.grid
            if listHadFocus || window?.firstResponder === list { window?.makeFirstResponder(apps?.grid) }
            layoutStatusBar(bottom: bottom, mode: statusMode)
            return
        }
        let appsHadFocus = apps.map { a in MainWindowController.focusedView(window?.firstResponder)?.isDescendant(of: a) ?? false } ?? false
        apps?.isHidden = true
        scroll.isHidden = false
        list.focusRedirect = nil
        if appsHadFocus { window?.makeFirstResponder(list) }
        let showHeader = model.props.mode == .details && !(searchBar.inToolbar && listState.showsEmptySearch)
        header.isHidden = !showHeader
        if showHeader {
            header.frame = CGRect(x: 0, y: y, width: bounds.width, height: ItemListView.headerHeight)
            y += ItemListView.headerHeight
        }
        let viewFrame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bottom - y))
        withoutScrollInput {
            // Column layout also resizes the focused pane's scroll view.
            layoutColumns(in: viewFrame)
            if columnBrowser == nil {
                scroll.frame = viewFrame
                listState.frame = viewFrame
            }
            if scroll.frame.size != laidOutScrollSize {
                laidOutScrollSize = scroll.frame.size
                list.transitions.resized()
            }
        }
        header.needsDisplay = true
        layoutStatusBar(bottom: bottom, mode: statusMode)
    }

    /// The small (floating) and hidden status bar styles; the full-width one is laid out with the rows.
    private func layoutStatusBar(bottom: CGFloat, mode: StatusBarMode) {
        if mode == .small {
            let w = min(statusBar.smallWidth, bounds.width * 0.7)
            statusBar.isHidden = statusBar.displayText.isEmpty && statusBar.progress == nil
            statusBar.frame = CGRect(x: 0, y: bottom - 26, width: w, height: 26)
        } else if mode == .disabled {
            statusBar.isHidden = true
        }
    }

    private var acceptsScrollInput: Bool {
        !ignoringScrollInput && !list.isComputingLayout && !list.committingZoom && !model.rows.isEmpty
    }

    private func requestedOrigin(_ origin: CGPoint) {
        // A short Compact batch can clamp even a nonzero request to the left edge.
        // For vertical lists, scrolled() observes movement except a no-op at the top.
        guard list.mode == .compact || origin.y == 0 else { return }
        scrollRequested(at: origin)
    }

    @objc private func liveScroll() {
        // A gesture at the edge needn't change bounds. Use the actual clip
        // origin even then, never the origin saved before measurement began.
        scrollRequested(at: scroll.contentView.bounds.origin)
    }

    private func scrollRequested(at origin: CGPoint) {
        guard acceptsScrollInput else { return }
        firstRowRequest = nil
        if list.isPreparingCompact {
            list.compactPendingScroll = origin
            list.compactPendingAnchor = nil
            list.compactPendingScrollItem = nil
        }
        searchState.scrollAnchor = nil
        pendingVisit?.scroll = .superseded
    }

    private var lastScrollOrigin = CGPoint.zero

    @objc private func scrolled() {
        let bounds = scroll.contentView.bounds
        // Direct clip scrolling (including scrollToVisible) needn't be a live gesture.
        if bounds.minY != lastScrollOrigin.y, list.frame.height > bounds.height { scrollRequested(at: bounds.origin) }
        if bounds.minX != lastScrollOrigin.x, list.frame.width > bounds.width, acceptsScrollInput {
            if list.mode == .compact {
                scrollRequested(at: bounds.origin)
            } else {
                pendingVisit?.scroll = .superseded
            }
        }
        lastScrollOrigin = bounds.origin
        header.scrollX = bounds.minX
        AppDelegate.shared.sessionChanged()
    }

    // MARK: Navigation

    /// `restoring`: where the view was in `newURL` (Back/Forward). Set before loading: some locations (network:,
    /// recent:) load synchronously, and the position would otherwise wait for (and jump at) their next reload.
    func setURL(_ newURL: URL, addToHistory: Bool = true, selecting: URL? = nil, restoring position: ViewPosition? = nil) {
        navigations += 1
        firstRowRequest = nil
        // smb://, afp://, nfs://, webdav:// → let macOS mount the share, then browse the mount point.
        if NetworkMounts.needsMount(newURL) {
            statusBar.showMessage("Connecting to \(newURL.host ?? newURL.absoluteString)…")
            let asked = navigations
            NetworkMounts.mount(newURL, effects: mountEffects) { [weak self] result in
                guard let self else { return }
                let destination: Result<URL, Error> = result.flatMap { local, root in
                    guard self.shareOperations.rememberShare(NetworkMounts.mountURL(newURL), at: local, volumeRoot: root) else {
                        return .failure(
                            NSError(
                                domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
                                userInfo: [NSLocalizedDescriptionKey: "This network share is offline. Reconnect and try again."]))
                    }
                    return .success(local)
                }
                self.mounted(destination, asked: asked) { $0.setURL($1, addToHistory: addToHistory, selecting: selecting, restoring: position) }
            }
            return
        }
        // A password typed into the address goes to the Keychain, never into the tab, its history or the session.
        let u: URL
        if newURL.isFileURL {
            // Foundation can change /private/var into /var after a mount appears.
            // Keep the registered spelling, including when that share is no longer reachable.
            u = FileOperationsController.shareReadGeneration(newURL) == 0 ? newURL.standardizedFileURL : newURL
        } else {
            u = RemoteFS.storingPassword(newURL)
        }
        if u != url { airDropVisit = UUID(); airDropValidation?.cancel(); airDropSendCheck?.cancel() }
        if u == PlacesModel.airDropURL, !showsAirDrop {
            previousAirDropSelection = model.selectedItems.map(\.url)
            refreshAirDropSelection()
        }
        if !filterBar.isLocked { filterBar.clear(notifying: false); if !Settings.shared.showFilterBarOnStartup { filterBar.isHidden = true } }
        if !searchBar.isHidden { closeSearch() }
        messageBar.isHidden = true
        offlineNotice = nil
        reconnectVisit = nil
        if addToHistory {
            keepVisit()
            let from = history.index, was = history.current
            history.visit(u)
            if u != was { trimVisits(from: from) }
        }
        // Remember where the view was in the folder we leave, for Back/Forward.
        if u != url {
            pendingRename = nil
            list.typeAhead = ""
            // The same file can appear in both locations.
            list.compactPendingScrollItem = nil
            visits += 1
            pendingVisit = nil
            pendingColumnSelection = nil
        }
        pendingSelect = selecting
        // The app library has its own search, which starts empty; elsewhere the filter bar's text applies.
        model.filter = AppLibrary.isActive(for: u) ? NameFilter() : filterBar.filter
        let leftAt = list.visibleRect.origin
        list.scroll(.zero)  // first: a location that loads synchronously restores its position inside setLocation
        list.transitions.navigate()
        let lender = columnsWillNavigate(to: u, leftAt: leftAt)
        // Up has no saved position, but the child may be absent from a cached parent.
        // Track input before even a synchronous cache delivery can schedule a retry.
        if position != nil || selecting != nil {
            pendingVisit = PendingVisit(position: position, selecting: selecting)
        }
        model.setLocation(u, takingListingOf: lender?.model)
        trackVisitInput()
        columnsDidNavigate(lender: lender)
        if AppLibrary.isActive(for: u) { apps?.prepareForDisplay() }
        RecentLocations.shared.visit(u)
        validatePreviousAirDropSelection()
        needsLayout = true
        delegate?.containerDidChangeURL(self)
    }

    func goBack(_ steps: Int = 1) {
        let from = url
        guard history.canGoBack else { return }
        keepVisit()
        guard let u = history.goBack(steps) else { return }
        historyTraversal = -steps
        defer { historyTraversal = 0 }
        restoreColumns {
            setURL(u, addToHistory: false, selecting: from.deletingLastPathComponent() == u ? from : nil, restoring: viewPositions[history.index])
        }
    }

    func goForward(_ steps: Int = 1) {
        guard history.canGoForward else { return }
        keepVisit()
        guard let u = history.goForward(steps) else { return }
        historyTraversal = steps
        defer { historyTraversal = 0 }
        restoreColumns { setURL(u, addToHistory: false, restoring: viewPositions[history.index]) }
    }

    struct ViewPosition {
        var origin: CGPoint
        var current: URL?
        var anchor: URL?
        var selection: Set<URL>?
    }

    // One position per history entry. The same folder can occur several times.
    private var viewPositions: [Int: ViewPosition] = [:]

    private func livePosition(origin: CGPoint) -> ViewPosition {
        ViewPosition(
            origin: origin, current: model.currentURL, anchor: model.anchorURL,
            selection: columnBrowser == nil ? model.selection : nil)
    }

    // Missing column rows can outlast the focused pane's scroll restoration.
    struct PendingColumnSelection {
        weak var browser: ColumnBrowserView?
        let snapshot: ColumnBrowserView.Snapshot
        let mode: ViewMode
        let intent: UInt64
    }
    var pendingColumnSelection: PendingColumnSelection?

    private var currentColumnSelection: PendingColumnSelection? {
        guard let pending = pendingColumnSelection, pending.browser != nil,
            pending.mode == model.props.mode, pending.intent == model.selectionIntentRevision,
            ColumnBrowserView.key(pending.snapshot.focused) == ColumnBrowserView.key(url)
        else { return nil }
        return pending
    }

    private func keepVisit() {
        let index = history.index
        var columns = columnBrowser?.snapshot()
        if let saved = currentColumnSelection?.snapshot, saved.focused == columns?.focused {
            // The focused column can still be waiting for its rows at the next Back/Forward.
            columns?.selection = saved.selection
            columns?.current = saved.current
            columns?.anchor = saved.anchor
        }
        columnSnapshots[index] = columns
        guard url == history.current else {
            viewPositions[index] = nil
            return
        }
        viewPositions[index] = pendingPosition ?? livePosition(origin: list.scrollOriginForRestoration)
    }

    private struct PendingVisit {
        let position: ViewPosition?
        let selecting: URL?
        // Back/Forward mouse buttons and Backspace increment list.userActions
        // before keepVisit(). Only selection intent should retire the saved rows.
        var selectionIntent: UInt64?
        enum Scroll { case pending, restored, superseded }
        var scroll = Scroll.pending
    }
    private var pendingVisit: PendingVisit?

    // setLocation clears the old selection. Snapshot after that reset, before
    // publishing even a synchronous first page. Only our own restoration moves this baseline.
    private func trackVisitInput() {
        guard let visit = pendingVisit, visit.selectionIntent == nil else { return }
        pendingVisit?.selectionIntent = model.selectionIntentRevision
    }

    private var currentVisit: PendingVisit? {
        guard let visit = pendingVisit else { return nil }
        if let intent = visit.selectionIntent, intent != model.selectionIntentRevision { return nil }
        return visit
    }

    private var pendingPosition: ViewPosition? {
        guard let visit = currentVisit, var position = visit.position else { return nil }
        if visit.scroll != .pending { position.origin = list.scrollOriginForRestoration }
        return position
    }

    private var restoringVisitScroll: Bool {
        // A listing's own style change must not cancel a delayed child reveal.
        currentVisit?.scroll == .pending
    }

    var pendingVisitChild: URL? {
        guard let child = currentVisit?.selecting, pendingSelect == child else { return nil }
        return child
    }

    func restoreBorrowedChild() {
        // A synchronous load may already have consumed the request. Otherwise
        // show the child now, without displacing a scroll made since Back.
        guard let visit = currentVisit, let child = pendingVisitChild,
            let i = model.index(of: child)
        else { return }
        pendingSelect = nil
        restoreColumnSelection {
            list.select(model.rows[i].item.url, scroll: visit.scroll != .superseded)
        }
    }

    func restoreColumnSelection(_ restore: () -> Void) {
        // Selecting a borrowed child and applying the column snapshot are both
        // part of this visit. Their selection writes must not retire the
        // origin waiting for the full listing.
        let navigation = navigations
        let pending = currentVisit != nil
        restoringSelection(restore)
        if pending, navigation == navigations {
            pendingVisit?.selectionIntent = model.selectionIntentRevision
        }
    }

    private func restoreVisit() {
        // Detach the request while scrolling so our own scroll cannot cancel a retry.
        let navigation = navigations
        var visit = currentVisit
        if visit == nil, let target = pendingVisit?.selecting, pendingSelect == target {
            pendingSelect = nil
        }
        pendingVisit = nil
        if let saved = visit?.position, visit?.scroll == .pending {
            list.scroll(saved.origin)
            // A short cache can clamp the clip. Only retire the origin once
            // reached. A child missing from the cache may still need revealing.
            if list.visibleRect.origin == saved.origin { visit?.scroll = .restored }
        }

        if let target = pendingSelect {
            if let i = model.index(of: listedURL(matching: target)) {
                let reveal = visit?.selecting != target || visit?.scroll != .superseded
                pendingSelect = nil
                list.select(model.rows[i].item.url, scroll: reveal)
                // Keep the child alongside the clamped origin. Another departure
                // before refresh saves this position as the whole history entry.
                guard visit?.scroll == .pending, let origin = visit?.position?.origin else { return }
                visit = PendingVisit(position: livePosition(origin: origin), selecting: nil)
            } else if !model.isRefreshing {
                // Up and Back may still find the child until the refresh ends.
                pendingSelect = nil
            }
        } else if let saved = visit?.position, columnBrowser == nil, let selection = saved.selection {
            func listed(_ url: URL) -> URL? {
                model.index(of: url).map { model.rows[$0].item.url }
            }
            restoringSelection {
                model.currentURL = saved.current.flatMap(listed)
                model.anchorURL = saved.anchor.flatMap(listed)
                model.selection = Set(selection.compactMap(listed))
            }
        }

        guard navigation == navigations, model.isRefreshing, var retry = visit else { return }
        if pendingSelect == nil {
            guard let saved = retry.position else { return }
            let missingSelection =
                columnBrowser == nil && saved.selection != nil
                && (saved.selection != model.selection || saved.current != model.currentURL || saved.anchor != model.anchorURL)
            guard retry.scroll == .pending || missingSelection else { return }
        }
        retry.selectionIntent = model.selectionIntentRevision
        pendingVisit = retry
    }

    private func trimVisits(from: Int) {
        // A branch removes forward history. At capacity the oldest visit also drops.
        let dropped = from + 1 - history.index
        func retained<T>(_ values: [Int: T]) -> [Int: T] {
            Dictionary(
                uniqueKeysWithValues: values.compactMap { i, value in
                    i <= from && i >= dropped ? (i - dropped, value) : nil
                })
        }
        viewPositions = retained(viewPositions)
        columnSnapshots = retained(columnSnapshots)
    }

    /// Scrolls to `origin` once the folder has loaded (at once if it has); a workspace's saved position.
    func restoreScroll(to origin: CGPoint) {
        if model.isLoading || waitsToLoad {
            pendingVisit = PendingVisit(position: ViewPosition(origin: origin), selecting: nil, selectionIntent: model.selectionIntentRevision)
        } else {
            list.scroll(origin)
        }
    }

    /// Where the list is scrolled, or will be once its folder has loaded.
    var scrollOrigin: CGPoint { pendingPosition?.origin ?? list.scrollOriginForRestoration }

    /// Up works in local folders and on remote servers (sftp/ftp/adb) below their root; virtual lists have no parent.
    var canGoUp: Bool {
        LocationKind.of(url).canGoUp(from: url)
    }

    func goUp() {
        guard canGoUp else { return }
        setURL(url.deletingLastPathComponent(), selecting: url)
    }

    func reload() { model.reload() }

    /// Shows, over the list, what an empty list means; nothing while it lists items or the app library shows.
    func refreshListState() {
        searchBar.resultsHeader.updateCount(model.isSearching && searchError == nil ? model.searchResults?.count : nil)
        let wasEmptySearch = listState.showsEmptySearch
        defer { if listState.showsEmptySearch != wasEmptySearch { needsLayout = true } }
        guard !showsAirDrop, !showsApps, model.rows.isEmpty else { return listState.show(nil) }
        if model.isSearching && (statusBar.progress != nil || model.searchMatches == nil) { return listState.show(nil) }
        if model.isSearching, searchError == nil, searchBar.inToolbar {
            let hint = searchBar.kind.map { "Try a different name or remove the \($0.title) filter." } ?? "Try another search or change the scope."
            return listState.show(ListState(title: "No items found.", message: hint, symbol: "magnifyingglass"))
        }
        let location = model.location
        if let e = model.loadError, !model.isSearching, !(model.isLoading && model.items.isEmpty) {
            let missing =
                location.isFileURL && FileOperationsController.allowsShareRead(location) && !FileManager.default.fileExists(atPath: location.path)
            listState.show(
                LoadErrorPresentation.error(
                    e, location: location, missing: missing, blockedByPrivacy: model.blockedByPrivacy, cloud: PlacesModel.isCloud(location)))
        } else {
            let trash = location.isFileURL && (location.lastPathComponent == ".Trash" || location.path.contains("/.Trashes/"))
            listState.show(
                LoadErrorPresentation.empty(
                    loading: model.isLoading && model.items.isEmpty, searching: model.isSearching, searchError: searchError,
                    filtering: model.filter.isActive, trash: trash))
        }
    }

    private func perform(_ action: ListState.Action) {
        switch action {
        case .retry: reload()
        case .goUp:
            setURL(
                model.location.isFileURL
                    ? DirectoryModel.nearestExisting(model.location.deletingLastPathComponent()) : model.location.deletingLastPathComponent())
        case .openPrivacySettings:
            SystemIntegration.openPrivacyPane("Privacy_AllFiles")
        }
    }

    /// Keep unrelated preferences out of the listing/re-layout path, including panes in hidden tabs.
    private func settingsChanged(_ change: SettingsChange) {
        switch change {
        case .all:
            statusBar.mode = Settings.shared.statusBarMode
            apps?.grid.savedSizeChanged()
            model.reloadProps()
            model.rebuild()
            needsLayout = true
        case .key("perFolder"), .key("dynamicView"), .key("appearanceIconSizes"): model.reloadProps()
        case .key("columnsShowPreview"): columnBrowser?.syncAfter()
        case .key("appLibraryIconSize"): apps?.grid.savedSizeChanged()
        case .key("appLibraryView"):
            guard url.standardizedFileURL == AppLibrary.location else { return }
            model.filter = Settings.shared.appLibraryView ? NameFilter(text: apps?.field.stringValue ?? "") : filterBar.filter
            model.reloadProps()
            model.reload()
        case .key("sorting"), .key("hideBackup"): model.rebuild()
        case .key("folderDepth"), .key("folderSize"):
            model.resetFolderSizes()
            model.rebuild()
        case .key("expandable"):
            if !Settings.shared.detailsExpandableFolders { model.collapseAll() }
        case .key("binaryUnits"):
            updateStatus()
        case .key("statusBar2"), .key("zoomSlider2"):
            statusBar.mode = Settings.shared.statusBarMode
            updateStatus()
        default: break
        }
    }

    // MARK: Status

    /// Called once, after the next load finishes (the split view flies items in when the new pane has them).
    var onNextLoad: (() -> Void)?

    /// The width the list gets in a pane `paneWidth` wide (the pane minus what's beside the list, such as a panel).
    func listWidth(forPaneWidth paneWidth: CGFloat) -> CGFloat {
        let beside = bounds.width > 0 ? bounds.width - list.visibleWidth : 0
        return max(100, paneWidth - beside)
    }

    private var ignoringScrollInput = false

    // Viewport resizing and automatic reveals can both move the clip outside document layout.
    func withoutScrollInput(_ action: () -> Void) {
        let previous = ignoringScrollInput
        ignoringScrollInput = true
        defer { ignoringScrollInput = previous }
        action()
    }

    private func modelChanged() {
        trackVisitInput()
        // Folder counts can arrive without replacing rows; a Size label may have become wider.
        if !list.committingZoom, model.props.roles(for: .compact).contains(.size) { list.invalidateCompactMetadata() }
        if showsApps { apps?.reload() }
        list.relayout()
        list.transitions.itemsDelivered(loading: model.isLoading)
        list.refreshHover()
        updateStatus()
        needsLayout = true
    }

    func updateStatus() {
        statusBar.allowsZoom = !showsAirDrop
        statusBar.gitText = model.gitStatus?.statusText ?? ""
        refreshListState()
        if showsAirDrop {
            statusBar.text = "AirDrop · Choose files or drop them here to send"
        } else if showsApps {
            // Apps, not files and bytes (bundle sizes would need a scan of every app).
            let n = model.rows.count, sel = model.selection.count
            let noun = DesignStyle.option("status", "full") == "minimal" ? "application" : "app"
            let apps = { (k: Int) in k == 1 ? "1 \(noun)" : "\(k) \(noun)s" }
            statusBar.text =
                hoverItem.map { AppLibrary.displayName($0.url) }
                ?? (sel > 0 ? "\(apps(sel)) selected" : (model.isLoading && n == 0 ? "Loading apps…" : apps(n)))
        } else if let h = hoverItem {
            statusBar.text = "\(h.name) (\(h.typeDescription))" + (h.isWebDocument ? " · opens in your browser" : "")
        } else if !model.selection.isEmpty {
            let c = model.selectedCounts
            statusBar.text = FileFormat.summary(folders: c.folders, files: c.files, bytes: c.bytes, selected: true)
        } else {
            let c = model.visibleCounts
            let summary = FileFormat.summary(folders: c.folders, files: c.files, bytes: c.bytes, selected: false)
            statusBar.text =
                model.isLoading && model.rows.isEmpty
                ? "Loading folder…" : summary.isEmpty ? (model.loadError == nil ? FileFormat.itemCount(0) : listState.state?.title ?? "") : summary
        }
        statusBar.zoomLevel = ZoomLevels.continuousLevel(for: zoomView.iconSize)
        if PlacesModel.isCloud(url) {
            // The folder's sharing role decides whether it can be changed, and the account's storage replaces a disk's.
            let readOnly = CloudAccounts.shared.denial(.addItems, folder: url)
            // A file open in another app says how its saves are doing.
            let pointed = hoverItem ?? (model.selection.count == 1 ? model.selectedItems.first : nil)
            if let pointed, let edit = list.editMark(pointed) {
                statusBar.text = "\(pointed.name) · " + edit.note(CloudAccounts.shared.providerTitle(for: url))
            } else if let pointed, case let state = model.cloud(for: pointed).state, state != .local, state != .cloudOnly {
                // Kept, downloading, a problem: what the badge means.
                statusBar.text = "\(pointed.name) · " + state.help
            }
            if showsUpdating, model.isRefreshing, hoverItem == nil, model.selection.isEmpty {
                statusBar.text = statusBar.text.isEmpty ? "Updating…" : statusBar.text + " · Updating…"
            }
            if readOnly != nil, !(hoverItem?.isWebDocument ?? false) {
                // Offline is a passing state, not the folder's sharing role.
                let what = CloudAccounts.shared.account(for: url)?.status == .offline ? "Offline" : "View only"
                statusBar.text = statusBar.text.isEmpty ? what : statusBar.text + " · " + what
            }
            let account = CloudAccounts.shared.account(for: url)
            if Settings.shared.statusBarMode == .fullWidth, let used = account?.quotaUsed, let total = account?.quotaTotal, total > 0 {
                statusBar.freeSpaceText = QuotaBar.text(used: used, total: total)
                statusBar.usedFraction = Double(used) / Double(total)
            } else {
                statusBar.freeSpaceText = ""
            }
            statusBar.toolTip = readOnly
        } else if Settings.shared.statusBarMode == .fullWidth, !(showsApps && DesignStyle.option("status", "full") == "minimal"),
            let (free, total) = freeSpace()
        {
            statusBar.freeSpaceText = "\(FileFormat.size(free)) free"
            statusBar.usedFraction = 1 - Double(free) / Double(total)
            statusBar.toolTip = "\(FileFormat.size(free)) free out of \(FileFormat.size(Int64(total))) (\(Int(statusBar.usedFraction * 100))% used)"
        } else {
            statusBar.freeSpaceText = ""
            statusBar.toolTip = nil
        }
        if url.isFileURL, showsUpdating, model.isRefreshing {
            statusBar.text = statusBar.text.isEmpty ? "Updating…" : statusBar.text + " · Updating…"
        }
        needsLayout = true
    }

    /// Free and total bytes of the shown volume; a statfs per hover would be wasted work, so it is kept for a few seconds.
    private func freeSpace() -> (free: Int64, total: Int)? {
        guard url.isFileURL else { return nil }
        let known = capacityCache.value(for: url)
        // Asking the volume can take tens of milliseconds (more on a network share): it's done in the background, and
        // what was known shows meanwhile.
        if let generation = capacityCache.begin(url, at: Date()) {
            let folder = url
            DispatchQueue.global(qos: .utility).async { [weak self] in
                // URL copies share cached resource values; our five-second cache must not renew stale capacity.
                // A folder that's gone is measured on its nearest existing folder, so the bar keeps its layout.
                var freshFolder = DirectoryModel.nearestExisting(folder)
                freshFolder.removeCachedResourceValue(forKey: .volumeAvailableCapacityKey)
                freshFolder.removeCachedResourceValue(forKey: .volumeTotalCapacityKey)
                // Match Finder Get Info's Available figure, rather than adding reclaimable "important usage" space.
                let v = try? freshFolder.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
                DispatchQueue.main.async {
                    guard let self else { return }
                    let value: VolumeCapacityCache.Value? = v.flatMap { values in
                        guard let free = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity, total > 0 else { return nil }
                        return (Int64(free), total)
                    }
                    guard self.capacityCache.finish(folder, generation: generation, value: value, at: Date()) else { return }
                    if folder == self.url { self.updateStatus() }
                }
            }
        }
        return known
    }

    // MARK: Zoom / view mode

    func setZoom(_ level: Int) { zoomView.animateZoom(to: ZoomLevels.iconSize(for: level)) }

    /// Cmd+= / Cmd+-: animate to Dolphin's next zoom step.
    func zoom(by delta: Int) { zoomView.animateZoom(to: ZoomLevels.step(from: zoomView.iconSize, by: delta)) }

    /// The zoom level shown in menus (the app library's own size when it shows).
    var zoomLevel: Int { showsApps ? ZoomLevels.nearestLevel(for: zoomView.iconSize) : model.props.zoomLevel(for: model.props.mode) }

    private var modeAnchor: URL?

    func setMode(_ m: ViewMode) {
        // A pending offset belongs to the old layout.
        if m != model.props.mode {
            list.onCompactLayoutReady = nil
            searchState.scrollAnchor = nil
            pendingVisit?.scroll = .superseded
            pendingColumnSelection = nil
        }
        // Read the old geometry before changing props. The first visible file keeps our place
        // without becoming selected or taking keyboard focus.
        if m != model.props.mode, m != .columns, columnBrowser == nil, !showsApps,
            model.currentURL == nil, model.selection.isEmpty,
            let first = list.candidateIndexes(in: list.visibleRect).first, model.rows.indices.contains(first)
        {
            modeAnchor = model.rows[first].item.url
        }
        defer { modeAnchor = nil }
        if AppLibrary.isActive(for: url), model.appLibraryPresentationEnabled {
            resetPresentationFilter()
            model.appLibraryPresentationEnabled = false
        }
        // In a split, the mode chosen is the one a Columns style gives way to.
        if model.splitMode != nil, m != .columns { model.splitMode = m }
        var p = model.props
        p.mode = m
        model.props = p
        model.saveProps()
        needsLayout = true
    }

    /// A presentation switch starts unfiltered: neither presentation may inherit an invisible search field.
    private func resetPresentationFilter() {
        if !searchBar.isHidden { closeSearch() }
        filterBar.clear(notifying: false)
        apps?.prepareForDisplay()
        model.filter = NameFilter()
    }

    func showApplicationLibrary() {
        guard AppLibrary.isActive(for: url) else { return }
        resetPresentationFilter()
        model.appLibraryPresentationEnabled = true
        needsLayout = true
    }

    // MARK: Filter bar

    /// One bar at a time (as Dolphin): the filter bar closes the search, and the search closes the filter bar.
    func showFilterBar() {
        if showsApps, let a = apps { window?.makeFirstResponder(a.field); return }
        if !searchBar.isHidden { closeSearch() }
        filterBar.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        filterBar.focus()
    }

    func filterBar(_ bar: FilterBar, changed filter: NameFilter) {
        guard filter != model.filter else { return }
        animatingItems { model.filter = filter }
    }

    /// Applies a change to what's listed (filter, search results), the items gliding to their new places, the ones
    /// that went away fading out and new ones growing in.
    /// `onlyAdding`: the change only adds items (the same search's next results), so no pictures are needed.
    private func animatingItems(searchStyle: Bool = false, onlyAdding: Bool = false, _ change: () -> Void) {
        guard !showsApps else { return change() }
        if searchStyle {
            list.transitions.change(
                .search, duration: Motion.searchResults, curve: Animator.easeInOutCubic, cascade: true, pictures: !onlyAdding, change)
        } else {
            list.transitions.change(.filter, pictures: !onlyAdding, change)
        }
    }

    /// A change made elsewhere (in the browser, on another device): rows appear, rename or vanish in place, quietly.
    /// The selection stays, and so does what's on screen: the first item in view keeps its place when rows come or go
    /// above it.
    func animatingRemoteChange(_ change: () -> Void) {
        guard !showsApps else { return change() }
        let list = self.list
        // A cached row at a clamped offset is temporary. Let the fresh listing
        // restore the visit instead of pinning that row and cancelling the retry.
        let top = !restoringVisitScroll && list.visibleRect.minY > 1 ? list.candidateIndexes(in: list.visibleRect).min() : nil
        let anchor = top.map { (key: list.key(ofRow: $0), offset: list.frames[$0].minY - list.visibleRect.minY) }
        list.transitions.change(.remote, duration: Motion.remote) {
            change()
            list.computeLayout()
            if let anchor, let i = list.row(forKey: anchor.key), i < list.frames.count {
                let y = list.frames[i].minY - anchor.offset
                if abs(y - list.visibleRect.minY) > 0.5 { list.scroll(CGPoint(x: list.visibleRect.minX, y: max(0, y))) }
            }
        }
    }

    func filterBarClosed(_ bar: FilterBar) {
        bar.clear()
        bar.isHidden = true
        // Clearing glided the items back already, unless what was typed wasn't a valid filter.
        if model.filter != NameFilter() { animatingItems { model.filter = NameFilter() } }
        needsLayout = true
        window?.makeFirstResponder(list)
    }

    /// What the capacity bar opens: in a cloud folder its account's storage page (the bar shows that quota), else
    /// macOS's Storage settings.
    static func storagePage(for url: URL) -> URL {
        if let account = CloudAccounts.shared.account(for: url), let page = account.provider.descriptor.storageURL {
            return AccountActions.webLink(page, account: account)
        }
        return URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!
    }

    // MARK: Search

    func showSearch() {
        if showsApps, let a = apps { window?.makeFirstResponder(a.field); return }
        let cloud = PlacesModel.isCloud(url)
        guard url.isFileURL || cloud else {
            messageBar.show("Searching is available in local folders, mounted shares and cloud accounts.", error: false)
            needsLayout = true
            return
        }
        // Closed as its own close button does; unlocked, so no filter goes on unseen.
        if !filterBar.isHidden {
            filterBar.isLocked = false
            filterBarClosed(filterBar)
        }
        searchBar.isHidden = false
        searchBar.cloudService = cloud ? CloudAccounts.shared.providerTitle(for: url) : nil
        searchBar.scopeFolder = url
        delegate?.containerSearchVisibilityChanged(self)
        needsLayout = true
        layoutSubtreeIfNeeded()
        searchBar.focus()
    }

    private var searchSelection: PaneSearchState.Selection {
        .init(urls: model.selection, current: model.currentURL, anchor: model.anchorURL)
    }

    private func discardSupersededRestoration() {
        if searchState.discardIfSuperseded(by: model.selectionIntentRevision) { list.onCompactLayoutReady = nil }
    }

    private func restoreSearchSelection(done: Bool) {
        guard let confirmed = searchState.takeConfirmed(visible: model.rows.lazy.map(\.item.url), done: done) else { return }
        restoringSelection {
            // Selection observers read focus and the range anchor synchronously.
            if let current = confirmed.current { model.currentURL = current }
            if let anchor = confirmed.anchor { model.anchorURL = anchor }
            model.selection.formUnion(confirmed.urls)
        }
    }

    private func restoringSelection(_ restore: () -> Void) {
        let current = model.currentURL
        let revision = model.selectionRevision
        restore()
        // A Cmd-click can leave an unselected item current. If it returns on its
        // own, no selection observer has announced its focus.
        if model.currentURL != current && model.selectionRevision == revision {
            list.accessibilityFocusChanged()
        }
    }

    // Keep the anchor in the pane so input can supersede it while rows are prepared.
    private func rememberSearchPosition() {
        guard searchState.scrollAnchor == nil, model.isSearching else { return }
        let horizontal = list.mode == .compact
        let visible = list.visibleRect
        let start = horizontal ? visible.minX : visible.minY
        guard start > 1, let i = list.candidateIndexes(in: visible).first else { return }
        let frame = list.frames[i]
        searchState.scrollAnchor = .init(key: list.key(ofRow: i), horizontal: horizontal, offset: (horizontal ? frame.minX : frame.minY) - start)
    }

    private func restoreSearchPosition(done: Bool) {
        list.onCompactLayoutReady = nil
        guard let anchor = searchState.scrollAnchor else { return }
        // The last batch can still have no frames while column widths are measured.
        // Recheck input after measurement, just as we do after row preparation.
        if list.isPreparingCompact {
            let version = searchState.version
            list.onCompactLayoutReady = { [weak self] in
                guard let self, self.searchState.version == version else { return }
                self.discardSupersededRestoration()
                self.restoreSearchPosition(done: done)
            }
            return
        }
        searchState.scrollAnchor = nil
        guard anchor.horizontal == (list.mode == .compact) else { return }
        if let i = list.row(forKey: anchor.key) {
            if anchor.horizontal {
                let x = max(0, list.frames[i].minX - anchor.offset)
                list.scroll(CGPoint(x: x, y: list.visibleRect.minY))
                // Earlier hits can move the file down within its column. Recapturing
                // the first visible cell would then follow a different file.
            } else {
                let y = max(0, list.frames[i].minY - anchor.offset)
                list.scroll(CGPoint(x: list.visibleRect.minX, y: y))
                if list.visibleRect.minY > 1, abs(list.visibleRect.minY - y) <= 0.5 { return }
            }
        }
        // The item may be missing or the document may still clamp the origin.
        if !done { searchState.scrollAnchor = anchor }
    }

    private var mountRestartGeneration: Int?

    // A folder walk can outlive a mount even with indexing disabled. Retire its generation
    // on the notification itself, before the next index snapshot becomes available.
    private func observeSearchMounts(scope: URL) {
        let generation = searchGeneration
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            mountObservers.append(
                workspaceNotifications.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                    guard let self, self.searchGeneration == generation,
                        let paths = note.userInfo?.values.compactMap({ ($0 as? URL)?.path }),
                        paths.contains(where: { FilePath.contains(path: scope.path, in: $0) || FilePath.contains(path: $0, in: scope.path) })
                    else { return }
                    // fire() submits synchronously. Let submission compare the live query
                    // and save its selection before retiring even an in-progress walk.
                    self.mountRestartGeneration = generation
                    defer { self.mountRestartGeneration = nil }
                    self.searchBar.fire()
                    // Marked text suppresses submission, but the old walk is still invalid.
                    if self.searchGeneration == generation { self.searchBarEditing(self.searchBar) }
                })
        }
    }

    private func cancelSearch() {
        // Retire even an unresolved anchor before stopping the runner. Keyboard
        // input can change focus without changing the clip on a partial batch.
        // discardSearchRows may take a fresh snapshot of the visible rows only.
        searchState.cancel()
        list.onCompactLayoutReady = nil
        // A replacement query can contain the same URL as the retired one.
        if model.isSearching {
            list.compactPendingScroll = nil
            list.compactLayoutOrigin = nil
            list.compactPendingScrollItem = nil
            list.compactPendingAnchor = nil
        }
        mountObservers.forEach(workspaceNotifications.removeObserver)
        mountObservers = []
        searchQuery?.stop()
        searchBar.field.setAccessibilityHelp(nil)
        statusBar.toolTip = nil
        searchQuery = nil
        cloudSearch?.stop()
        cloudSearch = nil
        searchError = nil
        statusBar.temporaryText = nil
    }

    func searchBarEditing(_ bar: SearchBar) {
        retireSearch(keepingRows: bar.cloudService != nil)
    }

    /// False if a synchronous observer took over while the old rows were retired.
    @discardableResult
    func retireSearch(keepingRows: Bool = false) -> Bool {
        cancelSearch()
        let generation = searchGeneration
        if keepingRows {
            model.cancelPendingSearchRows()
        } else {
            discardSearchRows()
        }
        guard searchGeneration == generation, cloudSearch == nil else { return false }
        statusBar.progress = nil
        return true
    }

    private func discardSearchRows() {
        discardSupersededRestoration()
        list.onCompactLayoutReady = nil
        searchState.invalidateRows()
        let version = searchState.version
        list.stopTransitions()
        if model.isSearching, let matches = model.searchMatches {
            rememberSearchPosition()
            if matches.contents {
                // Additive actions on a partial batch must start without unverified hits.
                model.currentURL = nil
                model.anchorURL = nil
                model.selection = []
                // A selection observer may have closed search or started another query.
                guard searchState.version == version, cloudSearch == nil else { return }
            }
            model.searchMatches = nil
            model.searchResults = []
            guard searchState.version == version, cloudSearch == nil else { return }
            listState.show(nil)
        }
        searchState.trackIntent(model.selectionIntentRevision)
    }

    private func restoreFolder() {
        searchState.scrollAnchor = nil
        statusBar.progress = nil
        guard model.isSearching else {
            // Cancel a first batch still being sorted before any results were visible.
            model.searchResults = nil
            return
        }
        animatingItems(searchStyle: true) {
            model.searchMatches = nil
            model.searchResults = nil
            model.endSearchView()
        }
    }

    func closeSearch() {
        cancelSearch()
        searchBar.isHidden = true
        searchBar.clear()
        // The filter bar that's always shown comes back.
        if Settings.shared.showFilterBarOnStartup { filterBar.isHidden = false }
        restoreFolder()
        needsLayout = true
        delegate?.containerSearchVisibilityChanged(self)
    }

    func searchBar(_ bar: SearchBar, search text: String, everywhere: Bool, contents: Bool) {
        guard !text.isEmpty else {
            cancelSearch()
            return restoreFolder()
        }
        let scope = everywhere ? FileManager.default.homeDirectoryForCurrentUser : url
        // Return still moves focus to the list, even when typing already launched this query.
        if mountRestartGeneration != searchGeneration, bar.cloudService == nil,
            searchQuery?.handles(
                text: text, scope: scope, contents: contents, everywhere: everywhere,
                pattern: contents ? bar.pattern : nil) == true
        {
            return
        }
        // Retire the folder's deferred requests before starting the runner.
        // The folder may finish even before the first search sort returns.
        pendingVisit = nil
        pendingSelect = nil
        pendingColumnSelection = nil
        selectsFirstOnLoad = false
        pendingAutomationSelection = nil
        pendingRename = nil

        // Keep rows during the typing delay. On submission retire stale
        // snippets and restore selection only as the same query verifies hits.
        let refreshing =
            contents && model.isSearching && bar.cloudService == nil
            && searchQuery?.sameQuery(text: text, scope: scope, contents: true, everywhere: everywhere, pattern: bar.pattern) == true
        var snapshot: PaneSearchState?
        if refreshing {
            discardSupersededRestoration()
            searchState.remember(searchSelection)
            snapshot = searchState
        }
        if searchQuery != nil || cloudSearch != nil {
            guard retireSearch(keepingRows: bar.cloudService != nil) else { return }
        }
        if bar.cloudService != nil { return searchCloud(text, everywhere: everywhere, contents: contents) }
        discardSupersededRestoration()
        let generation = searchState.begin(restoring: snapshot, intent: model.selectionIntentRevision)
        statusBar.progress = 0.1
        searchError = nil
        if contents { list.stopTransitions() }
        #if PORPOISE_TEST_HOOKS
        weak var source: SearchRunner?
        #endif
        let receive: ([FileItem], Bool) -> Void = { [weak self] items, done in
            #if PORPOISE_TEST_HOOKS
            if let source { self?.receivedSearchForTesting?(source, items, done) }
            #endif
            guard let self, self.searchGeneration == generation, done || !items.isEmpty, let runner = self.searchQuery else { return }
            let matches = runner.matches
            let version = self.searchState.version
            // Sorted off the main thread: typing and scrolling stay smooth with thousands of results.
            #if PORPOISE_TEST_HOOKS
            self.willSortSearchForTesting?(items)
            #endif
            self.model.sortSearchResults(items) { [weak self] apply in
                guard let self else { return }
                #if PORPOISE_TEST_HOOKS
                self.beforeSearchCommitForTesting?(items)
                #endif
                guard self.searchState.version == version else { return }
                self.list.onCompactLayoutReady = nil
                self.discardSupersededRestoration()
                self.rememberSearchPosition()
                self.searchState.trackIntent(self.model.selectionIntentRevision)
                self.list.stopTransitions()
                if !self.model.isSearching { self.model.showSearchView() }
                self.model.searchMatches = matches
                apply()
                #if PORPOISE_TEST_HOOKS
                self.didSearchCommitForTesting?(items)
                #endif
                guard self.searchState.version == version else { return }
                self.model.whenSearchRowsReady { [weak self] in
                    guard let self, self.searchState.version == version else { return }
                    self.discardSupersededRestoration()
                    if contents {
                        self.restoreSearchSelection(done: done)
                        guard self.searchState.version == version else { return }
                    }
                    self.searchState.trackIntent(self.model.selectionIntentRevision)
                    self.restoreSearchPosition(done: done)
                    self.refreshListState()
                }
            }
            // Tag sorting can deliver synchronously and supersede this batch before returning.
            guard self.searchState.version == version else { return }
            self.statusBar.progress = done ? nil : 0.5
            if done {
                let count = FileFormat.itemCount(items.count)
                let result = runner.isTruncated ? "Partial results · showing \(count)." : (items.isEmpty ? "No items found." : "\(count) found.")
                self.searchError = runner.queryError
                let route = contents ? runner.contentStatus : SearchIndex.shared.statusText
                let hint = runner.isTruncated ? " Narrow your query or search a smaller folder." : ""
                let message = runner.queryError ?? (result + hint + " · " + route)
                self.statusBar.showMessage(message)
                if contents {
                    self.searchBar.field.setAccessibilityHelp(message)
                    self.statusBar.toolTip = message
                }
                self.refreshListState()
            }
        }
        if contents {
            searchQuery = SearchRunner(body: text, scope: scope, pattern: bar.pattern, everywhere: everywhere, update: receive)
            searchQuery?.onContentProgress = { [weak self] in
                guard let self, self.searchGeneration == generation, let runner = self.searchQuery else { return }
                self.statusBar.showMessage("Checking contents · \(runner.checkedFiles) checked · \(runner.contentStatus)")
            }
        } else {
            searchQuery = SearchRunner(text: text, scope: scope, contents: false, everywhere: everywhere, update: receive)
        }
        observeSearchMounts(scope: scope)
        searchQuery?.onResultsInvalidated = { [weak self] in
            guard let self, self.searchGeneration == generation else { return }
            self.statusBar.temporaryText = nil
            self.statusBar.progress = 0.1
            if contents && self.model.isSearching {
                self.discardSupersededRestoration()
                self.searchState.remember(self.searchSelection)
            }
            self.discardSearchRows()
        }
        #if PORPOISE_TEST_HOOKS
        source = searchQuery
        if let searchQuery { configureSearchForTesting?(searchQuery) }
        #endif
        searchQuery?.start()
    }

    /// The cloud service's own search: "Searching Google Drive…" while its pages come in, the results growing as
    /// they do (what's shown stays until the first ones), then how many were found there.
    private func searchCloud(_ text: String, everywhere: Bool, contents: Bool) {
        let run = CloudSearch(text, in: url, everywhere: everywhere, contents: contents)
        cloudSearch = run
        statusBar.progress = 0.1
        statusBar.showMessage("Searching \(run.serviceTitle)…", duration: 600)
        run.onResults = { [weak self] items, done in
            guard let self, self.cloudSearch === run else { return }
            if done {
                self.statusBar.progress = nil
                self.statusBar.showMessage(run.summary)
                if run.error != nil, items.isEmpty, (run.error as? CloudEditError) != .notSupported {
                    self.messageBar.show(run.summary, error: true)
                    self.needsLayout = true
                }
            } else {
                self.statusBar.progress = 0.5
            }
            guard done || !items.isEmpty else { return }
            let matches = SearchMatches(text: text, contents: contents)
            self.model.sortSearchResults(items) { [weak self] apply in
                guard let self, self.cloudSearch === run else { return }
                self.showSearchBatch(items, matches: matches, applying: apply)
            }
        }
        #if PORPOISE_TEST_HOOKS
        if let startCloudSearchForTesting { return startCloudSearchForTesting(run) }
        #endif
        run.start()
    }

    private func showSearchBatch(_ items: [FileItem], matches: SearchMatches, applying apply: () -> Void) {
        // The same search's next batch keeps what's shown and adds to it.
        let old = model.searchResults ?? []
        let adding =
            model.isSearching && !old.isEmpty && items.count >= old.count
            && old.indices.allSatisfy { items[$0].url == old[$0].url }
        animatingItems(searchStyle: true, onlyAdding: adding) {
            // Shown for the results only: never saved as the folder's style.
            if !model.isSearching { model.showSearchView() }
            model.searchMatches = matches
            apply()
        }
    }

    func searchBar(_ bar: SearchBar, hint: String?) {
        if let hint { statusBar.showMessage(hint) }
    }

    func searchBarClosed(_ bar: SearchBar) {
        closeSearch()
        window?.makeFirstResponder(list)
    }

    // MARK: ItemListViewDelegate

    func itemList(_ view: ItemListView, open items: [FileItem], inNewTab: Bool) {
        // Column view: a double-clicked folder becomes the first column (opened otherwise, it opens as the next one).
        if let b = columnBrowser, view.openingByDoubleClick, !inNewTab, items.count == 1, ColumnBrowserView.opensColumn(items[0]) {
            b.opening = items[0].url
        }
        defer { columnBrowser?.opening = nil }
        delegate?.container(self, open: items, inNewTab: inNewTab)
    }
    func itemList(_ view: ItemListView, menuFor item: FileItem?) -> NSMenu? { delegate?.container(self, menuFor: item) }
    func itemList(_ view: ItemListView, drop urls: [URL], onto folder: URL, operation: NSDragOperation, event: NSEvent?) {
        delegate?.container(self, drop: urls, onto: folder, operation: operation)
    }
    func itemList(_ view: ItemListView, rename item: FileItem, to name: String) { delegate?.container(self, rename: item, to: name) }
    func itemListDidBecomeActive(_ view: ItemListView) { delegate?.containerDidBecomeActive(self) }
    func itemList(_ view: ItemListView, hovered item: FileItem?) {
        hoverItem = item
        updateStatus()
        NotificationCenter.default.post(name: .hoverChanged, object: self, userInfo: item.map { ["url": $0.url] })
    }
    func itemListBackgroundDoubleClicked(_ view: ItemListView) {
        switch Settings.shared.doubleClickBackground {
        case .nothing: break
        case .selectAll: model.selection = Set(model.rows.map(\.item.url))
        case .goUp: goUp()
        case .newFolder: NSApp.sendAction(#selector(MainWindowController.createFolder(_:)), to: nil, from: self)
        case .toggleHidden: NSApp.sendAction(#selector(MainWindowController.toggleHiddenFiles(_:)), to: nil, from: self)
        case .openTerminal: NSApp.sendAction(#selector(MainWindowController.openTerminalHere(_:)), to: nil, from: self)
        }
    }
    func itemList(_ view: ItemListView, middleClicked item: FileItem) { delegate?.container(self, middleClicked: item) }
    func itemListQuickLook(_ view: ItemListView) { delegate?.containerQuickLook(self) }
}

extension Notification.Name {
    static let hoverChanged = Notification.Name("PorpoiseHoverChanged")
}

// MARK: - App library

extension ItemListView: ZoomableView {
    var glideProgress: CGFloat? { transition?.progress }
}
extension AppsGridView: ZoomableView {}

extension ViewContainer: AppsViewHost {
    func appsViewDidBecomeActive(_ v: AppsView) { delegate?.containerDidBecomeActive(self) }
    func appsView(_ v: AppsView, open items: [FileItem]) { delegate?.container(self, open: items, inNewTab: false) }
    func appsView(_ v: AppsView, menuFor item: FileItem?) -> NSMenu? { delegate?.container(self, menuFor: item) }
    func appsViewQuickLook(_ v: AppsView) { delegate?.containerQuickLook(self) }
    func appsView(_ v: AppsView, hovered item: FileItem?) {
        hoverItem = item
        updateStatus()
    }
}

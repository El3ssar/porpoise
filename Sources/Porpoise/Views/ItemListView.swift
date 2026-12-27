import AppKit
import PorpoiseCore
import PorpoiseServices

protocol ItemListViewDelegate: AnyObject {
    func itemList(_ view: ItemListView, open items: [FileItem], inNewTab: Bool)
    func itemList(_ view: ItemListView, menuFor item: FileItem?) -> NSMenu?
    func itemList(_ view: ItemListView, drop urls: [URL], onto folder: URL, operation: NSDragOperation, event: NSEvent?)
    func itemList(_ view: ItemListView, rename item: FileItem, to name: String)
    func itemListDidBecomeActive(_ view: ItemListView)
    func itemList(_ view: ItemListView, hovered item: FileItem?)
    func itemListBackgroundDoubleClicked(_ view: ItemListView)
    func itemList(_ view: ItemListView, middleClicked item: FileItem)
    func itemListQuickLook(_ view: ItemListView)
}

/// Dolphin's KItemListView: one custom-drawn view for Icons, Compact and Details modes.
///
/// Split by concern: `+Layout` (geometry, hit testing), `+Drawing`, `+Mouse` (hover, clicks, rubber band, gestures),
/// `+Keyboard` (navigation, type-ahead), `+Rename`, `+DragDrop`. State the extensions share lives here.
class ItemListView: NSView {
    let model: DirectoryModel
    /// Desktop grids reuse this renderer and interaction; only their cell placement differs.
    var iconsLayout: (() -> NSSize)?
    var drawsBackground = true
    var tracksWithoutKeyWindow = false
    weak var delegate: ItemListViewDelegate?
    /// Column view: where ← and → go (the column before, or the one the current folder opens).
    weak var columnNavigator: ColumnNavigating?
    var isActiveView = true { didSet { if isActiveView != oldValue { needsDisplay = true } } }
    /// Items cut to the clipboard (drawn dimmed); a view opened after the cut starts with them too.
    var cutURLs: Set<URL> = FileOperationsController.shared.cutURLs
    /// Dolphin's selection mode: plain clicks toggle items instead of replacing the selection.
    var selectionModeActive = false
    var mode: ViewMode { model.props.mode }
    /// Details and Columns: one item per row, which never reflow when the view is resized or zoomed.
    var isRowList: Bool { mode == .details || mode == .columns }
    var accessibleItems: [URL: ItemAccessibilityElement] = [:]
    var pendingAccessibilityFocus: URL?
    #if PORPOISE_TEST_HOOKS
    var postFocusForTesting: ((ItemAccessibilityElement, NSAccessibility.Notification) -> Void)?
    #endif

    // MARK: Layout output (+Layout)

    /// Item cells, in row order; sorted by y (Icons, Details) or by x (Compact), which hit testing relies on.
    var frames = ItemCellFrames()
    /// Row topology survives width and icon-size changes; new rows invalidate it.
    var geometryRowsRevision: UInt64?
    var geometryHeaderStarts: [Int] = []
    var treeLinesRevision: UInt64?
    var groupHeaderFrames: [CGRect] = []
    /// Icons: items per row.
    var columns = 1
    /// Compact: items per column.
    var rowsPerColumn = 1
    /// Details column widths; user-set widths are remembered (Settings), Name fills the rest unless resized.
    var columnWidths: [ItemRole: CGFloat] = [:]
    var detailsRoles: [ItemRole] = [.name]
    /// Details tree lines: per row, for each level 0...depth, whether a vertical line continues below.
    var treeLines: [[Bool]] = []
    /// Click targets of the cloud badges drawn so far (row → rect).
    var cloudRects: [Int: CGRect] = [:]
    /// The tooltip shows what the pointed cloud badge means (instead of the item's own tooltip).
    var badgeTipShown = false

    // MARK: Text measurement caches (+Layout)

    /// Widths of strings in `font`: Compact layout measures every name, so zooming a big folder must not re-measure.
    var textWidthCache: [String: CGFloat] = [:]
    /// The widest Compact label belongs to the current rows, not to the pane's dimensions or icon size.
    var compactTextMeasurement: CompactTextMeasurement? {
        didSet {
            if compactTextMeasurement == nil {
                compactTextPreparation = nil
                compactMetadataChangedWhilePreparing = false
            }
        }
    }
    var compactTextPreparation: CompactTextPreparation?
    var isComputingLayout = false
    var compactMetadataChangedWhilePreparing = false
    var isPreparingCompact: Bool { mode == .compact && compactTextPreparation != nil }
    /// Geometry may arrive after a Back restoration or a type-ahead selection.
    var compactPendingScroll: CGPoint?
    /// The clip before measurement shrank the document. An explicit request, even zero, takes precedence.
    var compactLayoutOrigin: CGPoint?
    var compactPendingScrollItem: URL?
    var compactPendingAnchor: (url: URL, offset: CGPoint)?
    var compactPendingRename: (url: URL, userActions: Int)?
    var onCompactLayoutReady: (() -> Void)?
    var scrollOriginForRestoration: CGPoint { compactPendingScroll ?? compactLayoutOrigin ?? visibleRect.origin }
    struct CompactTextMeasurement {
        var revision: UInt64
        let roles: [ItemRole]
        let relativeMinute: Int?
        let width: CGFloat
        let complete: Bool
    }
    #if PORPOISE_TEST_HOOKS
    var textMeasurementCount = 0
    var compactSnapshotMaxMilliseconds: Double = 0
    #endif
    /// Wrapped and elided Icons-mode labels, used by drawing and by hit testing on every mouse move.
    var iconsLabelCache: [IconsLabelKey: (label: NSAttributedString, size: CGSize)] = [:]

    struct IconsLabelKey: Hashable {
        let text: String
        let width: CGFloat
        let maxLines: Int
    }

    // MARK: Interaction state

    var hoverIndex: Int? { didSet { if hoverIndex != oldValue { hoverChanged(oldValue) } } }
    /// The item the delegate was last told is hovered (rows can change under a still pointer).
    var hoveredURL: URL?
    var hoverOnMarker = false
    let hoverFade = HoverFade(name: "list.hover")
    var trackingArea: NSTrackingArea?
    var rubberBand: CGRect?
    var rubberStart: CGPoint?
    var rubberBaseSelection: Set<URL> = []
    /// The drag this view started includes a disk (it can't be moved).
    var draggingVolumes = FileDragSource.DraggedVolumes.none
    /// The item the drag this view started was picked up by: a desktop drop puts it under the pointer.
    var dragAnchor: URL?
    /// Items not drawn and not hit: desktop icons lifted off the desktop by a drag leave a hole until it ends.
    var hiddenItems: Set<Int> = []
    /// The item a press is on: by URL, since a reload during the press can move the rows.
    var mouseDownURL: URL?
    var mouseDownPoint: CGPoint = .zero
    var mouseDownSelectedBefore = false
    /// The items being opened come from a double-click (Column view starts its columns at a double-clicked folder).
    var openingByDoubleClick = false
    /// A click on one of several selected items selects just it after the double-click interval, unless a second
    /// click (a double-click: open them all) comes first.
    var pendingCollapse: DispatchWorkItem?
    /// Tests: what a cloud download would be asked for, instead of asking.
    nonisolated(unsafe) static var downloadForTesting: ((FileItem) -> Void)?
    /// The system's double-click interval (tests shorten it).
    nonisolated(unsafe) static var doubleClickInterval: () -> TimeInterval = { NSEvent.doubleClickInterval }
    var cloudRefreshPending = false
    var typeAhead = ""
    var typeAheadTime = Date.distantPast
    var renameField: NSTextField?
    var renamingItem: FileItem?
    /// Counts key presses and clicks in the list: a command ending later can tell the person acted meanwhile.
    var userActions = 0
    var dropTargetIndex: Int?
    var dropOnBackground = false
    let springLoader = SpringLoader()

    // MARK: Metrics

    static var pad: CGFloat { CGFloat(Settings.shared.appearancePreferences.density.padding) }
    static var sidePadding: CGFloat { DesignStyle.metric("gutter", 20) }
    static var headerHeight: CGFloat { DesignStyle.metric("headerHeight", 26) + DesignStyle.metric("rowTop", 0) }
    var presentation = ItemPresentation()
    var defaultDetailsIcon: CGFloat?
    var adaptiveDetails = false
    /// Margin around the items in Icons and Compact modes.
    static let margin: CGFloat = 8
    /// Details: indentation per tree level.
    static let indentPerLevel: CGFloat = 20
    /// Column view: rows' inset from the column's sides and top, and the room the folder chevron takes at their end.
    static let columnsInset: CGFloat = 8
    static let columnsTop: CGFloat = 6
    static let chevronWidth: CGFloat = 18

    /// The label font, cached: `Settings.labelFont` builds a new NSFont on every call.
    private(set) var font: NSFont
    private(set) var lineHeight: CGFloat
    /// Icon size; `liveIconSize` overrides it during pinch / slider / animated zoom (committed when done).
    var iconSize: CGFloat {
        if let liveIconSize { return liveIconSize }
        if mode == .details, let defaultDetailsIcon { return defaultDetailsIcon }
        if mode == .columns, presentation.styled { return columnIconOverride ?? presentation.columnIcon }
        return model.props.iconSize(for: mode)
    }

    /// Keep a theme default distinct from an explicit zoom, even if they happen to have the same size.
    var columnIconOverride: CGFloat? {
        if let liveIconSize { return liveIconSize }
        let key = ViewMode.columns.rawValue + (model.props.previews ? ".preview" : "")
        guard model.props.sizes[key] != nil || model.props.zoom[key] != nil else { return nil }
        return model.props.iconSize(for: .columns)
    }
    private(set) var liveIconSize: CGFloat?
    /// True while a zoom is being saved (the container then keeps the scroll position).
    private(set) var committingZoom = false
    private var zoomCommitTimer: Timer?
    var relativeDateTimer: Timer?
    private let zoomAnimator = Animator(name: "list.zoom")

    // MARK: Transitions (+Transition)

    /// The one owner of this view's item animations.
    private(set) lazy var transitions = ItemTransitions(list: self)
    var transition: ItemTransition?
    let transitionAnimator = Animator(name: "list.glide")
    /// Items (transition keys) not drawn until another view's flight brings them here.
    var transitionHidden: Set<String> = []
    /// Row per transition key, rebuilt with each layout.
    var rowKeys: [String: Int] = [:]
    var rowKeysRevision: UInt64?
    #if PORPOISE_TEST_HOOKS
    var rowKeyBuildCount = 0
    #endif
    /// Lays out at this width instead of the visible one: the width the view is about to have, while an animation
    /// (the split opening) changes its real width, so items move once, straight to their final places.
    var layoutWidthOverride: CGFloat? { didSet { if layoutWidthOverride != oldValue { relayout() } } }
    var onZoomPreview: ((CGFloat) -> Void)?

    private var observers: [NSObjectProtocol] = []

    init(model: DirectoryModel) {
        self.model = model
        font = Settings.shared.labelFont
        lineHeight = Self.lineHeight(of: font)
        super.init(frame: .zero)
        registerForDraggedTypes(DropTargetPolicy.types)
        observers.append(
            NotificationCenter.default.addObserver(forName: DirectoryModel.gitStatusChanged, object: model, queue: .main) { [weak self] _ in
                self?.needsDisplay = true
            })
        hoverFade.target = { [weak self] in
            guard let self, let i = self.hoverIndex, i < self.model.rows.count else { return nil }
            return self.model.rows[i].item.url
        }
        hoverFade.redraw = { [weak self] u in
            guard let self, let i = self.model.index(of: u), i < self.frames.count else { return }
            self.setNeedsDisplay(self.highlightRect(i).insetBy(dx: -30, dy: -4))
        }
        observers.append(
            NotificationCenter.default.addObserver(forName: Thumbnails.ready, object: nil, queue: .main) { [weak self] n in
                self?.thumbnailReady(n)
            })
        observers.append(
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) {
                [weak self] n in
                guard let self, let changed = n.object as? NSWindow, changed === self.window else { return }
                self.stopRelativeDateRefresh()
                self.thumbnailVisibilityChanged()
                self.needsDisplay = true
            })
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            observers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    guard let self, let changed = note.object as? NSWindow, changed === self.window else { return }
                    self.thumbnailVisibilityChanged()
                })
        }
        observers.append(
            NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let clip = note.object as? NSClipView, clip === self.enclosingScrollView?.contentView else { return }
                self.thumbnailVisibilityChanged()
            })
        observers.append(
            NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
                self?.settingsChanged(key: n.object as? String)
                self?.thumbnailVisibilityChanged()
            })
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Drawn after the items (the desktop's fading names of icons lifted off it).
    func drawOverlays() {}

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        zoomCommitTimer?.invalidate()
        relativeDateTimer?.invalidate()
        Thumbnails.shared.scheduler.requestReconcile()
        hoverFade.stop()
        zoomAnimator.stop()
        transitionAnimator.stop()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopRelativeDateRefresh()
        enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
        thumbnailVisibilityChanged()
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopRelativeDateRefresh()
        thumbnailVisibilityChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        thumbnailVisibilityChanged()
        needsDisplay = true
    }

    override func scroll(_ point: NSPoint) {
        guard isPreparingCompact else { return super.scroll(point) }
        // Committing a pinch replays the pre-layout origin. Keep its original priority.
        if committingZoom {
            compactLayoutOrigin = point
        } else {
            compactPendingScroll = point
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func isOpeningClick(_ event: NSEvent) -> Bool { event.clickCount == 2 }

    /// Shown in place of this list (the app library): focus given to the list goes there instead.
    weak var focusRedirect: NSView?

    override func becomeFirstResponder() -> Bool {
        // Decided on the next turn: the location may change in this one (leaving Applications clears the redirect).
        if focusRedirect != nil, let w = window {
            DispatchQueue.main.async { [weak self] in
                guard let r = self?.focusRedirect, !r.isHiddenOrHasHiddenAncestor else { return }
                w.makeFirstResponder(r)
            }
        }
        delegate?.itemListDidBecomeActive(self)
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    private static func lineHeight(of font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) + 1 }

    /// Model settings are routed by the container. Pure drawing/geometry settings never rebuild its rows.
    private func settingsChanged(key: String?) {
        let layoutKeys: Set<String> = [
            "labelFont", "labelFontSize", "labelWidth", "maxLines", "compactMax", "expandable",
            "allExtensions", "dateStyle", "permStyle", "binaryUnits", "appearancePreferences",
        ]
        let drawingKeys: Set<String> = [
            "appearance", "selectionMarker", "elideMiddle", "entireRow", "pvImages", "pvVideos", "pvDocs",
            "pvText", "pvFonts", "pvFolders", "pvMax", "pvRemote",
        ]
        let changesLayout = key.map(layoutKeys.contains) ?? true
        guard changesLayout || key.map(drawingKeys.contains) == true else { return }
        if key == nil || key == "dateStyle" { stopRelativeDateRefresh() }
        guard changesLayout else { needsDisplay = true; return }
        presentation = ItemPresentation()
        refreshLabelFont()
        if key.map({ ["allExtensions", "dateStyle", "permStyle", "binaryUnits"].contains($0) }) ?? true { compactTextMeasurement = nil }
        iconsLabelCache = [:]
        relayout()
    }

    private var usesRowFont = false
    func refreshLabelFont() {
        usesRowFont = isRowList
        let f = usesRowFont ? presentation.label : Settings.shared.labelFont
        if f != font {
            font = f
            lineHeight = Self.lineHeight(of: f)
            textWidthCache = [:]
            compactTextMeasurement = nil
        }
    }

    func refreshFontAfterModeChange() {
        if usesRowFont != isRowList { refreshLabelFont() }
    }

    private func thumbnailReady(_ n: Notification) {
        guard let url = n.object as? URL else { return }
        // The item itself, or its folder (whose preview shows it, when folders show previews).
        for u in Settings.shared.previewFolders ? [url, url.deletingLastPathComponent()] : [url] {
            if let i = model.index(of: u), i < frames.count { setNeedsDisplay(frames[i].insetBy(dx: -4, dy: -4)) }
        }
    }

    // MARK: - Zoom

    /// Shows a new icon size immediately, keeping the item under `anchor` (or the current one) in place.
    func previewZoom(_ size: CGFloat, anchor: CGPoint? = nil, commitAfter delay: TimeInterval? = 0.35) {
        let s = min(ZoomLevels.maxSize, max(ZoomLevels.minSize, size))
        let vr = visibleRect
        // Anchor: the item under the pointer (or the current item), kept at the same spot on screen.
        var anchorIndex = anchor.flatMap { index(at: $0) }
        if anchorIndex == nil { anchorIndex = model.currentURL.flatMap { model.index(of: $0) } }
        if anchorIndex == nil { anchorIndex = candidateIndexes(in: vr).first }
        if let i = anchorIndex, i >= frames.count { anchorIndex = nil }
        let before = anchorIndex.map { frames[$0].origin } ?? .zero
        transitions.reflow {
            liveIconSize = s
            computeLayout()
            if isPreparingCompact, let i = anchorIndex, model.rows.indices.contains(i) {
                compactPendingAnchor = (model.rows[i].item.url, CGPoint(x: before.x - vr.minX, y: before.y - vr.minY))
            }
            if let i = anchorIndex, i < frames.count {
                let after = frames[i].origin
                let target = CGPoint(x: mode == .compact ? max(0, vr.minX + after.x - before.x) : vr.minX, y: max(0, vr.minY + after.y - before.y))
                scroll(target)
            }
        }
        needsDisplay = true
        onZoomPreview?(s)
        zoomCommitTimer?.invalidate()
        if let d = delay {
            zoomCommitTimer = Timer.scheduledTimer(withTimeInterval: d, repeats: false) { [weak self] _ in self?.commitZoom() }
        }
    }

    /// Animates to a size (Cmd+= / Cmd+-), then commits it.
    func animateZoom(to size: CGFloat) {
        let from = iconSize
        // Huge folders jump straight there: every frame is a full layout.
        zoomAnimator.run(
            duration: model.rows.count > 4000 ? 0 : Motion.zoomStep,
            step: { [weak self] p in self?.previewZoom(from + (size - from) * CGFloat(p), commitAfter: nil) },
            completion: { [weak self] in self?.commitZoom() })
    }

    func commitZoom() {
        zoomCommitTimer?.invalidate()
        guard let s = liveIconSize else { return }
        var p = model.props
        p.setIconSize(s.rounded(), for: p.mode)
        // Saving the size must not move the view: the pinch already placed it around the fingers.
        let origin = scrollOriginForRestoration
        committingZoom = true
        defer { committingZoom = false }
        // The rounded size may hold one item more or less per row: that glides too.
        transitions.reflow {
            liveIconSize = nil
            if p != model.props {
                model.props = p
                model.saveProps()
            } else {
                relayout()
            }
            scroll(origin)
        }
    }
}

// MARK: - Services / Quick Actions (Finder lists them in the context menu)

extension ItemListView: NSServicesMenuRequestor {
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        if let t = sendType, returnType == nil, [.fileURL, FileDragWriter.filenames].contains(t),
            !model.selection.isEmpty, model.selection.allSatisfy(\.isFileURL)
        {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let urls = model.selectedItems.map(\.url)
        guard !urls.isEmpty else { return false }
        pboard.clearContents()
        return pboard.writeObjects(urls as [NSURL])
    }
}

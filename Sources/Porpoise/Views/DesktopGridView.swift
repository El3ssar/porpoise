import AppKit
import PorpoiseCore
import PorpoiseServices

enum DesktopGridCorner: String, Codable, CaseIterable {
    case topLeft, topRight, bottomRight, bottomLeft

    var title: String {
        switch self {
        case .topLeft: "Top Left"
        case .topRight: "Top Right"
        case .bottomRight: "Bottom Right"
        case .bottomLeft: "Bottom Left"
        }
    }

    var startsOnRight: Bool { self == .topRight || self == .bottomRight }
    var startsAtBottom: Bool { self == .bottomLeft || self == .bottomRight }
}

/// Only presentation state. Neither enabling Desktop Mode nor file metadata is persisted here.
struct DesktopGridPreferences: Codable {
    static let key = "desktopGridLayout"
    /// Finder's own arrangement: the first items (the disks) in the top right corner, then down each column.
    var corner: DesktopGridCorner = .topRight
    var positions: [String: [String: Int]] = [:]
    var viewProperties: ViewProperties?
    /// Snap to Grid (nil: on). Optional, as layouts saved before it existed don't have it.
    var snapToGrid: Bool?
    /// With Snap to Grid off: per display, each placed icon's offset from the start corner, as [x, y].
    var freePositions: [String: [String: [Double]]]?

    static func load(from store: UserDefaults) -> Self {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(to store: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { store.set(data, forKey: Self.key) }
    }
}

/// Where a dragged group of desktop icons lands, in columns and rows counted from the start corner. The icon the drag
/// started from (the lead) is always under the pointer, and icons that stay inside the visible grid keep their exact
/// distance from it. Icons pushed past a wall squash against it like something soft: each takes the free cell nearest
/// to where it would have gone, along the wall first, splitting away from the group's middle. It depends only on the
/// pointer's cell, so pulling back gives the original shape again.
enum DesktopGroupFit {
    struct Cell: Hashable { var column: Int, row: Int }

    /// `rows`: the grid's rows (more than fit when there are many icons); `visibleRows`: those on screen, the walls.
    static func place(cells: [Cell], lead: Int, target: Cell, columns: Int, rows: Int, visibleRows: Int) -> [Cell] {
        guard cells.indices.contains(lead), columns > 0, rows > 0 else { return cells }
        let width = columns, height = max(1, min(rows, max(visibleRows, target.row + 1)))
        let dc = target.column - cells[lead].column, dr = target.row - cells[lead].row
        let desired = cells.map { Cell(column: $0.column + dc, row: $0.row + dr) }
        func inside(_ c: Cell, rows: Int) -> Bool { c.column >= 0 && c.column < width && c.row >= 0 && c.row < rows }
        var result = desired
        var taken = Set(desired.filter { inside($0, rows: height) })
        func clamp(_ c: Cell) -> Cell {
            Cell(column: min(max(c.column, 0), width - 1), row: min(max(c.row, 0), height - 1))
        }
        func depth(_ i: Int) -> Int {
            let c = clamp(desired[i])
            return abs(desired[i].column - c.column) + abs(desired[i].row - c.row)
        }
        let overflow = desired.indices.filter { !inside(desired[$0], rows: height) }.sorted {
            (depth($0), cells[$0].column * rows + cells[$0].row) < (depth($1), cells[$1].column * rows + cells[$1].row)
        }
        guard !overflow.isEmpty else { return desired }
        let middle = (
            column: Double(cells.map(\.column).reduce(0, +)) / Double(cells.count),
            row: Double(cells.map(\.row).reduce(0, +)) / Double(cells.count)
        )
        for i in overflow {
            let want = desired[i], p = clamp(want)
            let horizontal = want.column != p.column, vertical = want.row != p.row
            // Along the wall, away from the group's middle (towards higher numbers when on it).
            let alongRows = horizontal && !(vertical && abs(want.row - p.row) > abs(want.column - p.column))
            let side =
                alongRows
                ? (Double(cells[i].row) < middle.row ? -1 : 1) : (Double(cells[i].column) < middle.column ? -1 : 1)
            func inward(_ q: Cell) -> Int {
                (horizontal ? (want.column < 0 ? q.column : width - 1 - q.column) : 0)
                    + (vertical ? (want.row < 0 ? q.row : height - 1 - q.row) : 0)
            }
            func key(_ q: Cell) -> (Int, Int, Int, Int) {
                let step = alongRows ? q.row - p.row : q.column - p.column
                let wrongSide = step != 0 && (step < 0) != (side < 0) ? 1 : 0
                return (abs(q.column - p.column) + abs(q.row - p.row), inward(q), wrongSide, q.column * rows + q.row)
            }
            var best: Cell?
            for limit in [height, rows] where best == nil {
                for column in 0..<width {
                    for row in 0..<limit {
                        let q = Cell(column: column, row: row)
                        guard !taken.contains(q) else { continue }
                        if best.map({ key(q) < key($0) }) ?? true { best = q }
                    }
                }
            }
            guard let best else { continue }
            result[i] = best
            taken.insert(best)
        }
        return result
    }
}

/// Slots are integers measured from the chosen corner, filled in columns. Resizing never creates overlapping cells.
struct DesktopGridGeometry {
    let viewport: NSSize
    let corner: DesktopGridCorner
    let cell: NSSize
    let columns: Int
    let rows: Int
    /// The rows that fit on screen: the desktop's walls even when more rows hold the rest of the icons.
    let visibleRows: Int
    let contentSize: NSSize
    static let inset: CGFloat = 12
    let inset: CGFloat

    init(viewport: NSSize, count: Int, corner: DesktopGridCorner, cellSize: NSSize, inset: CGFloat = Self.inset) {
        self.viewport = viewport
        self.corner = corner
        self.inset = inset
        cell = cellSize
        columns = max(1, Int(max(0, viewport.width - 2 * inset) / cell.width))
        visibleRows = max(1, Int(max(0, viewport.height - 2 * inset) / cell.height))
        rows = max(visibleRows, (count + columns - 1) / columns)
        contentSize = NSSize(
            width: max(viewport.width, cell.width + 2 * inset),
            height: max(viewport.height, CGFloat(rows) * cell.height + 2 * inset))
    }

    var capacity: Int { columns * rows }

    func frame(for slot: Int) -> NSRect {
        let column = slot / rows, row = slot % rows
        let x =
            corner.startsOnRight
            ? contentSize.width - inset - CGFloat(column + 1) * cell.width : inset + CGFloat(column) * cell.width
        let y =
            corner.startsAtBottom
            ? contentSize.height - inset - CGFloat(row + 1) * cell.height : inset + CGFloat(row) * cell.height
        return NSRect(origin: NSPoint(x: x, y: y), size: cell)
    }

    func slot(at point: NSPoint) -> Int? {
        guard NSRect(origin: .zero, size: contentSize).contains(point) else { return nil }
        let x = corner.startsOnRight ? contentSize.width - point.x : point.x
        let y = corner.startsAtBottom ? contentSize.height - point.y : point.y
        let column = min(columns - 1, max(0, Int((x - inset) / cell.width)))
        let row = min(rows - 1, max(0, Int((y - inset) / cell.height)))
        return column * rows + row
    }

    func slots(count: Int, preferred: [Int: Int]) -> [Int] {
        var result = [Int](repeating: -1, count: count), used = Set<Int>()
        for index in 0..<count {
            if let slot = preferred[index], slot >= 0, slot < capacity, used.insert(slot).inserted { result[index] = slot }
        }
        var next = 0
        for index in 0..<count where result[index] == -1 {
            while used.contains(next) { next += 1 }
            result[index] = next
            used.insert(next)
        }
        return result
    }
}

/// One drag of desktop icons, shared by every display's grid: they all show the same listing.
@MainActor enum DesktopDrag {
    /// The dragged icons' pictures, without their names, made as the drag starts (keyed by path).
    static var pictures: [String: NSImage] = [:]
    /// A desktop shows the icons themselves moving, so the drag's pictures are hidden.
    static var picturesHidden = false
    /// The drop rearranged a desktop: icons lifted off any display come back at once.
    static var droppedOnGrid = false
    /// The grid showing where the icons go now, for the source's check that the pointer really left it.
    static weak var previewing: DesktopGridView?
    /// Posted by the drag's source as it ends, with the operation's raw value.
    static let ended = Notification.Name("PorpoiseDesktopDragEnded")

    static func picture(for url: URL) -> NSImage? { pictures[url.standardizedFileURL.path] }
}

extension ItemListView {
    /// Only a live transparent desktop needs contrast against arbitrary wallpaper. An embedded grid
    /// keeps the browser renderer, including when previewing a custom palette.
    var onStyledDesktop: Bool { presentation.styled && (self as? DesktopGridView)?.onDesktop == true }

    func drawDesktopIconBacking(in rect: CGRect) {
        let radius = Tokens.Radius.card + 1
        let backing = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.black.withAlphaComponent(DesignStyle.opaque ? 1 : 0.30).setFill()
        backing.fill()
        NSColor.white.withAlphaComponent(Theme.increasedContrast ? 1 : 0.68).setStroke()
        backing.lineWidth = Theme.increasedContrast ? 2 : 1
        backing.stroke()
    }

    /// Keep the browser's text measurements for renaming, wrapped names and inline tags.
    func prepareDesktopLabel(_ label: NSMutableAttributedString, width: CGFloat, selected: Bool, hidden: Bool) {
        let range = NSRange(location: 0, length: label.length)
        if !selected { label.addAttribute(.foregroundColor, value: NSColor.white.withAlphaComponent(hidden ? 0.65 : 1), range: range) }
        if Settings.shared.labelFontName.isEmpty {
            let face = DesignStyle.font(size: font.pointSize, weight: .semibold)
            if (label.string as NSString).size(withAttributes: [.font: face]).width <= width {
                label.addAttribute(.font, value: face, range: range)
            }
        }
        let shadow = NSShadow()
        shadow.shadowOffset = CGSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.94)
        shadow.shadowBlurRadius = 4
        shadow.set()
    }
}

/// Placement belongs to the desktop. ItemListView still handles drawing, selection, accessibility and transitions.
final class DesktopGridView: ItemListView {
    var scope = ""
    var corner = DesktopGridCorner.topRight
    var preferred: [Int: Int] = [:]
    private(set) var slots: [Int] = []
    private(set) var geometry = DesktopGridGeometry(viewport: .zero, count: 0, corner: .topLeft, cellSize: NSSize(width: 112, height: 120))
    var onRearrange: (([String: Int]) -> Void)?
    /// Snap to Grid off: icons placed by hand keep exactly where they were dropped, as offsets from the start corner.
    var snapsToGrid = true
    var freeOrigins: [String: CGPoint] = [:]
    var onFreeRearrange: (([String: CGPoint]) -> Void)?
    /// Where every icon is without a drag in progress. While desktop icons are dragged over empty space, `preview`
    /// moves the real icons where the drop would put them (`frames`); the drag shows no ghosts meanwhile.
    private(set) var baseFrames: [CGRect] = []
    private var preview: [Int: CGRect]?
    /// Icons the drag took off the desktop (to the Dock, a window, a folder): their places stay empty, their names fade
    /// where they were, and they come back only if the drop leaves the files here (a copy, a cancel).
    private(set) var lifted: Set<URL> = []
    private var dragEndHeard = false
    private var liftedSelection: Set<URL> = []
    private var releasedFor: TimeInterval = 0
    private var liftWatchdog: Timer?
    private var holdTimer: Timer?
    private var labelFades: [(image: NSImage, rect: CGRect)] = []
    private var labelFadeStart: TimeInterval = 0
    private var labelFadeTimer: Timer?
    static let labelFadeDuration: TimeInterval = 0.15
    /// After a move or a Trash drop, icons still listed after this long come back (a failed eject, a cancelled move).
    var liftHold: TimeInterval = 3
    /// A plain click on empty desktop space: macOS's wallpaper click, which Porpoise's surface receives instead.
    var onBackgroundClick: (() -> Void)?
    var scrollToCornerAfterLayout = true
    var onDesktop = false {
        didSet { drawsBackground = !onDesktop; tracksWithoutKeyWindow = onDesktop; updateTrackingAreas() }
    }
    override init(model: DirectoryModel) {
        super.init(model: model)
        iconsLayout = { [weak self] in self?.placeItems() ?? .zero }
        NotificationCenter.default.addObserver(self, selector: #selector(desktopDragEnded(_:)), name: DesktopDrag.ended, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    var itemKeys: [String] { model.rows.map { $0.item.url.absoluteString } }
    var isAnimating: Bool { transitionAnimator.isRunning }

    private func placeItems() -> NSSize {
        var cell = iconsCellSize
        if onStyledDesktop {
            // Reserve breathing room for the label pill and icon edge without clipping multi-line
            // names or metadata. Keep all custom label widths and scale up for large type.
            cell.height = max(cell.height, iconSize + lineHeight + 3 * Self.pad + 15)
            if Settings.shared.iconsLabelWidthIndex == 1 {
                cell.width = max(iconSize + 4 * Self.pad + 12, 121 * max(1, font.pointSize / Tokens.FontSize.body))
            }
        }
        geometry = DesktopGridGeometry(
            viewport: NSSize(width: visibleWidth, height: visibleHeight), count: model.rows.count,
            corner: corner, cellSize: cell, inset: ItemListView.margin)
        if snapsToGrid || freeOrigins.isEmpty {
            slots = geometry.slots(count: model.rows.count, preferred: preferred)
            baseFrames = slots.map { geometry.frame(for: $0) }
        } else {
            placeFreely()
        }
        var shown = baseFrames
        for (index, frame) in preview ?? [:] where shown.indices.contains(index) { shown[index] = frame }
        // Lifted icons whose files went away (moved, trashed, ejected) are simply gone.
        lifted = lifted.filter { model.index(of: $0) != nil }
        hiddenItems = Set(lifted.compactMap { model.index(of: $0) })
        if lifted.isEmpty { stopLiftTimers() }
        frames = ItemCellFrames(count: model.rows.count, materialized: shown)
        columns = geometry.columns
        rowsPerColumn = geometry.rows
        let extent = baseFrames.reduce(CGRect.zero) { $0.union($1) }
        return NSSize(
            width: max(geometry.contentSize.width, extent.maxX + geometry.inset),
            height: max(geometry.contentSize.height, extent.maxY + geometry.inset))
    }

    /// A free offset from the start corner, as a frame origin in the view, and back (the same mirror both ways).
    func mirrored(_ point: CGPoint) -> CGPoint {
        let size = geometry.contentSize, cell = geometry.cell
        return CGPoint(
            x: corner.startsOnRight ? size.width - point.x - cell.width : point.x,
            y: corner.startsAtBottom ? size.height - point.y - cell.height : point.y)
    }

    /// Icons with a free position sit there; the others fill the grid's cells that none of those covers.
    private func placeFreely() {
        let keys = itemKeys, cell = geometry.cell
        var placed = [CGRect?](repeating: nil, count: keys.count)
        for (index, key) in keys.enumerated() {
            if let origin = freeOrigins[key] { placed[index] = CGRect(origin: mirrored(origin), size: cell) }
        }
        let taken = placed.compactMap { $0?.insetBy(dx: 8, dy: 8) }
        var next = 0
        slots = []
        baseFrames = []
        for index in keys.indices {
            if let frame = placed[index] {
                baseFrames.append(frame)
                slots.append(geometry.slot(at: NSPoint(x: frame.midX, y: frame.midY)) ?? 0)
                continue
            }
            while next < geometry.capacity, taken.contains(where: { $0.intersects(geometry.frame(for: next)) }) { next += 1 }
            let slot = next < geometry.capacity ? next : index % max(1, geometry.capacity)
            next += 1
            slots.append(slot)
            baseFrames.append(geometry.frame(for: slot))
        }
    }

    override func layout() {
        super.layout()
        let viewport = NSSize(width: visibleWidth, height: visibleHeight)
        if viewport != geometry.viewport { transitions.change(.reflow, pictures: false) { relayout() } }
        if scrollToCornerAfterLayout, visibleHeight > 0 {
            scrollToCornerAfterLayout = false
            scroll(NSPoint(x: 0, y: corner.startsAtBottom ? max(0, geometry.contentSize.height - visibleHeight) : 0))
        }
    }

    // The desktop stays in place after opening: rapid double-clicks can continue with counts 4, 6, …
    override func isOpeningClick(_ event: NSEvent) -> Bool { event.clickCount > 0 && event.clickCount.isMultiple(of: 2) }
    override var needsPanelToBecomeKey: Bool { onDesktop }

    /// Whether the click going on started with something to put away first: a selection, or a name being edited.
    private var clickHadWork = false

    override func mouseDown(with event: NSEvent) {
        if !lifted.isEmpty { reveal() }
        clickHadWork = !model.selection.isEmpty || isRenaming
        if onDesktop { window?.makeKey() }
        super.mouseDown(with: event)
    }

    /// Selection by dragging a band, modified clicks and right clicks stay Porpoise's; only a plain click on empty space
    /// (the pointer barely moved) is the wallpaper click. A click that only deselects icons (or ends a rename) is just
    /// that: the windows stay where they are, whatever Stage Manager or Show Desktop did with them. The next click on
    /// empty space, with nothing selected, reveals or brings them back.
    override func mouseUp(with event: NSEvent) {
        let band = rubberBand.map { $0.width > 4 || $0.height > 4 } ?? false
        let plain = event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
        let background =
            onDesktop && rubberStart != nil && !band && plain && event.clickCount == 1 && !SecondaryClick.matches(event) && !clickHadWork
        super.mouseUp(with: event)
        if background { onBackgroundClick?() }
    }

    /// Only a drop back onto desktop space rearranges cells. Folders and external files use the browser's target. A
    /// folder counts where it was before the drag moved anything, so the icons slide back and the folder takes the drop.
    private func rearrangementPoint(_ sender: NSDraggingInfo) -> NSPoint? {
        guard let source = sender.draggingSource as? DesktopGridView, source.model === model else { return nil }
        let operation = DropTargetPolicy.operation(for: sender)
        // A drag with a disk only copies or links, which on empty desktop space still just moves the icons.
        guard operation == .generic || operation == .move || source.draggingVolumes != .none else { return nil }
        let point = convert(sender.draggingLocation, from: nil)
        let urls = DropTargetPolicy.urls(sender)
        let dragged = Set(urls.compactMap { model.index(of: $0) })
        let folder = baseFrames.indices.first { index in
            !dragged.contains(index) && baseFrames[index].contains(point) && model.rows[index].item.isBrowsableFolder
        }
        guard visibleRect.contains(point), geometry.slot(at: point) != nil, folder == nil,
            !urls.isEmpty, urls.allSatisfy({ model.index(of: $0) != nil })
        else { return nil }
        return point
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if let point = rearrangementPoint(sender) {
            setDropTarget(nil, background: false)
            showPreview(of: sender, at: point)
            return .move
        }
        leave(sender)
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let sender { leave(sender) }
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        if preview != nil {
            preview = nil
            relayout()
        }
        if DesktopDrag.previewing === self { DesktopDrag.previewing = nil }
        super.draggingEnded(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let point = rearrangementPoint(sender) else {
            leave(sender)
            return super.performDragOperation(sender)
        }
        let urls = DropTargetPolicy.urls(sender)
        setDropTarget(nil, background: false)
        DropTargetPolicy.dragEnded()
        DesktopDrag.droppedOnGrid = true
        let source = sender.draggingSource as? DesktopGridView
        if snapsToGrid {
            moveItems(urls, to: point, anchor: source?.dragAnchor)
        } else {
            placeFreely(urls, at: point, source: source)
        }
        preview = nil
        DesktopDrag.picturesHidden = false
        relayout()
        return true
    }

    // MARK: Moving the icons themselves while they are dragged

    private func showPreview(of sender: NSDraggingInfo, at point: NSPoint) {
        let urls = DropTargetPolicy.urls(sender), source = sender.draggingSource as? DesktopGridView
        // Back from the Dock or a window: the icons come back where the pointer holds them, not from home.
        let returning = !lifted.isEmpty
        if returning {
            model.selection.formUnion(liftedSelection)
            liftedSelection = []
            lifted = []
            stopLiftTimers()
            labelFades = []
        }
        let next: [Int: CGRect]
        if snapsToGrid {
            // Nil: the icons are where they would land.
            let positions = rearranged(urls, to: point, anchor: source?.dragAnchor) ?? [:]
            next = Dictionary(
                uniqueKeysWithValues: itemKeys.enumerated().compactMap { index, key in
                    positions[key].map { (index, geometry.frame(for: $0)) }
                })
        } else {
            next = freeFrames(urls, at: point, source: source)
        }
        hidePictures(sender)
        DesktopDrag.previewing = self
        guard next != preview || returning else { return }
        let first = preview == nil && !returning
        preview = next
        // Into cells: a glide, as the grid snaps. Free, or back from off the desktop: exactly under the pointer.
        if (snapsToGrid && !returning) || first { transitions.change(.reflow, pictures: false) { relayout() } } else { relayout() }
    }

    // MARK: Lifting icons off the desktop

    /// The drag is over a folder or off the desktop. Moving desktop icons lift: the pictures (no names) take over where
    /// the icons are, their places stay empty and their names fade there; icons they had pushed aside glide home.
    /// A copy leaves the originals where they are, so they show at home as usual.
    private func leave(_ sender: NSDraggingInfo) {
        let source = sender.draggingSource as? ItemListView
        let ours = source?.model === model
        let operation = DropTargetPolicy.operation(for: sender)
        // Disks only copy, link or eject: dragged to the Dock they are on their way out too.
        guard ours, operation == .move || operation == .generic || source?.draggingVolumes == .ejectable else {
            showPictures(sender)
            if !lifted.isEmpty { reveal() }
            if preview != nil {
                preview = nil
                relayout()
            }
            if DesktopDrag.previewing === self { DesktopDrag.previewing = nil }
            return
        }
        guard lifted.isEmpty else { return }
        let indexes = DropTargetPolicy.urls(sender).compactMap { model.index(of: $0) }
        guard !indexes.isEmpty else { return }
        captureLabels(indexes)
        showPictures(sender)
        lifted = Set(indexes.map { model.rows[$0].item.url })
        // What can't be seen isn't selected either (⌘⌫ or Quick Look during the hold); a return selects them again.
        liftedSelection = model.selection.intersection(lifted)
        model.selection.subtract(lifted)
        dragEndHeard = false
        releasedFor = 0
        preview = nil
        if DesktopDrag.previewing === self { DesktopDrag.previewing = nil }
        transitions.change(.reflow, pictures: false) { relayout() }
        startLiftWatchdog()
    }

    /// The icons themselves show where they go: the drag's own pictures are hidden while over empty desktop space.
    private func hidePictures(_ sender: NSDraggingInfo) {
        guard !DesktopDrag.picturesHidden else { return }
        DesktopDrag.picturesHidden = true
        sender.enumerateDraggingItems(options: [], for: self, classes: [NSURL.self], searchOptions: [:]) { item, _, _ in
            item.imageComponentsProvider = nil
        }
    }

    /// The pictures come back exactly where the moving icons are now, so nothing jumps under the pointer.
    private func showPictures(_ sender: NSDraggingInfo) {
        guard DesktopDrag.picturesHidden else { return }
        DesktopDrag.picturesHidden = false
        sender.enumerateDraggingItems(options: [], for: self, classes: [NSURL.self], searchOptions: [:]) { [weak self] item, _, _ in
            guard let self, let url = item.item as? URL, let index = self.model.index(of: url) else { return }
            let picture = DesktopDrag.picture(for: url) ?? Icons.shared.image(for: self.model.rows[index].item, size: self.iconSize)
            item.setDraggingFrame(self.iconRect(index), contents: picture)
        }
    }

    /// The names of lifted icons stay a moment where the icons were, fading out.
    private func captureLabels(_ indexes: [Int]) {
        // One picture of what is on screen, from which each name is cut: one draw, however many icons.
        let rects = indexes.prefix(200).map { nameTextRect($0).insetBy(dx: -2, dy: -2) }.filter { $0.intersects(visibleRect) }
        let area = rects.reduce(CGRect.null) { $0.union($1) }.intersection(visibleRect)
        labelFades = []
        if !area.isNull, area.width > 0, area.height > 0, let rep = bitmapImageRepForCachingDisplay(in: area) {
            cacheDisplay(in: area, to: rep)
            let scale = CGFloat(rep.pixelsWide) / area.width
            if let whole = rep.cgImage {
                labelFades = rects.compactMap { rect in
                    let part = rect.intersection(area)
                    // The view is flipped, as the bitmap's rows are: both count down from the top.
                    let pixels = CGRect(
                        x: (part.minX - area.minX) * scale, y: (part.minY - area.minY) * scale,
                        width: part.width * scale, height: part.height * scale
                    ).integral
                    guard let cut = whole.cropping(to: pixels) else { return nil }
                    return (NSImage(cgImage: cut, size: part.size), part)
                }
            }
        }
        labelFadeStart = ProcessInfo.processInfo.systemUptime
        labelFadeTimer?.invalidate()
        labelFadeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                self.needsDisplay = true
                if ProcessInfo.processInfo.systemUptime - self.labelFadeStart > Self.labelFadeDuration {
                    self.labelFades = []
                    timer.invalidate()
                }
            }
        }
        if let labelFadeTimer { RunLoop.main.add(labelFadeTimer, forMode: .common) }
    }

    override func drawOverlays() {
        guard !labelFades.isEmpty else { return }
        let alpha = max(0, 1 - (ProcessInfo.processInfo.systemUptime - labelFadeStart) / Self.labelFadeDuration)
        for (image, rect) in labelFades { image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha) }
    }

    /// The drag ended (posted by its source). Icons come back unless their files are leaving: a drop on a desktop, a
    /// copy or link, or a cancel brings them home; after a move or a Trash drop they stay away while the listing drops
    /// them, and any still listed come back after `liftHold` (a failed eject or move).
    @objc private func desktopDragEnded(_ notification: Notification) {
        dragEndHeard = true
        liftWatchdog?.invalidate()
        liftWatchdog = nil
        guard !lifted.isEmpty else { return }
        let operation = NSDragOperation(rawValue: (notification.object as? UInt) ?? 0)
        // Porpoise's own drops report .generic (they may ask move or copy): the files may be leaving, so hold.
        guard !DesktopDrag.droppedOnGrid, operation.contains(.move) || operation.contains(.delete) || operation.contains(.generic)
        else { return reveal() }
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: liftHold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.reveal() }
        }
    }

    /// Lifted icons show at home again.
    func reveal() {
        stopLiftTimers()
        labelFades = []
        guard !lifted.isEmpty else { return }
        model.selection.formUnion(liftedSelection.filter { model.index(of: $0) != nil })
        liftedSelection = []
        lifted = []
        relayout()
    }

    /// While lifted, a drag whose end was never reported (the app lost the drag) doesn't leave holes: once the mouse
    /// has been up for a second, the icons come back.
    private func startLiftWatchdog() {
        liftWatchdog?.invalidate()
        liftWatchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                guard !self.dragEndHeard else { return }
                self.releasedFor = NSEvent.pressedMouseButtons == 0 ? self.releasedFor + 0.5 : 0
                // Long enough for a slow target to accept a drop without the icons flashing home first.
                if self.releasedFor >= 3 { self.reveal() }
            }
        }
        if let liftWatchdog { RunLoop.main.add(liftWatchdog, forMode: .common) }
    }

    private func stopLiftTimers() {
        liftWatchdog?.invalidate()
        liftWatchdog = nil
        holdTimer?.invalidate()
        holdTimer = nil
    }

    /// Snap to Grid off: the icons keep their offsets from the one the drag started from, which lands where the pointer
    /// holds it (kept on the desktop). Icons that would leave the desktop squash against its edge instead: each takes
    /// the free spot nearest to where it would have gone, on a cell-sized lattice around it, so none covers another.
    private func freeFrames(_ urls: [URL], at point: NSPoint, source: DesktopGridView?) -> [Int: CGRect] {
        let moving = urls.compactMap { model.index(of: $0) }.filter { baseFrames.indices.contains($0) }
        guard !moving.isEmpty else { return [:] }
        let anchor = source?.dragAnchor.flatMap { model.index(of: $0) }.flatMap { moving.contains($0) ? $0 : nil } ?? moving[0]
        let held =
            source.map { source -> CGPoint in
                guard let index = source.dragAnchor.flatMap({ source.model.index(of: $0) }), source.baseFrames.indices.contains(index)
                else { return CGPoint(x: geometry.cell.width / 2, y: geometry.cell.height / 2) }
                let frame = source.baseFrames[index]
                return CGPoint(x: source.mouseDownPoint.x - frame.minX, y: source.mouseDownPoint.y - frame.minY)
            } ?? CGPoint(x: geometry.cell.width / 2, y: geometry.cell.height / 2)
        // The part of the desktop on screen, wherever it is scrolled.
        let bounds = visibleRect.width > 0 && visibleRect.height > 0 ? visibleRect : NSRect(origin: .zero, size: geometry.contentSize)
        func clamped(_ frame: CGRect) -> CGRect {
            frame.offsetBy(
                dx: min(max(0, bounds.minX - frame.minX), bounds.maxX - frame.maxX),
                dy: min(max(0, bounds.minY - frame.minY), bounds.maxY - frame.maxY))
        }
        let leadFrame = clamped(
            baseFrames[anchor].offsetBy(
                dx: point.x - held.x - baseFrames[anchor].minX, dy: point.y - held.y - baseFrames[anchor].minY))
        let dx = leadFrame.minX - baseFrames[anchor].minX, dy = leadFrame.minY - baseFrames[anchor].minY
        let cell = geometry.cell
        // Placed icons by cell-sized bucket: each check looks at the few buckets around a spot, not every icon.
        var result: [Int: CGRect] = [:], placed: [Int64: [CGRect]] = [:]
        func bucket(_ x: CGFloat, _ y: CGFloat) -> Int64 {
            Int64(floor(x / cell.width)) << 32 | Int64(UInt32(bitPattern: Int32(floor(y / cell.height))))
        }
        func place(_ frame: CGRect) { placed[bucket(frame.midX, frame.midY), default: []].append(frame.insetBy(dx: 8, dy: 8)) }
        func free(_ frame: CGRect) -> Bool {
            let core = frame.insetBy(dx: 8, dy: 8)
            for x in -1...1 {
                for y in -1...1 {
                    let key = bucket(frame.midX + CGFloat(x) * cell.width, frame.midY + CGFloat(y) * cell.height)
                    if placed[key]?.contains(where: { $0.intersects(core) }) == true { return false }
                }
            }
            return true
        }
        var outside: [(index: Int, depth: CGFloat)] = []
        for index in moving {
            let frame = baseFrames[index].offsetBy(dx: dx, dy: dy)
            if bounds.contains(frame) {
                result[index] = frame
                place(frame)
            } else {
                let inside = clamped(frame)
                outside.append((index, abs(inside.minX - frame.minX) + abs(inside.minY - frame.minY)))
            }
        }
        for (index, _) in outside.sorted(by: { ($0.depth, $0.index) < ($1.depth, $1.index) }) {
            let start = clamped(baseFrames[index].offsetBy(dx: dx, dy: dy))
            var chosen = start
            // Rings of cell-sized steps around the spot on the edge, nearest first, until one is free.
            search: for ring in 0...24 {
                for x in -ring...ring {
                    for y in -ring...ring where max(abs(x), abs(y)) == ring {
                        let candidate = clamped(start.offsetBy(dx: CGFloat(x) * cell.width, dy: CGFloat(y) * cell.height))
                        if free(candidate) {
                            chosen = candidate
                            break search
                        }
                    }
                }
            }
            result[index] = chosen
            place(chosen)
        }
        return result
    }

    private func placeFreely(_ urls: [URL], at point: NSPoint, source: DesktopGridView?) {
        let moved = freeFrames(urls, at: point, source: source)
        guard !moved.isEmpty else { return }
        var origins = freeOrigins
        // Every icon gets a free place of its own once one is placed by hand, so none of them moves on its own later.
        for (index, key) in itemKeys.enumerated() where origins[key] == nil && baseFrames.indices.contains(index) {
            origins[key] = mirrored(baseFrames[index].origin)
        }
        for (index, frame) in moved { origins[itemKeys[index]] = mirrored(frame.origin) }
        guard origins != freeOrigins else { return }
        onFreeRearrange?(origins)
    }

    func moveItem(at index: Int, to point: NSPoint) {
        guard model.rows.indices.contains(index) else { return }
        moveItems([model.rows[index].item.url], to: point, anchor: model.rows[index].item.url)
    }

    func moveItems(_ urls: [URL], to point: NSPoint, anchor: URL?) {
        if let positions = rearranged(urls, to: point, anchor: anchor) { onRearrange?(positions) }
    }

    /// As in Finder, the icons move together and keep their arrangement: the one the drag started from (`anchor`) lands
    /// in the cell under the pointer, and the others keep their distance from it in columns and rows. The group is kept
    /// inside the grid. Icons already in the cells it lands on take the cells it left. Nil: nothing would change.
    func rearranged(_ urls: [URL], to point: NSPoint, anchor: URL?) -> [String: Int]? {
        let keys = Set(urls.compactMap { model.index(of: $0).map { model.rows[$0].item.url.absoluteString } })
        let moving = itemKeys.filter(keys.contains)
        guard !moving.isEmpty, slots.count == itemKeys.count, let target = geometry.slot(at: point) else { return nil }
        var positions = Dictionary(uniqueKeysWithValues: zip(itemKeys, slots))
        let original = positions
        let rows = geometry.rows, columns = max(geometry.columns, (geometry.capacity + rows - 1) / rows)
        func cell(_ slot: Int) -> (column: Int, row: Int) { (slot / rows, slot % rows) }
        let anchorKey = anchor.flatMap { model.index(of: $0) }.map { model.rows[$0].item.url.absoluteString }
        let lead = anchorKey.flatMap { keys.contains($0) ? $0 : nil } ?? moving[0]
        let cells = moving.compactMap { positions[$0].map(cell) }
        guard cells.count == moving.count, positions[lead] != nil else { return nil }
        let to = cell(target)
        let leadIndex = moving.firstIndex(of: lead) ?? 0
        let placed = DesktopGroupFit.place(
            cells: cells.map { DesktopGroupFit.Cell(column: $0.column, row: $0.row) }, lead: leadIndex,
            target: DesktopGroupFit.Cell(column: to.column, row: to.row), columns: columns, rows: rows,
            visibleRows: geometry.visibleRows)
        let destinations = placed.map { $0.column * rows + $0.row }
        let occupied = Set(destinations)
        let sources = Set(cells.map { $0.column * rows + $0.row })
        let vacated = sources.subtracting(occupied).sorted()
        let displaced = zip(itemKeys, slots).filter { !keys.contains($0.0) && occupied.contains($0.1) }.sorted { $0.1 < $1.1 }.map(\.0)
        for (key, slot) in zip(displaced, vacated) { positions[key] = slot }
        for (key, slot) in zip(moving, destinations) { positions[key] = slot }
        return positions == original ? nil : positions
    }

    func stopPresentation() {
        cancelRename()
        pendingCollapse?.cancel()
        pendingCollapse = nil
        hoverIndex = nil
        hoverFade.stop()
        transitions.navigate()
        setDropTarget(nil, background: false)
        preview = nil
        DesktopDrag.picturesHidden = false
        reveal()
        labelFadeTimer?.invalidate()
    }
}

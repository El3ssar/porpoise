import AppKit
import PorpoiseCore
import PorpoiseServices

/// Items beyond this many are dragged without their own drag image.
private let maxDragImages = 200

// MARK: - Drag source

extension ItemListView: NSDraggingSource {
    func startDrag(from i: Int, event: NSEvent) {
        let url = model.rows[i].item.url
        dragAnchor = url
        if !model.selection.contains(url) { model.selection = [url] }
        let items = model.rows.enumerated().filter { model.selection.contains($0.element.item.url) }
        draggingVolumes = FileDragSource.volumes(in: items.map(\.element.item.url))
        // Disks to eject: Porpoise's Eject symbol on the Dock's Trash, or on the dragged pictures without Accessibility.
        let ejecting = draggingVolumes == .ejectable && Settings.shared.desktopEjectBadge
        let onTrash = ejecting && TrashEjectBadge.canFollowTrash
        // Desktop icons: the same pictures (no names; the Eject badge when it can't go on the Trash) serve the whole drag,
        // also when they come back after the icons moved themselves over the desktop.
        let desktop = iconsLayout != nil
        if desktop {
            DesktopDrag.pictures = [:]
            DesktopDrag.picturesHidden = false
            DesktopDrag.droppedOnGrid = false
        }
        let drag = FileDragSource.items(items.map(\.element.item.url)) { n in
            guard n < maxDragImages else { return nil }
            let (idx, r) = items[n]
            let icon = Icons.shared.image(for: r.item, size: iconSize)
            let picture = ejecting && !onTrash ? TrashEjectBadge.badged(icon, size: iconSize) : icon
            if desktop { DesktopDrag.pictures[r.item.url.standardizedFileURL.path] = picture }
            return (iconRect(idx < frames.count ? idx : i), picture)
        }
        if onTrash { TrashEjectBadge.shared.show() }
        FileDragSource.begin(drag, from: self, event: event, keepsArrangement: iconsLayout != nil)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        FileDragSource.mask(for: context, volumes: draggingVolumes)
    }

    /// A desktop drag whose pictures a desktop hid, when the pointer left it without that desktop hearing (a fast flick
    /// onto the Dock): the pictures come back here.
    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        guard iconsLayout != nil, DesktopDrag.picturesHidden else { return }
        if let grid = DesktopDrag.previewing, let window = grid.window, window.frame.contains(screenPoint) { return }
        DesktopDrag.picturesHidden = false
        session.enumerateDraggingItems(options: [], for: nil, classes: [NSURL.self], searchOptions: [:]) { item, _, _ in
            guard let url = item.item as? URL, let picture = DesktopDrag.picture(for: url) else { return }
            item.setDraggingFrame(item.draggingFrame, contents: picture)
        }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        TrashEjectBadge.shared.hide()
        if iconsLayout != nil {
            DesktopDrag.picturesHidden = false
            NotificationCenter.default.post(name: DesktopDrag.ended, object: operation.rawValue)
            DesktopDrag.pictures = [:]
            DesktopDrag.droppedOnGrid = false
        }
        FileDragSource.ended(session, operation: operation, window: window)
        dragAnchor = nil
        // The press that started it is over (no mouse-up comes to the view after a drag).
        if mode == .columns { columnNavigator?.columnMouseUp(self) }
    }
}

// MARK: - Drop target

extension ItemListView {
    /// The folder a drop at `p` goes into: the folder item under it, or the shown location.
    func dropFolder(at p: CGPoint) -> (URL, Int?) {
        if let i = index(at: p), model.rows[i].item.isBrowsableFolder {
            let u = model.rows[i].item.url
            // A share in Network (smb://…) is no folder to copy into until it is mounted.
            if u.isFileURL || RemoteFS.isRemote(u) { return (u, i) }
        }
        return (model.location, nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !model.isSearching else { return [] }
        let (folder, idx) = dropFolder(at: convert(sender.draggingLocation, from: nil))
        guard DropTargetPolicy.accepts(DropTargetPolicy.urls(sender), into: folder) else {
            setDropTarget(nil, background: false)
            return []
        }
        setDropTarget(idx, background: idx == nil)
        // Resting on a folder opens it (Settings › Open folders during drag).
        springLoader.hover(Settings.shared.openFoldersDuringDrag ? idx : nil) { [weak self] in
            guard let self, let i = self.dropTargetIndex, i < self.model.rows.count, self.model.rows[i].item.isBrowsableFolder else { return }
            let folder = self.model.rows[i].item
            // The rows are about to change: the index must not mark an item of the new folder.
            self.setDropTarget(nil, background: false)
            self.delegate?.itemList(self, open: [folder], inNewTab: false)
        }
        return DropTargetPolicy.operation(for: sender)
    }

    func setDropTarget(_ i: Int?, background: Bool) {
        if i == nil { springLoader.cancel() }
        if i != dropTargetIndex || background != dropOnBackground {
            dropTargetIndex = i
            dropOnBackground = background
            needsDisplay = true
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { setDropTarget(nil, background: false) }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        DropTargetPolicy.dragEnded()
        setDropTarget(nil, background: false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let (folder, _) = dropFolder(at: convert(sender.draggingLocation, from: nil))
        let urls = DropTargetPolicy.urls(sender)
        setDropTarget(nil, background: false)
        DropTargetPolicy.dragEnded()
        guard !urls.isEmpty else { return false }
        delegate?.itemList(self, drop: urls, onto: folder, operation: DropTargetPolicy.operation(for: sender), event: nil)
        return true
    }
}

/// Drag pasteboard data for one file: its file URL, and on the first item also the classic
/// NSFilenamesPboardType list that Chrome, Electron, Qt and Java apps read (Finder provides both).
final class FileDragWriter: NSObject, NSPasteboardWriting {
    static let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    /// What Finder adds for each dragged item (its file reference URL). The Dock's Trash turns into Eject only for a
    /// disk dragged with it.
    static let finderNode = NSPasteboard.PasteboardType("com.apple.finder.node")
    let url: URL
    let allURLs: [URL]?
    private let isVolume: Bool

    init(url: URL, allURLs: [URL]?, isVolume: Bool = false) {
        self.url = url
        self.allURLs = allURLs
        self.isVolume = isVolume
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        guard url.isFileURL else { return [.URL] }
        return [.fileURL] + (isVolume ? [Self.finderNode] : []) + (allURLs != nil ? [Self.filenames] : [])
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .fileURL, .URL: return url.absoluteString
        case Self.finderNode:
            // Swift's URL turns a file reference back into a path, so it is asked of NSURL itself.
            let reference = (url as NSURL).perform(#selector(NSURL.fileReferenceURL))?.takeUnretainedValue() as? NSURL
            return reference?.absoluteString ?? url.absoluteString
        case Self.filenames: return allURLs?.filter(\.isFileURL).map(\.path)
        default: return nil
        }
    }
}

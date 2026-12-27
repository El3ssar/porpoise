import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

/// Panels › Shelf (F8): references collected from any folder, search or server, kept until an operation runs on
/// them. Items that went missing or whose disk isn't connected stay on the shelf, shown as such.
final class ShelfPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    /// The folder the window shows (where Copy Here and Move Here put things).
    var currentFolder: (() -> URL?)?
    /// Opens a folder in the window.
    var openFolder: ((URL) -> Void)?

    private let store: ShelfStore
    private let shelves = NSPopUpButton()
    private let count = NSTextField(labelWithString: "")
    private let footerCount = NSTextField(labelWithString: "")
    private let addShelf = NSButton()
    private let tray = NSImageView()
    private var compact: Bool { DesignStyle.option("sidebarPicker", "segmented") == "compact" && bounds.width >= 145 }
    private let table = ShelfTableView()
    private let scroll = NSScrollView()
    private let copyHere = ShelfActionButton(title: "Copy Here", target: nil, action: nil)
    private let moveHere = ShelfActionButton(title: "Move Here", target: nil, action: nil)
    private let separator = NSView()
    private var headerTop: NSLayoutConstraint?
    private var listGap: NSLayoutConstraint?
    private var horizontalInsets: [NSLayoutConstraint] = []
    private let hint = NSTextField(wrappingLabelWithString: "Drag items here, or choose Add to Shelf (⌥⌘S), to collect them from several places.")
    private var states: [UUID: ShelfItemState] = [:]
    /// Each item as found on disk (its icon), read with its state.
    private var files: [UUID: FileItem] = [:]
    /// Where the items are is worked out off the main thread (a share that went away would hold the window); a newer
    /// reload's answer replaces an older one's.
    private var stateGeneration = 0
    private static let stateQueue = DispatchQueue(label: "porpoise.shelf.states", qos: .userInitiated)
    private var observer: NSObjectProtocol?

    override convenience init(frame: NSRect) { self.init(frame: frame, store: .shared) }

    init(frame: NSRect, store: ShelfStore) {
        self.store = store
        super.init(frame: frame)
        // The panel's header, in the sidebar's section-title style ("Places", "Remote"): the shelf's name opens its menu.
        shelves.isBordered = false
        shelves.font = .systemFont(ofSize: Tokens.FontSize.small, weight: .semibold)
        shelves.contentTintColor = Theme.windowTextInactive
        shelves.setAccessibilityLabel("Shelf")
        shelves.target = self
        shelves.action = #selector(shelfChosen)
        count.font = .systemFont(ofSize: Tokens.FontSize.small)
        count.textColor = Theme.windowTextInactive
        table.headerView = nil
        table.addTableColumn(NSTableColumn(identifier: .init("item")))
        table.rowHeight = 34
        table.allowsMultipleSelection = true
        table.backgroundColor = .clear
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.doubleAction = #selector(openSelected)
        table.target = self
        table.panel = self
        table.registerForDraggedTypes([.fileURL, .URL, .shelfItems])
        table.setDraggingSourceOperationMask([.copy, .move, .link, .generic], forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // Regular size in a narrow sidebar: a short title with its glyph (the full name is the tooltip and VoiceOver label).
        for (b, title, symbol, label) in [
            (copyHere, "Copy", "doc.on.doc", "Copy Here"), (moveHere, "Move", "arrow.right.doc.on.clipboard", "Move Here"),
        ] {
            b.bezelStyle = .push
            b.title = title
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            b.imagePosition = .imageLeading
            b.setAccessibilityLabel(label)
            b.target = self
        }
        copyHere.action = #selector(copyToCurrent)
        moveHere.action = #selector(moveToCurrent)
        copyHere.toolTip = "Copy the selected items (all when none is selected) to the folder shown"
        moveHere.toolTip = "Move the selected items (all when none is selected) to the folder shown"
        hint.font = .systemFont(ofSize: Tokens.FontSize.callout)
        hint.textColor = Theme.windowTextInactive
        hint.alignment = .center
        addShelf.isBordered = false
        addShelf.title = ""
        addShelf.imagePosition = .imageOnly
        addShelf.setAccessibilityLabel("New Shelf")
        addShelf.toolTip = "New Shelf…"
        addShelf.target = self; addShelf.action = #selector(newShelf)
        footerCount.lineBreakMode = .byTruncatingTail
        let header = NSStackView(views: [tray, shelves, NSView(), count, addShelf])
        header.spacing = Tokens.Space.xs
        // The shelf's name keeps a readable width; the count gives way.
        shelves.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        // Its menu's longest command (Rename Shelf…) mustn't decide its width.
        let cap = shelves.widthAnchor.constraint(lessThanOrEqualToConstant: 120)
        cap.priority = .required
        cap.isActive = true
        shelves.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        count.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.lineBreakMode = .byTruncatingTail
        let footer = NSStackView(views: [copyHere, moveHere])
        footer.distribution = .fillEqually
        footer.spacing = Tokens.Space.s
        let actions = NSStackView(views: [footerCount, footer])
        actions.orientation = .vertical
        actions.alignment = .leading
        actions.spacing = Tokens.Space.s
        footer.widthAnchor.constraint(equalTo: actions.widthAnchor).isActive = true
        // A hairline above the panel: Places above it reads as scrolled, not cut off.
        separator.wantsLayer = true
        Theme.whenChanged(separator) { [weak self] in self?.separator.layer?.backgroundColor = Theme.separator.cgColor }
        for v in [separator, header, scroll, actions, hint] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let headerTop = header.topAnchor.constraint(equalTo: topAnchor, constant: 8)
        let listGap = scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4)
        self.headerTop = headerTop; self.listGap = listGap
        horizontalInsets = [
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: 8),
            actions.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            trailingAnchor.constraint(equalTo: actions.trailingAnchor, constant: 8),
        ]
        NSLayoutConstraint.activate(
            horizontalInsets + [
                separator.topAnchor.constraint(equalTo: topAnchor),
                separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                separator.heightAnchor.constraint(equalToConstant: 1),
                headerTop, listGap,
                scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -4),

                actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
                hint.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
                hint.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            ])
        Theme.whenChanged(self) { [weak self] in self?.updateStyle() }
        observer = NotificationCenter.default.addObserver(forName: ShelfStore.changed, object: nil, queue: .main) { [weak self] _ in self?.reload() }
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    private var lastCompact: Bool?
    override func layout() {
        super.layout()
        if lastCompact != compact { updateStyle() }
    }

    private func updateStyle() {
        let compact = self.compact
        lastCompact = compact
        headerTop?.constant = compact ? 15 : 8
        listGap?.constant = compact ? 12 : 4
        horizontalInsets.forEach { $0.constant = compact ? Tokens.Space.m : Tokens.Space.s }
        tray.isHidden = !compact
        addShelf.isHidden = !compact
        footerCount.isHidden = !compact
        count.isHidden = compact
        tray.image = NSImage(systemSymbolName: DesignStyle.symbol("shelf", "tray"), accessibilityDescription: nil)
        tray.contentTintColor = Theme.accent
        addShelf.image = NSImage(systemSymbolName: DesignStyle.symbol("add-shelf", "plus"), accessibilityDescription: nil)
        addShelf.contentTintColor = Theme.windowTextInactive
        shelves.font = compact ? Theme.boldFont : .systemFont(ofSize: Tokens.FontSize.small, weight: .semibold)
        shelves.contentTintColor = compact ? Theme.windowText : Theme.windowTextInactive
        footerCount.font = Theme.smallFont
        table.rowHeight = compact ? max(28, DesignStyle.metric("sidebarRowHeight", 32) * DesignStyle.metric("density", 1) - 2) : 34
        copyHere.primary = true
        for button in [copyHere, moveHere] {
            button.imagePosition = compact ? .noImage : .imageLeading
            button.styled = compact && DesignStyle.option("controls", "native") == "frost"
            button.invalidateIntrinsicContentSize()
            button.needsDisplay = true
        }
        showCount()
        let selected = table.selectedRowIndexes
        table.reloadData()
        table.selectRowIndexes(selected, byExtendingSelection: false)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard !compact else { return }
        Theme.sidebarBackground.setFill()
        bounds.fill()
    }

    // MARK: Contents

    private var items: [ShelfItem] { store.current.items }

    func reload() {
        let selected = Set(table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0].id : nil })
        shelves.removeAllItems()
        for s in store.shelves { shelves.addItem(withTitle: s.name) }
        shelves.selectItem(at: store.currentIndex)
        shelves.menu?.addItem(.separator())
        for (title, action) in [
            ("New Shelf…", #selector(newShelf)), ("Rename Shelf…", #selector(renameShelf)), ("Delete Shelf", #selector(deleteShelf)),
        ] {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            shelves.menu?.addItem(mi)
        }
        showCount()
        table.reloadData()
        table.selectRowIndexes(IndexSet(items.indices.filter { selected.contains(items[$0].id) }), byExtendingSelection: false)
        hint.isHidden = !items.isEmpty
        copyHere.isEnabled = !items.isEmpty
        moveHere.isEnabled = !items.isEmpty
        refreshStates()
    }

    /// Finds every item (at its path, through its bookmark, its disk connected or not) off the main thread, then
    /// shows them and remembers the new places of those renamed or moved, saving once.
    private func refreshStates() {
        stateGeneration += 1
        let generation = stateGeneration, snapshot = items
        Self.stateQueue.async { [weak self] in
            var found: [UUID: (state: ShelfItemState, file: FileItem?)] = [:]
            for item in snapshot {
                let state = ShelfStore.resolve(item)
                found[item.id] = (state, state.url.flatMap { $0.isFileURL ? FileItem.load($0) : nil })
            }
            DispatchQueue.main.async {
                guard let self, self.stateGeneration == generation else { return }
                self.states = found.mapValues(\.state)
                self.files = found.compactMapValues(\.file)
                let selected = self.table.selectedRowIndexes
                self.showCount()
                self.table.reloadData()
                self.table.selectRowIndexes(selected, byExtendingSelection: false)
                var moved: [UUID: URL] = [:]
                for item in snapshot { if case .available(let u) = found[item.id]?.state, u != item.url { moved[item.id] = u } }
                if !moved.isEmpty { self.store.remember(moved) }
            }
        }
    }

    /// How many items, and how many can't be reached.
    private func showCount() {
        let missing = items.filter { states[$0.id]?.problem != nil }.count
        // Short, for a narrow sidebar; the tooltip says it in full.
        count.stringValue = items.isEmpty ? "" : missing > 0 ? "\(missing) missing" : FileFormat.itemCount(items.count)
        count.toolTip =
            items.isEmpty
            ? nil
            : FileFormat.itemCount(items.count) + (missing > 0 ? ", \(missing) unavailable (missing or disconnected)" : "")
        count.textColor = missing > 0 ? Theme.negativeText : Theme.windowTextInactive
        footerCount.textColor = count.textColor
        footerCount.stringValue = count.stringValue
        footerCount.toolTip = count.toolTip
    }

    /// The selected items, or all of them when none is selected.
    private var chosen: [ShelfItem] {
        let rows =
            table.clickedRow >= 0 && !table.selectedRowIndexes.contains(table.clickedRow)
            ? IndexSet(integer: table.clickedRow) : table.selectedRowIndexes
        let sel = rows.compactMap { items.indices.contains($0) ? items[$0] : nil }
        return sel.isEmpty ? items : sel
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        // Until it's been looked for: as it was added, nothing wrong with it yet.
        let state = states[item.id] ?? (item.url.isFileURL ? .available(item.url) : .remote(item.url))
        let simple = compact && state.problem == nil
        let v = ShelfRowView(compact: simple)
        if simple {
            let id = item.id
            v.removeItem = { [weak self] in self?.removeWithUndo([id]) }
            v.removeButton.setAccessibilityLabel("Remove " + item.name + " from Shelf")
        }
        let url = state.url ?? item.url
        let file = files[item.id]
        v.icon.image =
            file.map { Icons.shared.image(for: $0, size: 22) }
            ?? Icons.shared.image(url.isFileURL ? "unknown" : "folder-remote", size: 22) ?? NSImage()

        if simple, let file, let preview = Thumbnails.shared.cachedPreview(for: file, near: 22) {
            v.icon.image = preview
            v.icon.imageScaling = .scaleProportionallyUpOrDown
        } else if simple, ["pdf", "md", "txt"].contains(url.pathExtension.lowercased()),
            DesignStyle.option("sidebarIcons", "files") == "symbols",
            ["Native macOS", Icons.nativeColourTheme].contains(Settings.shared.presentationPreferences.iconTheme)
        {
            v.icon.image = NSImage(systemSymbolName: DesignStyle.symbol("document", "doc.text"), accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            v.icon.contentTintColor = url.pathExtension.lowercased() == "pdf" ? Theme.negativeText : Theme.windowTextInactive
        }
        v.name.stringValue = LocationNaming.name(for: url)
        if let problem = state.problem {
            // What's wrong first: a long location is cut, not the problem.
            v.detail.stringValue = problem + " — " + LocationNaming.context(for: item.url)
            v.detail.lineBreakMode = .byTruncatingTail
            v.detail.textColor = Theme.negativeText
            v.name.textColor = .disabledControlTextColor
            v.icon.alphaValue = 0.4
        } else {
            v.detail.stringValue = LocationNaming.context(for: url)
        }
        v.toolTip = LocationNaming.address(for: url)
        return v
    }

    // MARK: Dragging

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let u = states[items[row].id]?.url else { return nil }
        let pb = NSPasteboardItem()
        pb.setString(u.absoluteString, forType: u.isFileURL ? .fileURL : .URL)
        pb.setString(items[row].id.uuidString, forType: .shelfItems)
        return pb
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation
    )
        -> NSDragOperation
    {
        tableView.setDropRow(row, dropOperation: .above)
        return info.draggingSource as? NSTableView === table ? .move : .link
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let pb = info.draggingPasteboard
        if info.draggingSource as? NSTableView === table {
            let ids = Set((pb.pasteboardItems ?? []).compactMap { $0.string(forType: .shelfItems).flatMap(UUID.init) })
            store.move(ids, to: row)
            return true
        }
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
        return store.add(urls.filter { $0.isFileURL || RemoteFS.isRemote($0) }) > 0
    }

    // MARK: Actions

    @objc private func shelfChosen() {
        if shelves.indexOfSelectedItem < store.shelves.count { store.select(shelves.indexOfSelectedItem) }
    }

    @objc private func newShelf() {
        ask("New Shelf", value: "Shelf \(store.shelves.count + 1)", button: "Create") { [weak self] in self?.store.newShelf(named: $0) }
    }

    @objc private func renameShelf() {
        ask("Rename Shelf", value: store.current.name, button: "Rename") { [weak self] in self?.store.renameCurrent($0) }
    }

    @objc private func deleteShelf() {
        let a = NSAlert()
        a.messageText = "Delete the shelf “\(store.current.name)”?"
        a.informativeText = "Only the shelf and its references go; the files themselves stay where they are."
        a.addButton(withTitle: "Delete Shelf")
        a.addButton(withTitle: "Cancel")
        a.buttons[0].hasDestructiveAction = true
        guard let w = window else { return }
        a.beginSheetModal(for: w) { [weak self] r in if r == .alertFirstButtonReturn { self?.store.deleteCurrent() } else { self?.reload() } }
    }

    private func ask(_ title: String, value: String, button: String, _ done: @escaping (String) -> Void) {
        let a = NSAlert()
        a.messageText = title
        let field = NSTextField(string: value)
        field.frame = CGRect(x: 0, y: 0, width: 240, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard let w = window else { return }
        a.beginSheetModal(for: w) { [weak self] r in
            if r == .alertFirstButtonReturn { done(field.stringValue) } else { self?.reload() }
        }
    }

    /// Tells what an operation leaves out (missing or disconnected items), which stay on the shelf.
    private func report(_ plan: ShelfPlan) {
        guard let text = plan.skippedText, let w = window else { return }
        let a = NSAlert()
        a.messageText = text
        a.informativeText = "They stay on the shelf: reconnect the disk or remove them from the shelf."
        a.beginSheetModal(for: w)
    }

    @objc func copyToCurrent() { transfer(.copy) }
    @objc func moveToCurrent() { transfer(.move) }

    private func transfer(_ kind: FileOperationKind) {
        guard let folder = currentFolder?() else { return }
        let picked = chosen
        let plan = store.plan(picked)
        report(plan)
        guard !plan.urls.isEmpty else { return }
        let sources = Dictionary(uniqueKeysWithValues: picked.compactMap { item in store.state(of: item).url.map { (item.id, $0) } })
        let shelf = store
        FileOperationsController.shared.runWithMoveReceipts(
            kind, plan.urls, to: folder, window: window,
            moved: { results in
                shelf.moved(results, sources: sources)
            })
    }

    @objc func openSelected() {
        let plan = store.plan(chosen)
        report(plan)
        for u in plan.urls {
            var isDir: ObjCBool = false
            if u.isFileURL, FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue,
                (try? u.resourceValues(forKeys: [.isPackageKey]).isPackage) != true
            {
                openFolder?(u)
            } else if u.isFileURL {
                NSWorkspace.shared.open(u)
            } else {
                openFolder?(u.hasDirectoryPath ? u : u.deletingLastPathComponent())
            }
        }
    }

    @objc private func reveal() {
        let plan = store.plan(chosen)
        report(plan)
        if let first = plan.urls.first(where: \.isFileURL) { AppDelegate.shared.reveal([first]) }
    }

    @objc private func rename() {
        let plan = store.plan(chosen)
        report(plan)
        let local = plan.urls.filter(\.isFileURL)
        guard !local.isEmpty, let w = window else { return }
        BatchRenameDialog.run(local, window: w) { [weak self] renamed in
            // The bookmarks find the renamed items; refresh what's shown.
            _ = renamed
            self?.reload()
        }
    }

    @objc private func share() { shareChosen(mode: .picker) }
    @objc private func airDrop() { shareChosen(mode: .airDrop) }

    func shareChosen(mode: SharingCoordinator.Mode, using coordinator: SharingCoordinator? = nil) {
        let plan = store.plan(chosen)
        report(plan)
        // Do not share a subset when a bookmarked local item is unavailable.
        guard plan.skipped.isEmpty else { return }
        let row = max(0, table.selectedRow)
        (coordinator ?? .shared).share(
            plan.urls, mode: mode, from: table,
            rect: row < table.numberOfRows ? table.rect(ofRow: row) : table.visibleRect)
    }

    @objc func removeChosen() {
        let picked = chosen
        // "Remove" with nothing selected would empty the shelf: that is Clear Shelf's job.
        guard table.selectedRowIndexes.count > 0 || table.clickedRow >= 0 else { return }
        removeWithUndo(Set(picked.map(\.id)))
    }

    @objc private func clearShelf() { removeWithUndo(Set(items.map(\.id))) }

    @objc private func removeUnavailable() { removeWithUndo(Set(items.filter { states[$0.id]?.problem != nil }.map(\.id))) }

    /// Takes items off the shelf at once; the window's message bar says what went and offers Undo.
    private func removeWithUndo(_ ids: Set<UUID>) {
        let shelf = store.current
        let gone = shelf.items.filter { ids.contains($0.id) }
        guard !gone.isEmpty else { return }
        store.remove(ids)
        guard let bar = (window?.windowController as? MainWindowController)?.view.messageBar else { return }
        let what = gone.count == 1 ? "“\(gone[0].name)”" : FileFormat.itemCount(gone.count)
        bar.show("Removed \(what) from the shelf “\(shelf.name)”.", error: false, action: "Undo") { [weak self] in
            bar.dismiss()
            self?.store.restore(shelf.items, on: shelf.id)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let hasItems = !items.isEmpty
        let onItem = table.clickedRow >= 0
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let mi = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        if onItem {
            add("Open", #selector(openSelected))
            add("Show in Folder", #selector(reveal))
            menu.addItem(.separator())
        }
        add(onItem ? "Copy Here" : "Copy All Here", #selector(copyToCurrent), enabled: hasItems)
        add(onItem ? "Move Here" : "Move All Here", #selector(moveToCurrent), enabled: hasItems)
        add("Rename…", #selector(rename), enabled: hasItems)
        add("Share…", #selector(share), enabled: hasItems)
        add("AirDrop…", #selector(airDrop), enabled: hasItems)
        menu.addItem(.separator())
        if onItem { add("Remove from Shelf", #selector(removeChosen)) }
        if items.contains(where: { states[$0.id]?.problem != nil }) { add("Remove Unavailable Items", #selector(removeUnavailable)) }
        add("Clear Shelf", #selector(clearShelf), enabled: hasItems)
    }

    // MARK: Services and the keyboard

    /// The selection (or the whole shelf) for Services (the context menu's and the app menu's).
    fileprivate var serviceURLs: [URL] { store.plan(chosen).urls.filter(\.isFileURL) }
}

/// The table of the shelf: Delete removes the selection; Services act on it.
final class ShelfTableView: NSTableView {
    weak var panel: ShelfPanel?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {  // ⌫ / ⌦
            panel?.removeChosen()
            return
        }
        if event.keyCode == 36 {
            panel?.openSelected()
            return
        }
        super.keyDown(with: event)
    }

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        if returnType == nil, sendType == .fileURL || sendType == .string, !(panel?.serviceURLs.isEmpty ?? true) { return self }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    @objc func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let urls = panel?.serviceURLs, !urls.isEmpty else { return false }
        pboard.clearContents()
        pboard.writeObjects(urls as [NSURL])
        pboard.setString(LocationNaming.clipboardText(for: urls), forType: .string)
        return true
    }
}

/// Icon, name, and where it is (or what's wrong with it).
final class ShelfRowView: NSView {
    let icon = NSImageView()
    let name = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let removeButton = NSButton()
    var removeItem: (() -> Void)?
    @objc private func removeEntry() { removeItem?() }

    override convenience init(frame: NSRect) { self.init(frame: frame, compact: false) }
    init(frame: NSRect = .zero, compact: Bool) {
        super.init(frame: frame)
        name.lineBreakMode = .byTruncatingMiddle
        name.font = Theme.font
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = Theme.windowTextInactive
        detail.lineBreakMode = .byTruncatingHead
        for v in [icon, name, detail] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        if compact {
            detail.isHidden = true
            removeButton.isBordered = false
            removeButton.title = ""
            removeButton.imagePosition = .imageOnly
            removeButton.image = NSImage(systemSymbolName: DesignStyle.symbol("remove-shelf-item", "xmark"), accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: Tokens.FontSize.caption, weight: .regular))
            removeButton.contentTintColor = Theme.windowTextInactive
            removeButton.target = self
            removeButton.action = #selector(removeEntry)
            removeButton.toolTip = "Remove from Shelf"
            removeButton.translatesAutoresizingMaskIntoConstraints = false
            addSubview(removeButton)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Tokens.Space.s),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 22),
                icon.heightAnchor.constraint(equalToConstant: 22),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Tokens.Space.s),
                name.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor),
                name.centerYAnchor.constraint(equalTo: centerYAnchor),
                removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
                removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Tokens.Space.s),
                removeButton.widthAnchor.constraint(equalToConstant: 22),
                removeButton.heightAnchor.constraint(equalToConstant: 22),
            ])
            return
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 22),
            icon.heightAnchor.constraint(equalToConstant: 22),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

extension NSPasteboard.PasteboardType {
    /// Shelf items dragged within the shelf (reordering).
    static let shelfItems = NSPasteboard.PasteboardType("app.porpoise.shelf-item")
}

private final class ShelfActionButton: NSButton {
    var styled = false
    var primary = false
    override var intrinsicContentSize: NSSize {
        guard styled else { return super.intrinsicContentSize }
        return NSSize(width: 56, height: max(28, DesignStyle.metric("controlHeight", 36) - 4))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard styled else { super.draw(dirtyRect); return }
        let radius = min(bounds.height / 2, DesignStyle.metric("controlRadius", 18))
        if primary {
            DesignStyle.drawSelection(in: bounds.insetBy(dx: 1, dy: 1), radius: radius)
        } else {
            DesignStyle.drawFrost(in: bounds.insetBy(dx: 1, dy: 1), radius: radius)
        }
        if isHighlighted {
            Theme.windowText.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let selected = primary && DesignStyle.option("selection", "solid") != "outline"
        let text = NSAttributedString(
            string: title,
            attributes: [
                .font: Theme.boldFont, .foregroundColor: (selected ? Theme.selectionText : Theme.windowText).withAlphaComponent(isEnabled ? 1 : 0.55),
            ])
        text.draw(at: CGPoint(x: floor(bounds.midX - text.size().width / 2), y: floor(bounds.midY - text.size().height / 2)))
    }
}

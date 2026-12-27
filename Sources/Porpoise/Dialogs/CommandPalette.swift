import AppKit
import PorpoiseCore
import PorpoiseServices

/// The type scale, shortened for the text styles in this file.
private typealias FontSize = Tokens.FontSize

private final class PaletteTable: NSTableView {
    var invoke: (() -> Void)?
    var cancel: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { invoke?() } else if event.keyCode == 53 { cancel?() } else { super.keyDown(with: event) }
    }
}

private final class PaletteRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        DesignStyle.drawSelection(in: bounds.insetBy(dx: 1, dy: 1), radius: Tokens.Radius.row * 2)
    }
    override func viewWillDraw() {
        super.viewWillDraw()
        let filled = isSelected && DesignStyle.option("selection", "solid") != "outline"
        for index in 0..<numberOfColumns {
            if let cell = view(atColumn: index) as? PaletteResult { cell.tint(selected: filled) }
            if let shortcut = (view(atColumn: index) as? CommandTextCell)?.textField {
                let color = filled ? Theme.selectionText : Theme.viewTextInactive
                if shortcut.textColor != color { shortcut.textColor = color }
            }
        }
    }
}

private final class PaletteResult: NSTableCellView {
    private let title: NSTextField
    private let detail: NSTextField
    private let glyph = NSImageView()
    private let available: Bool
    private var highlighted: Bool?

    init(_ candidate: CommandCandidate, symbol: String) {
        available = candidate.enabled
        title = NSTextField(labelWithString: candidate.title)
        detail = NSTextField(labelWithString: (available ? "" : "Unavailable · ") + candidate.subtitle)
        super.init(frame: .zero)
        title.font = DesignStyle.font(size: DesignStyle.metric("rowTextSize", FontSize.body), weight: .medium)
        detail.font = Tokens.font(.callout)
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingMiddle
        glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        glyph.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        glyph.setAccessibilityElement(false)
        addSubview(glyph); addSubview(title); addSubview(detail)
        textField = title
        setAccessibilityLabel(candidate.title + ", " + detail.stringValue)
        toolTip = detail.stringValue
        tint(selected: false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        glyph.frame = CGRect(x: 12, y: bounds.midY - 12, width: 26, height: 24)
        let width = max(0, bounds.width - 52)
        title.frame = CGRect(x: 48, y: bounds.midY, width: width, height: 19)
        detail.frame = CGRect(x: 48, y: bounds.midY - 18, width: width, height: 17)
    }
    override var isFlipped: Bool { false }
    func tint(selected: Bool) {
        guard highlighted != selected else { return }
        highlighted = selected
        title.textColor = selected ? Theme.selectionText : (available ? Theme.viewText : Theme.viewTextInactive)
        detail.textColor = selected ? Theme.selectionText : Theme.viewTextInactive
        glyph.contentTintColor = selected ? Theme.selectionText : (available ? Theme.accent : Theme.viewTextInactive)
    }
}

/// Menu items retain their real targets, tags and represented objects. Execution restores the originating responder.
final class CommandPalette: SecondaryWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static var current: CommandPalette?
    private struct Entry { let candidate: CommandCandidate; let shortcut: String; var symbol: String = "command"; let run: () -> Void }
    private weak var origin: MainWindowController?
    private weak var originalResponder: NSResponder?
    private var entries: [String: Entry] = [:]
    private var matches: [CommandMatch] = []
    private let field = NSSearchField()
    private let table = PaletteTable()
    private var shortcutsObserver: NSObjectProtocol?
    private let status = NSTextField(labelWithString: "↑↓ select · Return runs · Escape closes")

    static func show(owner: MainWindowController?) {
        if let current { current.dismiss(); return }
        let palette = CommandPalette(owner: owner); current = palette
        palette.showWindow(nil); palette.window?.makeKeyAndOrderFront(nil); palette.window?.makeFirstResponder(palette.field)
    }
    init(owner: MainWindowController?) {
        self.origin = owner; originalResponder = owner?.window?.firstResponder
        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 674, height: 404), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered,
            defer: false)
        panel.title = "Command Palette"; panel.titleVisibility = .hidden; panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true; panel.hidesOnDeactivate = true; panel.isReleasedWhenClosed = false
        super.init(window: panel); panel.delegate = self
        trackFocus(over: owner?.window)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.isMovableByWindowBackground = true
        panel.contentView = CommandDialogSurface(frame: CGRect(origin: .zero, size: panel.contentView?.bounds.size ?? .zero))
        let inset = Tokens.Space.m
        let stack = contentStack(insets: NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset), spacing: Tokens.Space.s)
        func add(_ view: NSView) { stack.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        field.placeholderString = "Search commands, places, workspaces, recent folders and tabs…"
        field.font = DesignStyle.font(size: 20, weight: .medium)
        field.delegate = self
        field.isBezeled = false; field.drawsBackground = false; field.controlSize = .large
        field.setAccessibilityLabel("Search commands")
        field.setAccessibilityHelp("↑↓ select · Return runs · Escape closes")
        let search = NSStackView(views: [field])
        search.edgeInsets = NSEdgeInsets(top: 0, left: Tokens.Space.s, bottom: 0, right: Tokens.Space.s)
        search.heightAnchor.constraint(equalToConstant: 44).isActive = true
        add(search)
        let divider = NSBox(); divider.boxType = .separator; add(divider)
        for (id, width) in [("command", 523.0), ("shortcut", 106.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.width = width
            column.resizingMask = id == "command" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.style = .plain; table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.intercellSpacing = .zero; table.backgroundColor = .clear
        table.headerView = nil; table.rowHeight = 52; table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(invoke)
        table.invoke = { [weak self] in self?.invoke() }; table.cancel = { [weak self] in self?.dismiss() }
        table.setAccessibilityLabel("Command palette results")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.contentView.drawsBackground = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true; add(scroll)
        status.font = Tokens.font(.callout); status.textColor = Theme.viewTextInactive; add(status)
        collect(); update()
        shortcutsObserver = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] note in
            guard note.object == nil || ["shortcutKeySet", "keyboardShortcuts", "customTools"].contains(note.object as? String ?? "") else { return }
            DispatchQueue.main.async {
                self?.collect(); self?.update()
            }
        }
        if let frame = owner?.window?.frame {
            panel.setFrameOrigin(CGPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }
        Theme.whenChanged(self) { [weak self] in
            self?.window?.backgroundColor = Theme.windowBackground.usingColorSpace(.sRGB) ?? Theme.windowBackground
            self?.table.reloadData()
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let shortcutsObserver { NotificationCenter.default.removeObserver(shortcutsObserver) } }
    private func collect() {
        entries.removeAll()
        let owner = origin
        let registry = MenuCommandRegistry.shared; registry.refresh()
        for command in registry.commands where !command.item.isHidden {
            let item = command.item
            let shortcut = registry.shortcut(for: command.id).display
            let candidate = CommandCandidate(
                id: "action:" + command.id, title: item.title, subtitle: command.path, keywords: "command action",
                enabled: MenuCommandRegistry.enabled(item))
            entries[candidate.id] = Entry(candidate: candidate, shortcut: shortcut, symbol: Self.glyph(for: item)) {
                guard let selector = item.action, MenuCommandRegistry.enabled(item) else { return }
                NSApp.sendAction(selector, to: item.target, from: item)
            }
        }
        let tools = Settings.shared.customTools.filter { $0.placements.contains(.commandPalette) }
        if let owner, !tools.isEmpty {
            for (index, tool) in tools.enumerated() {
                let reason = owner.customToolAvailability.reason(
                    for: tool, in: owner,
                    updated: index == 0
                        ? { [weak self] in
                            self?.collect(); self?.update()
                        } : nil)
                let candidate = CommandCandidate(
                    id: "tool:" + tool.id.uuidString, title: tool.name, subtitle: "Custom tool", keywords: "tool command",
                    enabled: reason == nil)
                entries[candidate.id] = Entry(candidate: candidate, shortcut: tool.shortcut.display, symbol: "wrench.and.screwdriver") {
                    [weak owner] in owner?.executeCustomTool(tool)
                }
            }
        }
        func location(_ url: URL, title: String, category: String, id: String) {
            let candidate = CommandCandidate(id: id, title: title, subtitle: category + " · " + LocationNaming.address(for: url), keywords: category)
            entries[id] = Entry(candidate: candidate, shortcut: "", symbol: "folder") { [weak owner] in
                if let owner {
                    owner.view.setURL(url); owner.window?.makeFirstResponder(owner.view.list)
                } else {
                    AppDelegate.shared.newWindow(urls: [url])
                }
            }
        }
        for place in PlacesModel.shared.allEntries where !place.hidden {
            location(
                place.url, title: place.title, category: place.section == .remote ? "Connection" : "Place / bookmark",
                id: "place:" + place.url.absoluteString + ":" + place.title)
        }
        for workspace in Settings.shared.workspaces {
            let tabs = workspace.layout.tabs.count
            let id = "workspace:" + workspace.id.uuidString
            let candidate = CommandCandidate(
                id: id, title: workspace.name, subtitle: "Workspace · " + (tabs == 1 ? "1 tab" : "\(tabs) tabs"), keywords: "workspace layout")
            entries[id] = Entry(candidate: candidate, shortcut: "", symbol: "rectangle.split.2x1") { [weak owner] in
                if let owner {
                    owner.open(workspace)
                } else {
                    AppDelegate.shared.newWindow(at: Settings.shared.homeURL)
                    AppDelegate.shared.windows.last?.open(workspace)
                }
            }
        }
        for (index, url) in RecentLocations.shared.urls.enumerated() {
            location(
                url, title: LocationNaming.title(for: url), category: "Recent location",
                id: "recent:\(index):" + url.absoluteString)
        }
        var connections: Set<URL> = []
        for controller in AppDelegate.shared.windows {
            for tab in controller.tabs {
                let id = "tab:" + String(describing: ObjectIdentifier(tab))
                let candidate = CommandCandidate(
                    id: id, title: tab.title, subtitle: "Open tab · " + LocationNaming.address(for: tab.active.url), keywords: "tab switch window")
                entries[id] = Entry(candidate: candidate, shortcut: "", symbol: "macwindow") { [weak controller, weak tab] in
                    guard let controller, let tab, let index = controller.tabs.firstIndex(where: { $0 === tab }) else { return }
                    controller.window?.makeKeyAndOrderFront(nil); controller.showTab(index)
                }
                for container in tab.containers {
                    for url in container.history.entries where LocationKind.of(url).isRemote { connections.insert(url) }
                }
            }
        }
        for url in connections {
            location(url, title: LocationNaming.connectionTitle(for: url), category: "Connection", id: "connection:" + url.absoluteString)
        }
    }
    private func update() {
        matches = CommandSearch.rank(field.stringValue, candidates: entries.values.map(\.candidate), limit: entries.count)
        table.reloadData(); if !matches.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        status.isHidden = !matches.isEmpty
        status.stringValue =
            matches.isEmpty ? "No matching commands or locations." : "\(matches.count) results · ↑↓ select · Return runs · Escape closes"
        table.setAccessibilityHelp(status.stringValue)
        if !matches.isEmpty { table.scrollRowToVisible(0) }
    }
    func controlTextDidChange(_ obj: Notification) { update() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !matches.isEmpty else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let index = min(matches.count - 1, max(0, table.selectedRow + delta))
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); table.scrollRowToVisible(index); return true
        case #selector(NSResponder.insertNewline(_:)): invoke(); return true
        case #selector(NSResponder.cancelOperation(_:)): dismiss(); return true
        default: return false
        }
    }
    @objc private func invoke() {
        guard let match = matches[safe: table.selectedRow], let entry = entries[match.candidate.id] else { return }
        guard entry.candidate.enabled else { status.isHidden = false; status.stringValue = "This action is unavailable in the current view."; return }
        let owner = origin, responder = originalResponder, action = entry.run
        dismiss()
        DispatchQueue.main.async {
            owner?.window?.makeKeyAndOrderFront(nil)
            if let responder { owner?.window?.makeFirstResponder(responder) }
            action()
        }
    }
    private func dismiss() { Self.current = nil; window?.orderOut(nil); window?.close() }
    func windowWillClose(_ notification: Notification) { if Self.current === self { Self.current = nil } }
    func windowDidResignKey(_ notification: Notification) { if Self.current === self { dismiss() } }
    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
    private static func glyph(for item: NSMenuItem) -> String {
        typealias W = MainWindowController
        let fallback: String
        switch item.action {
        case #selector(W.createFolder(_:)), #selector(W.newFolderWithSelection(_:)): fallback = "folder.badge.plus"
        case #selector(W.newWindow(_:)), #selector(W.ctxOpenInNewWindow(_:)): fallback = "macwindow"
        case #selector(W.newTab(_:)): fallback = "plus.square"
        case #selector(W.ctxOpenInNewTab(_:)): fallback = "arrow.up.forward.square"
        case #selector(W.showSearch(_:)): fallback = "magnifyingglass"
        case #selector(W.moveToTrash(_:)): fallback = "trash"
        case #selector(W.shareItems(_:)): fallback = "square.and.arrow.up"
        default: fallback = "command"
        }
        return DesignStyle.symbol(MenuCommandRegistry.id(item), fallback)
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PaletteRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let match = matches[safe: row], let entry = entries[match.candidate.id] else { return nil }
        if tableColumn?.identifier.rawValue == "shortcut" {
            let label = NSTextField(labelWithString: entry.shortcut)
            label.font = Tokens.font(.body, weight: .medium)
            label.alignment = .right; label.textColor = Theme.viewTextInactive
            return CommandTextCell(label, trailingInset: Tokens.Space.m)
        }
        return PaletteResult(match.candidate, symbol: entry.symbol)
    }
}

extension AppDelegate {
    @objc func showCommandPalette(_ sender: Any?) {
        let owner = NSApp.mainWindow?.windowController as? MainWindowController ?? windows.first
        CommandPalette.show(owner: owner)
    }
    @objc func customizeToolbar(_ sender: Any?) { ToolbarCustomizationWindow.show() }
}

import AppKit
import PorpoiseCore
import PorpoiseServices

/// The default toolbar (Back, Forward, Up, View settings, location, Split, Search, then Dolphin's menu or, with the Mac
/// key set, Finder's Share and Action ⋯), presented like a macOS 26 unified toolbar: glass capsules over a translucent
/// bar that sits right of the full-height sidebar.
final class ToolbarView: NSView {
    let linkFolders = PairToolbarButton(icon: nil, tooltip: "Linked Browsing")
    let pathBar = ToolbarPathBar()
    private let folderTitle = NSTextField(labelWithString: "")
    private let searchGroup = GlassGroup()
    private weak var hostedSearch: SearchBar?

    private func hostSearch(_ bar: SearchBar?) {
        if hostedSearch !== bar {
            // Moving a tab to another window can rehost its field before this toolbar lays out.
            if let old = hostedSearch, old.field.superview === searchGroup.content {
                old.placeField(in: nil, preservingFocus: controller?.view.searchBar === old)
            }
            hostedSearch = bar
        }
        bar?.placeField(in: searchGroup.content)
        searchGroup.showsCurrent = bar != nil
        search.isHidden = bar != nil
        if let bar {
            let frame = searchGroup.bounds
            // A borderless NSSearchField places the query and insertion caret at the top
            // of its frame. Center the native line rather than the taller bezeled control.
            let height = min(frame.height, bar.field.intrinsicContentSize.height)
            bar.field.frame = CGRect(x: 10, y: floor(frame.midY - height / 2), width: max(0, frame.width - 20), height: height)
        }
    }
    private let splitGroup = GlassGroup()
    private let modes: [(ViewMode, ToolbarSymbolButton)] = [ViewMode.details, .icons, .columns].map {
        ($0, ToolbarSymbolButton(icon: $0.iconName, tooltip: $0.title))
    }
    private let sortButton = ToolbarSymbolButton(icon: "view-sort", tooltip: "Sort By")
    private let shelfButton = ToolbarSymbolButton(icon: "bookmarks", tooltip: "Shelf")
    private let infoButton = ToolbarSymbolButton(icon: "documentinfo", tooltip: "Information")
    private let filters = (0..<2).map { _ in ToolbarSymbolButton(icon: "view-filter", tooltip: "Filter") }
    private let options = (0..<2).map { _ in ToolbarSymbolButton(icon: "view-settings", tooltip: "View Settings") }
    private var separate: Bool { DesignStyle.option("navigation", "inline") == "separate" }
    private var controller: MainWindowController? {
        guard let owner = window?.windowController as? MainWindowController, owner.tabs.indices.contains(owner.current) else { return nil }
        return owner
    }
    private let pairGroup = GlassGroup()
    let back = ToolbarSymbolButton(icon: "go-previous", tooltip: "Back")
    let forward = ToolbarSymbolButton(icon: "go-next", tooltip: "Forward")
    let up = ToolbarSymbolButton(icon: "go-up", tooltip: "Up")
    let viewMode = FlatButton(icon: "view-list-icons", tooltip: "Change View Mode")
    let split = ToolbarSymbolButton(icon: "view-split-left-right", title: "Split", tooltip: "Split view")
    var splitTooltipTitle = "Split view"
    let search = ToolbarSymbolButton(icon: "edit-find", tooltip: "Search")
    let hamburger = ToolbarSymbolButton(icon: "application-menu", tooltip: "Main Menu")
    private var shortcutsObserver: NSObjectProtocol?
    private var customGroups: [ToolbarCommand: GlassGroup] = [:]
    private var extraButtons: [ToolbarCommand: FlatButton] = [:]
    private let background = TintedMaterialView(material: .titlebar, alpha: 0.78)
    private let hairline = NSView()
    private let navGroup = GlassGroup()
    private let modeGroup = GlassGroup()
    private let actionGroup = GlassGroup()
    private let fieldGroups = [GlassGroup(), GlassGroup()]
    /// Space left of the first capsule (room for the traffic lights when there is no sidebar).
    var leftInset: CGFloat = 84 { didSet { needsLayout = true } }
    /// Navigator areas aligned to the panes below (split view shows one per pane).
    var navigatorViews: [BreadcrumbView] = [] {
        didSet {
            guard !navigatorViews.elementsEqual(oldValue, by: ===) else { return }
            for g in fieldGroups {
                g.content.subviews.compactMap { $0 as? BreadcrumbView }.filter { v in !navigatorViews.contains { $0 === v } }.forEach {
                    $0.removeFromSuperview()
                }
            }
            for (i, n) in navigatorViews.enumerated() where n.superview !== fieldGroups[i].content {
                n.removeFromSuperview()
                fieldGroups[i].content.addSubview(n)
            }
            fieldGroups[1].isHidden = navigatorViews.count < 2
            pathBar.needsLayout = true
            needsLayout = true
        }
    }
    /// x-ranges (in window coordinates) of the split panes, so each navigator sits above its pane.
    var paneRanges: [ClosedRange<CGFloat>] = [] { didSet { if paneRanges != oldValue { needsLayout = true; pathBar.needsLayout = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // View Settings is a split button with an arrow; Back/Forward history menus open on long-press or
        // right-click with no indicator, like Mac toolbars.
        viewMode.showsMenuIndicator = true
        viewMode.isSplitButton = true
        if !IconTheme.shared.has("application-menu") { hamburger.iconName = "open-menu-symbolic" }
        for b in [back, forward, viewMode, split, search, hamburger] { b.iconSize = 18; b.cornerRadius = Self.buttonSize.height / 2 }
        hairline.wantsLayer = true
        Theme.whenChanged(hairline) { [weak hairline] in hairline?.layer?.backgroundColor = Theme.hairline.cgColor }
        addSubview(background)
        addSubview(pairGroup)
        pairGroup.content.addSubview(linkFolders)
        linkFolders.iconName = "insert-link"
        linkFolders.onClick = { [weak self] in self?.perform(.link) }
        linkFolders.identifier = .init("Porpoise.toolbar.link")

        navGroup.content.addSubview(back)
        navGroup.content.addSubview(forward)
        navGroup.content.addSubview(up)
        modeGroup.content.addSubview(viewMode)
        for b in [split, search, hamburger] { actionGroup.content.addSubview(b) }
        for v in [navGroup, modeGroup, fieldGroups[0], fieldGroups[1], actionGroup, hairline] as [NSView] { addSubview(v) }
        for command in ToolbarCommand.allCases where ![.back, .forward, .up, .viewMode, .location, .split, .search, .menu].contains(command) {
            let button = ToolbarSymbolButton(icon: command.rawValue, tooltip: command.title)
            button.iconSize = 18
            extraButtons[command] = button
        }
        for command in ToolbarCommand.allCases {
            guard let button = button(for: command) else { continue }
            button.identifier = NSUserInterfaceItemIdentifier(command.toolbarIdentifier.rawValue)
            if command.menuBinding != nil || command == .customTools || command == .action {
                button.onClick = { [weak self] in self?.perform(command) }
            }
            if let extra = extraButtons[command] { extra.iconName = command.iconName }
        }
        fieldGroups[0].identifier = .init("Porpoise.toolbar.location.primary")
        fieldGroups[1].identifier = .init("Porpoise.toolbar.location.secondary")
        configurePresentation()
        setAccessibilityRole(.toolbar)
        shortcutsObserver = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] note in
            guard let change = SettingsChange(note) else { return }  // Malformed payloads are ignored here.
            switch change {
            case .key("shortcutKeySet"), .key("keyboardShortcuts"), .all: break
            default: return
            }
            // The key set also picks the default toolbar's last buttons (☰, or Share and Action ⋯).
            DispatchQueue.main.async {
                self?.refreshShortcutTooltips(); self?.needsLayout = true
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { if let shortcutsObserver { NotificationCenter.default.removeObserver(shortcutsObserver) } }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    // Breeze-like toolbar metrics.
    private static let capsuleHeight: CGFloat = 34
    private static let buttonSize = CGSize(width: 34, height: 28)
    /// Padding inside a capsule around its buttons.
    private static let capsuleInset: CGFloat = 4
    private static let groupSpacing: CGFloat = 8
    private static let viewModeWidth: CGFloat = 50
    /// Gaps before and after the location field(s).
    private static let fieldLeadingGap: CGFloat = 12
    private static let fieldTrailingGap: CGFloat = 16
    private static let fieldSpacing: CGFloat = 6
    private static let minFieldWidth: CGFloat = 120
    private static let minUsableFieldWidth: CGFloat = 60
    private static let trailingMargin: CGFloat = 12

    override func layout() {
        defer { refreshShortcutTooltips() }
        super.layout()
        background.frame = bounds
        hairline.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        let custom =
            Settings.shared.toolbarCommands != Settings.shared.defaultToolbarCommands
            || Settings.shared.customToolsIfLoaded.contains(where: { $0.placements.contains(.toolbar) })
        let expanded = separate && !custom
        setPresentation(expanded: expanded)
        if expanded { layoutCommandGroups(); return }
        hostSearch(nil)
        if custom { layoutCustom(); return }
        restoreDefaultGroups()
        let gh = Self.capsuleHeight
        let gy = (bounds.height - gh) / 2
        let inset = Self.capsuleInset
        let bw = Self.buttonSize.width, bh = Self.buttonSize.height
        let by = (gh - bh) / 2

        navGroup.frame = CGRect(x: leftInset, y: gy, width: 3 * bw + 2 * inset, height: gh)
        back.frame = CGRect(x: inset, y: by, width: bw, height: bh)
        forward.frame = CGRect(x: back.frame.maxX, y: by, width: bw, height: bh)
        up.frame = CGRect(x: forward.frame.maxX, y: by, width: bw, height: bh)

        let modeW = Self.viewModeWidth
        modeGroup.frame = CGRect(x: navGroup.frame.maxX + Self.groupSpacing, y: gy, width: modeW + 2 * inset, height: gh)
        viewMode.frame = CGRect(x: inset, y: by, width: modeW, height: bh)

        // Icon only, like its neighbours: the title stays for its accessibility label, the tooltip says the rest.
        split.showsTitle = false
        let fieldMinX = modeGroup.frame.maxX + Self.fieldLeadingGap
        let splitW = split.intrinsicContentSize.width + 6
        let trailing = defaultTrailingButtons
        let actionW = splitW + CGFloat(trailing.count) * bw + 2 * inset
        actionGroup.frame = CGRect(x: bounds.width - Self.trailingMargin - actionW, y: gy, width: actionW, height: gh)
        split.frame = CGRect(x: inset, y: by, width: splitW, height: bh)
        var x = split.frame.maxX
        for b in trailing {
            b.frame = CGRect(x: x, y: by, width: bw, height: bh)
            x += bw
        }

        layoutFields(
            from: fieldMinX, to: actionGroup.frame.minX - Self.fieldTrailingGap, y: gy, height: gh)
    }

    func refreshShortcutTooltips() {
        func update(_ view: FlatButton, command: ToolbarCommand) {
            guard let binding = command.menuBinding else { return }
            let title = command == .split ? splitTooltipTitle : command.title
            let shortcut = MenuCommandRegistry.shared.shortcut(for: binding.action, tag: binding.tag)
            let tooltip: String
            if (command == .split || command == .link), !view.isEnabled {
                tooltip = MainWindowController.noSplitInColumns
            } else {
                tooltip = shortcut.isEmpty ? title : title + " (" + shortcut.display + ")"
            }
            guard view.toolTip != tooltip else { return }
            view.toolTip = tooltip; view.setAccessibilityHelp(tooltip)
        }
        for command in ToolbarCommand.allCases {
            if let button = button(for: command) { update(button, command: command) }
        }
        update(linkFolders, command: .link)
        if let binding = ToolbarCommand.search.menuBinding {
            let shortcut = MenuCommandRegistry.shared.shortcut(for: binding.action, tag: binding.tag)
            search.shortcut = shortcut.isEmpty ? "" : shortcut.display
        }
    }

    func updateAvailability(in owner: MainWindowController) {
        for command in [ToolbarCommand.back, .forward, .up, .split, .link, .viewMode, .search] {
            button(for: command)?.isEnabled = owner.canPerformToolbarCommand(command)
        }
        linkFolders.isEnabled = owner.canPerformToolbarCommand(.link)
        updateSharingAvailability(in: owner)
    }

    /// The customized toolbar still exposes this command when the pane divider has no room for a button.
    func updateLinkedBrowsing(linked: Bool, missingCounterpart: Bool) {
        let buttons: [FlatButton?] = [linkFolders, extraButtons[.link]]
        for case let button? in buttons {
            button.isToggled = linked
            button.iconName = missingCounterpart ? "edit-unlink" : "insert-link"
            button.setAccessibilityLabel(missingCounterpart ? "Linked Browsing, matching folder missing" : ToolbarCommand.link.title)
        }
    }

    func updateSharingAvailability(in owner: MainWindowController) {
        let enabled = owner.canPerformToolbarCommand(.share)
        for command in [ToolbarCommand.share, .airDrop] where extraButtons[command]?.isEnabled != enabled {
            extraButtons[command]?.isEnabled = enabled
        }
    }

    private func button(for command: ToolbarCommand) -> FlatButton? {
        switch command {
        case .back: return back
        case .forward: return forward
        case .up: return up
        case .viewMode: return viewMode
        case .split: return split
        case .search: return search
        case .menu: return hamburger
        case .location: return nil
        default: return extraButtons[command]
        }
    }
    /// The button for a command, if the toolbar has it (tests).
    func buttonForTesting(_ command: ToolbarCommand) -> FlatButton? { button(for: command) }

    func perform(_ command: ToolbarCommand) {
        guard let controller = window?.windowController as? MainWindowController,
            controller.canPerformToolbarCommand(command), let button = button(for: command)
        else { return }
        switch command {
        case .customTools: controller.showToolbarCustomTools(button)
        case .action: controller.showActionMenu(from: button)
        default:
            guard let binding = command.menuBinding else { return }
            // Address the clicked browser even when another window has focus. Search toggles and sharing
            // anchors its picker when the sender is a button. Panel actions require a tagged menu item.
            let target: NSObject = command == .commandPalette ? AppDelegate.shared : controller
            if binding.tag != 0 {
                let item = NSMenuItem(title: command.title, action: binding.action, keyEquivalent: "")
                item.tag = binding.tag
                NSApp.sendAction(binding.action, to: target, from: item)
            } else {
                NSApp.sendAction(binding.action, to: target, from: button)
            }
        }
    }

    /// After Split in the default layout: Search, then Dolphin's menu, or Finder's Share and Action ⋯ with the Mac keys.
    private var defaultTrailingButtons: [FlatButton] {
        Settings.shared.defaultToolbarCommands.drop(while: { $0 != .split }).dropFirst().compactMap { button(for: $0) }
    }
    private func restoreDefaultGroups() {
        customGroups.values.forEach { $0.isHidden = true }
        navGroup.isHidden = false; modeGroup.isHidden = false; actionGroup.isHidden = false
        viewMode.showsMenuIndicator = true; viewMode.isSplitButton = true
        let trailing = defaultTrailingButtons
        for (button, group) in [(back, navGroup), (forward, navGroup), (up, navGroup), (viewMode, modeGroup), (split, actionGroup)]
            + trailing.map({ ($0, actionGroup) })
        {
            if button.superview !== group.content { button.removeFromSuperview(); group.content.addSubview(button) }
            button.isHidden = false
        }
        // The other key set's trailing buttons, left in the capsule from before a switch.
        for b in [hamburger] + [extraButtons[.share], extraButtons[.action]].compactMap({ $0 }) where !trailing.contains(where: { $0 === b }) {
            if b.superview === actionGroup.content { b.removeFromSuperview() }
        }
    }
    private func layoutCustom() {
        navGroup.isHidden = true; modeGroup.isHidden = true; actionGroup.isHidden = true
        viewMode.showsMenuIndicator = false; viewMode.isSplitButton = false
        customGroups.values.forEach { $0.isHidden = true }
        var commands = Settings.shared.toolbarCommands
        if separate { commands.removeAll { $0 == .location } }
        if Settings.shared.customToolsIfLoaded.contains(where: { $0.placements.contains(.toolbar) }), !commands.contains(.customTools) {
            commands.append(.customTools)
        }
        let gh = Self.capsuleHeight, gy = (bounds.height - gh) / 2
        let gap: CGFloat = 6
        let available = max(0, bounds.width - leftInset - Self.trailingMargin)
        let capacity = max(1, Int((available - 80) / 36))
        if commands.filter({ $0 != .location }).count > capacity {
            let visible = Set(commands.filter { $0 != .location && $0 != .menu }.prefix(max(0, capacity - 1)))
            commands = commands.filter { $0 == .location || visible.contains($0) }
            commands.append(.menu)  // Overflow actions remain reachable through the main menu.
        }
        let fixed = commands.filter { $0 != .location }
        let desiredField = separate ? 0 : navigatorViews.count == 2 ? 180.0 : 100.0
        let bw = max(24, min(42, (available - desiredField - CGFloat(commands.count - 1) * gap) / CGFloat(max(1, fixed.count))))
        let locationWidth = max(0, available - CGFloat(fixed.count) * bw - CGFloat(commands.count - 1) * gap)
        var x = leftInset
        split.showsTitle = false
        for command in commands {
            if command == .location {
                layoutFields(from: x, to: x + locationWidth, y: gy, height: gh); x += locationWidth + gap; continue
            }
            guard let button = button(for: command) else { continue }
            let group: GlassGroup
            if let existing = customGroups[command] {
                group = existing
            } else {
                group = GlassGroup(); customGroups[command] = group; addSubview(group)
            }
            if button.superview !== group.content { button.removeFromSuperview(); group.content.addSubview(button) }
            group.isHidden = false; button.isHidden = false
            group.frame = CGRect(x: x, y: gy, width: bw, height: gh)
            button.frame = group.bounds.insetBy(dx: 3, dy: 3)
            x += bw + gap
        }
    }

    /// Location field(s) between `minX` and `maxX`: capped in width so the toolbar keeps free space to grab the
    /// window; in a split, one field per pane, the second starting where the right pane starts (Dolphin).
    private func layoutFields(from minX: CGFloat, to maxX: CGFloat, y: CGFloat, height: CGFloat) {
        guard !separate else { return }
        let seam = paneRanges.count == 2 ? convert(CGPoint(x: paneRanges[1].lowerBound, y: 0), from: nil).x : (minX + maxX) / 2
        let pairWidth: CGFloat = 34
        let pairGap = pairWidth / 2 + Self.groupSpacing
        let hasPair = navigatorViews.count == 2 && paneRanges.count == 2 && seam - pairGap - minX >= 160 && maxX - seam - pairGap >= 160
        pairGroup.isHidden = !hasPair
        let gap: CGFloat = hasPair ? pairGap : Self.fieldSpacing
        let available = max(0, maxX - minX)
        if navigatorViews.count == 2, paneRanges.count == 2 {
            // Each field at least minFieldWidth while there is room for both; never over the buttons on the right.
            let splitX = convert(CGPoint(x: paneRanges[1].lowerBound, y: 0), from: nil).x
            let minW = min(Self.minFieldWidth, max(0, (available - gap) / 2), max(0, splitX - gap - minX))
            if hasPair {
                pairGroup.frame = CGRect(x: splitX - pairWidth / 2, y: y + (height - pairWidth) / 2, width: pairWidth, height: pairWidth)
                linkFolders.frame = CGRect(x: 4, y: 3, width: 28, height: 28)
            }
            let rightX = hasPair ? min(max(splitX + gap, minX + minW + gap), minX + available - minW) : minX + (available + gap) / 2
            let leftW = hasPair ? max(minW, min(splitX - gap, rightX - gap) - minX) : (available - gap) / 2
            fieldGroups[0].frame = CGRect(x: minX, y: y, width: leftW, height: height)
            fieldGroups[1].frame = CGRect(x: rightX, y: y, width: max(0, minX + available - rightX), height: height)
        } else {
            let w = min(available, max(360, min(760, available * 0.86)))
            fieldGroups[0].frame = CGRect(x: minX, y: y, width: w, height: height)
        }
        // A sliver of a field shows nothing useful (a tiny window with sidebar): leave the space empty instead.
        for (i, g) in fieldGroups.enumerated() { g.isHidden = i >= navigatorViews.count || g.frame.width < Self.minUsableFieldWidth }
        for (i, n) in navigatorViews.enumerated() { n.frame = fieldGroups[i].bounds.insetBy(dx: 4, dy: 1) }
    }

    // MARK: Presentation
    private func configurePresentation() {
        pathBar.owner = self
        for v in [splitGroup, searchGroup, folderTitle] as [NSView] { addSubview(v) }
        folderTitle.lineBreakMode = .byTruncatingTail
        for (i, pair) in modes.enumerated() {
            let (mode, b) = pair
            b.symbol = ["list.bullet", "square.grid.2x2", "rectangle.split.3x1"][i]
            b.onClick = { [weak self] in
                guard let owner = self?.controller, owner.canPerformToolbarCommand(.viewMode) else { return }
                owner.show(mode)
            }
            b.menuProvider = { [weak self] in self?.controller?.viewSettingsMenu() }
        }
        sortButton.symbol = "arrow.up.arrow.down"
        sortButton.menuProvider = { [weak self] in self?.controller?.sortMenu() }
        shelfButton.symbol = "tray"; infoButton.symbol = "info.circle"
        for (b, tag) in [(shelfButton, 4), (infoButton, 1)] {
            b.onClick = { [weak self] in
                let item = NSMenuItem(); item.tag = tag
                self?.controller?.togglePanel(item)
                self?.needsLayout = true
            }
        }
        for i in fieldGroups.indices {
            filters[i].symbol = "line.3.horizontal.decrease"
            filters[i].onClick = { [weak self] in self?.activatePane(i)?.showFilterBar(nil) }
            options[i].symbol = "chevron.down"
            options[i].menuProvider = { [weak self] in self?.activatePane(i)?.viewSettingsMenu() }
        }
        Theme.whenChanged(self) { [weak self] in
            self?.needsLayout = true
            self?.pathBar.needsLayout = true
        }
    }

    private func activatePane(_ index: Int) -> MainWindowController? {
        guard let owner = controller, navigatorViews.indices.contains(index) else { return nil }
        owner.breadcrumbActivated(navigatorViews[index])
        return owner
    }

    private func setPresentation(expanded: Bool) {
        let below = separate
        background.isHidden = below; hairline.isHidden = below
        for (i, group) in fieldGroups.enumerated() {
            let host: NSView = below ? pathBar : self
            if group.superview !== host { group.removeFromSuperview(); host.addSubview(group) }
            for button in [filters[i], options[i]] {
                if below && button.superview == nil { group.content.addSubview(button) }
                if !below && button.superview != nil { button.removeFromSuperview() }
            }
        }
        if below { pairGroup.isHidden = true; pathBar.needsLayout = true }
        searchGroup.isHidden = !expanded; splitGroup.isHidden = !expanded; folderTitle.isHidden = !expanded
        if !expanded {
            if let terminal = extraButtons[.terminal], terminal.superview === actionGroup.content { terminal.removeFromSuperview() }
            if linkFolders.superview !== pairGroup.content { linkFolders.removeFromSuperview(); pairGroup.content.addSubview(linkFolders) }
            for b in modes.map({ $0.1 }) + [shelfButton, infoButton, sortButton] where b.superview != nil { b.removeFromSuperview() }
            for b in [back, forward, up, split, search, hamburger] + extraButtons.values.compactMap({ $0 as? ToolbarSymbolButton }) {
                b.symbol = nil; b.selected = false; b.searchCaption = nil
            }
            split.showsMenuIndicator = navigatorViews.count == 2; split.isSplitButton = split.showsMenuIndicator
        }
    }

    func layoutPathBar() {
        guard separate else { return }
        let width = pathBar.bounds.width, h = min(pathBar.bounds.height, DesignStyle.metric("controlHeight", 36) - 2)
        let inset = DesignStyle.metric("gutter", 8) + 1
        for (i, g) in fieldGroups.enumerated() {
            g.isHidden = !navigatorViews.indices.contains(i)
            guard !g.isHidden else { continue }
            let x, end: CGFloat
            if navigatorViews.count == 2 && paneRanges.count == 2 {
                x = max(0, pathBar.convert(CGPoint(x: paneRanges[i].lowerBound, y: 0), from: nil).x)
                end = min(width, pathBar.convert(CGPoint(x: paneRanges[i].upperBound, y: 0), from: nil).x)
            } else {
                let w = width / CGFloat(navigatorViews.count)
                x = CGFloat(i) * w; end = x + w
            }
            let w = max(0, end - x - 2 * inset)
            g.frame = CGRect(x: x + inset, y: floor((pathBar.bounds.height - h) / 2), width: w, height: h)
            let n = navigatorViews[i]
            let show = w >= 155 && !n.isEditing
            for (j, b) in [filters[i], options[i]].enumerated() {
                b.isHidden = !show
                b.frame = CGRect(x: w - 68 + CGFloat(j) * 30, y: 0, width: 30, height: h)
                b.isEnabled = !((controller?.tab.containers[safe: i])?.showsAirDrop ?? false)
            }
            n.frame = CGRect(x: 4, y: 1, width: max(0, w - (show ? 72 : 8)), height: max(0, h - 2))
        }
    }

    private func layoutCommandGroups() {
        customGroups.values.forEach { $0.isHidden = true }
        let layout = ToolbarArrangement(
            bounds: bounds, leading: leftInset, height: DesignStyle.metric("controlHeight", 36), gutter: DesignStyle.metric("gutter", 8))
        let owner = controller
        let mode = owner?.view.showsApps == true ? ViewMode.icons : owner?.view.model.props.mode
        let heading = owner.map { PlacesModel.shared.title(for: $0.view.url) ?? $0.view.url.folderName } ?? ""
        let nominal = Theme.fontSize + 5
        let titleFont = DesignStyle.font(size: nominal, weight: .bold)
        if folderTitle.stringValue != heading { folderTitle.stringValue = heading }
        folderTitle.toolTip = heading
        folderTitle.textColor = Theme.windowText
        // Account for the field cell's padding and rounding at every backing scale.
        let available = max(0, layout.title.width - 8)
        let measured = (heading as NSString).size(withAttributes: [.font: titleFont]).width
        let fitted = max(Theme.fontSize, min(nominal, floor(nominal * available / max(1, measured))))
        let font = DesignStyle.font(size: fitted, weight: .bold)
        if folderTitle.font != font { folderTitle.font = font }
        let size = folderTitle.intrinsicContentSize
        let extra = min(max(0, size.width - layout.title.width + 2), max(0, layout.title.minX - layout.groups[0].maxX - 4))
        folderTitle.frame = CGRect(
            x: layout.title.minX - extra, y: floor(layout.title.midY - size.height / 2), width: layout.title.width + extra, height: size.height)
        folderTitle.isHidden = layout.condensed
        viewMode.showsMenuIndicator = false; viewMode.isSplitButton = false
        split.showsTitle = false; split.showsMenuIndicator = false; split.isSplitButton = false
        split.selected = navigatorViews.count == 2
        back.symbol = "chevron.left"; forward.symbol = "chevron.right"; up.symbol = "arrow.up"
        split.symbol = "rectangle.split.2x1"; search.symbol = "magnifyingglass"
        search.searchCaption =
            (owner?.view.searchBar.isHidden == false ? owner?.view.searchBar.field.stringValue : nil).flatMap { $0.isEmpty ? nil : $0 } ?? "Search"
        let menu = Settings.shared.shortcutKeySet == .mac ? extraButtons[.action] ?? hamburger : hamburger
        (menu as? ToolbarSymbolButton)?.symbol = "ellipsis.circle"
        let terminal = extraButtons[.terminal]
        (terminal as? ToolbarSymbolButton)?.symbol = "terminal"
        terminal?.isToggled = owner?.showTerminal == true
        infoButton.isToggled = owner?.showInformation == true
        shelfButton.isToggled = owner?.showShelf == true
        sortButton.isEnabled = viewMode.isEnabled
        for (m, b) in modes {
            b.isEnabled = viewMode.isEnabled
            b.isToggled = m == mode && b.isEnabled
        }
        let viewButtons: [FlatButton] = layout.minimal ? [viewMode] : modes.map { $0.1 }
        let splitButtons: [FlatButton] = layout.minimal ? [split] : [sortButton, split, linkFolders]
        let panels: [FlatButton] = layout.minimal ? [menu] : [terminal, shelfButton, infoButton, menu].compactMap { $0 }
        let groups: [(GlassGroup, [FlatButton])] = [
            (navGroup, [back, forward, up]), (modeGroup, viewButtons), (splitGroup, splitButtons), (actionGroup, panels), (searchGroup, [search]),
        ]
        for (i, pair) in groups.enumerated() {
            let (group, buttons) = pair
            group.isHidden = false
            group.frame = group === searchGroup ? layout.search : layout.groups[i]
            for old in group.content.subviews where old !== hostedSearch?.field && !buttons.contains(where: { $0 === old }) {
                old.removeFromSuperview()
            }
            for (j, b) in buttons.enumerated() {
                if b.superview !== group.content { b.removeFromSuperview(); group.content.addSubview(b) }
                b.isHidden = false
                b.frame =
                    group === searchGroup
                    ? group.bounds : CGRect(x: 4 + layout.step * CGFloat(j), y: 2, width: layout.step, height: max(0, group.bounds.height - 4))
            }
        }
        let bar = owner?.view.searchBar
        hostSearch(layout.search.width >= 148 && bar?.isHidden == false ? bar : nil)
    }

    // Empty toolbar space behaves like a title bar: drag moves the window, double-click zooms.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            if action == "Minimize" { window?.performMiniaturize(nil) } else if action != "None" { window?.performZoom(nil) }
            return
        }
        window?.performDrag(with: event)
    }
}

extension ToolbarCommand {
    /// Share the menu's action and tag for dispatch, shortcut overrides and accessibility help.
    @MainActor var menuBinding: (action: Selector, tag: Int)? {
        typealias W = MainWindowController
        switch self {
        case .back: return (#selector(W.goBack(_:)), 0)
        case .forward: return (#selector(W.goForward(_:)), 0)
        case .up: return (#selector(W.goUp(_:)), 0)
        case .search: return (#selector(W.showSearch(_:)), 0)
        case .split: return (#selector(W.toggleSplit(_:)), 0)
        case .link: return (#selector(W.toggleLinkedBrowsing(_:)), 0)
        case .reload: return (#selector(W.reloadView(_:)), 0)
        case .newTab: return (#selector(W.newTab(_:)), 0)
        case .terminal: return (#selector(W.togglePanel(_:)), 3)
        case .commandPalette: return (#selector(AppDelegate.showCommandPalette(_:)), 0)
        case .share: return (#selector(W.shareItems(_:)), 0)
        case .airDrop: return (#selector(W.airDropItems(_:)), 0)
        case .menu, .viewMode, .location, .action, .customTools: return nil
        }
    }
}

private extension ToolbarCommand {
    var iconName: String {
        switch self {
        case .reload: return "view-refresh"
        case .newTab: return "tab-new"
        case .terminal: return "utilities-terminal"
        case .commandPalette: return "system-search"
        case .link: return "insert-link"
        case .customTools: return "system-run"
        case .share: return "document-share"
        case .airDrop: return "airdrop"
        case .action: return "overflow-menu"
        default: return "application-menu"
        }
    }
}

/// Seam controls share the parent glass capsule; each toggles a circular accent fill, never a square bezel.
final class PairToolbarButton: FlatButton {
    private let symbol = PairToolbarSymbolView()
    private var shownSymbol = ""
    override init(frame: CGRect) {
        super.init(frame: frame); addSubview(symbol); symbol.imageScaling = .scaleProportionallyUpOrDown; symbol.setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); symbol.frame = bounds.insetBy(dx: 5, dy: 5) }
    override func draw(_ dirty: NSRect) {
        if isToggled {
            (iconName == "edit-unlink" ? Theme.transferChanged.withAlphaComponent(0.16) : Theme.selection.withAlphaComponent(0.32)).setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        let name = DesignStyle.symbol("insert-link", "link")
        if shownSymbol != name {
            symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            shownSymbol = name
        }
        symbol.contentTintColor = iconName == "edit-unlink" ? Theme.transferChanged : (isToggled ? Theme.accent : Theme.windowText)
        symbol.alphaValue = isEnabled ? 1 : 0.35
        if iconName == "edit-unlink" {
            Theme.transferChanged.setStroke(); let slash = NSBezierPath(); slash.move(to: CGPoint(x: 5, y: 5)); slash.line(to: CGPoint(x: 23, y: 23));
            slash.lineWidth = 1.5; slash.stroke()
        }
    }
}

private final class PairToolbarSymbolView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

import AppKit
import PorpoiseServices

/// Both presentations keep the original tab controller, child controllers and page scroll views.
/// In a narrow window the page picker replaces the sidebar rather than squeezing the forms.
final class SettingsNavigation: NSTabView {
    private let chrome = SettingsNavigationChrome()
    private var minimumPageWidth: CGFloat = 560
    private var collapsed = false
    private(set) var usesSidebar = false
    var showsSidebar: Bool { usesSidebar && !collapsed && bounds.width >= minimumPageWidth + sidebarWidth + margin }
    var pageButtons: [NSButton] { chrome.rows }
    private var sidebarWidth: CGFloat { DesignStyle.metric("settingsSidebarWidth", 228) }
    private var margin: CGFloat { min(DesignStyle.metric("windowInset", Tokens.Space.s), max(0, (bounds.width - minimumPageWidth) / 2)) }
    private var header: CGFloat { DesignStyle.metric("toolbarHeight", 62) - 1 }

    static var prefersSidebar: Bool { DesignStyle.option("settingsNavigation", "toolbar") == "sidebar" }

    func install(in tabs: ThemedTabViewController, window: NSWindow, minimumWidth: CGFloat) {
        minimumPageWidth = minimumWidth
        chrome.configure(tabs.tabViewItems) { [weak tabs] index in tabs?.selectedTabViewItemIndex = index }
        chrome.toggle.handler = { [weak self] _ in
            guard let self else { return }
            collapsed.toggle()
            needsLayout = true
        }
        addSubview(chrome, positioned: .below, relativeTo: nil)
        Theme.whenChanged(self) { [weak self, weak tabs, weak window] in
            guard let self, let tabs, let window else { return }
            let sidebar = Self.prefersSidebar
            usesSidebar = sidebar
            chrome.isHidden = !sidebar
            if tabs.tabStyle != (sidebar ? .unspecified : .toolbar) { tabs.tabStyle = sidebar ? .unspecified : .toolbar }
            if window.styleMask.contains(.fullSizeContentView) != sidebar {
                if sidebar { window.styleMask.insert(.fullSizeContentView) } else { window.styleMask.remove(.fullSizeContentView) }
            }
            window.titleVisibility = sidebar ? .hidden : .visible
            window.titlebarAppearsTransparent = true
            drawsBackground = false
            for item in tabs.tabViewItems {
                let view = item.viewController?.view
                view?.wantsLayer = true
                view?.layer?.cornerRadius = sidebar ? DesignStyle.metric("paneRadius", Tokens.Radius.card) : 0
                view?.layer?.cornerCurve = .continuous
                view?.layer?.masksToBounds = sidebar
            }
            self.selectionChanged()
        }
    }

    func selectionChanged() {
        if let selectedTabViewItem { chrome.select(indexOfTabViewItem(selectedTabViewItem)) }
        needsLayout = true
    }

    override var contentRect: NSRect {
        guard usesSidebar else { return super.contentRect }
        let left = showsSidebar ? sidebarWidth + 1 : margin
        return NSRect(
            x: left, y: isFlipped ? header : margin, width: max(0, bounds.width - left - margin), height: max(0, bounds.height - header - margin))
    }

    override func layout() {
        super.layout()
        guard usesSidebar else { return }
        chrome.frame = bounds
        chrome.configureLayout(
            sidebar: showsSidebar ? sidebarWidth : 0,
            canExpand: bounds.width >= minimumPageWidth + sidebarWidth + margin,
            page: convert(contentRect, to: chrome))
        if let page = selectedTabViewItem?.view, page.superview === self, page.frame != contentRect { page.frame = contentRect }
    }
}

private final class SettingsNavigationChrome: NSView {
    override var isFlipped: Bool { true }
    private(set) var rows: [SettingsPageButton] = []
    private var sidebar: NSRect = .zero
    private var page: NSRect = .zero
    private let heading = NSTextField(labelWithString: "Settings")
    private let title = NSTextField(labelWithString: "")
    let toggle = ClosureButton(title: "") { _ in }
    private var picker: ClosurePopup?

    func configure(_ items: [NSTabViewItem], select: @escaping (Int) -> Void) {
        toggle.isBordered = false
        toggle.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
        toggle.imagePosition = .imageOnly
        for v in [heading, title, toggle] as [NSView] { addSubview(v) }
        let picker = ClosurePopup { if $0.indexOfSelectedItem >= 0 { select($0.indexOfSelectedItem) } }
        picker.setAccessibilityLabel("Settings page")
        picker.addItems(withTitles: items.map(\.label))
        self.picker = picker
        addSubview(picker)
        for (index, item) in items.enumerated() {
            let row = SettingsPageButton(item: item) { select(index) }
            rows.append(row)
            addSubview(row)
        }
    }

    func select(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        title.stringValue = rows[index].title
        picker?.selectItem(at: index)
        for (i, row) in rows.enumerated() { row.state = i == index ? .on : .off; row.needsDisplay = true }
    }

    func configureLayout(sidebar width: CGFloat, canExpand: Bool, page: NSRect) {
        self.page = page
        let gap = DesignStyle.metric("gutter", Tokens.Space.s)
        let visible = width > 0
        sidebar = visible ? NSRect(x: gap, y: gap, width: width - 2 * gap, height: max(0, bounds.height - 2 * gap)) : .zero
        title.isHidden = !visible
        heading.isHidden = !visible
        toggle.isHidden = !canExpand
        toggle.setAccessibilityLabel(visible ? "Hide settings sidebar" : "Show settings sidebar")
        toggle.frame = NSRect(x: visible ? sidebar.maxX - 40 : 84, y: page.minY / 2 - 14, width: 28, height: 28)
        picker?.isHidden = visible
        picker?.frame = NSRect(x: canExpand ? 120 : 88, y: page.minY / 2 - 13, width: 224, height: 26)
        heading.textColor = Theme.windowTextInactive
        heading.font = Tokens.font(.callout, weight: .semibold)
        heading.frame = NSRect(x: gap + 14, y: page.minY + 8, width: 140, height: 18)
        title.font = NSFontManager.shared.convert(DesignStyle.font(size: Theme.fontSize + 5), toHaveTrait: .boldFontMask)
        title.textColor = Theme.windowText
        title.frame = NSRect(x: page.minX + 22, y: page.minY / 2 - 11, width: max(page.width - 40, 0), height: 26)
        let step = min(DesignStyle.metric("sidebarRowHeight", 32) + 2, max(24, (bounds.height - page.minY - gap - 31) / CGFloat(max(1, rows.count))))
        for (i, row) in rows.enumerated() {
            row.isHidden = !visible
            row.frame = NSRect(x: gap + 7, y: page.minY + 32 + step * CGFloat(i), width: max(0, sidebar.width - 14), height: step)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        DesignStyle.drawBackdrop(in: bounds)
        if !sidebar.isEmpty { DesignStyle.drawFrost(in: sidebar, radius: DesignStyle.metric("sidebarRadius", Tokens.Radius.sheet)) }
        let radius = DesignStyle.metric("paneRadius", Tokens.Radius.card)
        Theme.viewBackground.setFill()
        NSBezierPath(roundedRect: page, xRadius: radius, yRadius: radius).fill()
    }
}

private final class SettingsPageButton: NSButton {
    private let choose: () -> Void
    init(item: NSTabViewItem, select: @escaping () -> Void) {
        choose = select
        super.init(frame: .zero)
        title = item.label
        image = item.image
        isBordered = false
        target = self
        action = #selector(activate)
        setAccessibilityLabel(title)
        setAccessibilityRole(.radioButton)
        setAccessibilityRoleDescription("tab")
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func activate() { choose() }
    override func draw(_ dirtyRect: NSRect) {
        let selected = state == .on
        let filled = selected && DesignStyle.option("selection", "solid") != "outline"
        let rect = bounds.insetBy(dx: 0, dy: 3)
        let radius = DesignStyle.metric("sidebarSelectionRadius", Tokens.Radius.row)
        if selected {
            DesignStyle.drawSelection(in: rect, radius: radius)
        } else if isHighlighted {
            Theme.itemHoverFill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        let conf = NSImage.SymbolConfiguration(pointSize: Tokens.FontSize.title3, weight: .regular).applying(
            .init(paletteColors: [filled ? Theme.selectionText : Theme.accent]))
        if let img = image?.withSymbolConfiguration(conf) {
            img.draw(in: NSRect(x: 19 - img.size.width / 2, y: bounds.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        let font = selected ? Theme.boldFont : Theme.font
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let line = ceil(font.ascender - font.descender)
        (title as NSString).draw(
            in: NSRect(x: 39, y: bounds.midY - line / 2, width: max(1, bounds.width - 44), height: line + 1),
            withAttributes: [.font: font, .foregroundColor: filled ? Theme.selectionText : Theme.windowText, .paragraphStyle: style])
    }
}

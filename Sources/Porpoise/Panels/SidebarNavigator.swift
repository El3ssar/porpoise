import AppKit

/// The top of the sidebar: Places and Folders as two tabs of one navigator, each at the sidebar's full height, with a
/// small segmented switch above them (as Xcode's navigators). The window decides which tab shows (`show`); the switch
/// only asks it to (`onChoose`), so F9, F7 and the View menu go through the same path as a click.
final class SidebarNavigator: NSView {
    enum Tab: String, CaseIterable {
        case places, folders

        var title: String { self == .places ? "Places" : "Folders" }
    }

    let picker = NSSegmentedControl()
    /// Mounted in the sidebar's title area. Both presentations drive the same onChoose action.
    let compactPicker = NSButton()
    private var compact: Bool { DesignStyle.option("sidebarPicker", "segmented") == "compact" }
    private func refreshPicker() {
        let next: Tab = tab == .places ? .folders : .places
        compactPicker.toolTip = "Show " + next.title
        compactPicker.setAccessibilityLabel("Show " + next.title)
        compactPicker.setAccessibilityValue(tab.title)
        picker.isHidden = compact
        compactPicker.isHidden = !compact || superview == nil
        needsLayout = true
    }
    @objc private func toggleTab() { onChoose?(tab == .places ? .folders : .places) }

    /// A segment was clicked (or chosen with the keyboard); not called by `show`.
    var onChoose: ((Tab) -> Void)?
    private(set) var tab: Tab = .places
    private(set) var content: NSView?
    /// A hairline under the switch while the tab's list is scrolled, so fixed chrome and scrolling rows stay apart.
    let edge = NSView()
    private var observers: [NSObjectProtocol] = []
    private var contentObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // AppKit's own control in the native theme (DESIGN-CONTRACT N1); palette themes give it their accent below.
        compactPicker.title = ""
        compactPicker.isBordered = false
        compactPicker.imagePosition = .imageOnly
        compactPicker.target = self
        compactPicker.action = #selector(toggleTab)
        picker.cell = SidebarPickerCell()
        picker.segmentCount = Tab.allCases.count
        picker.trackingMode = .selectOne
        picker.controlSize = .small
        picker.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        picker.segmentDistribution = .fillEqually
        picker.selectedSegment = 0
        picker.target = self
        picker.action = #selector(chosen)
        picker.setAccessibilityLabel("Sidebar")
        for t in Tab.allCases {
            picker.setLabel(t.title, forSegment: t.index)
            picker.setToolTip("Show \(t.title)", forSegment: t.index)
        }
        picker.sizeToFit()
        addSubview(picker)
        edge.wantsLayer = true
        edge.isHidden = true
        addSubview(edge)
        Theme.whenChanged(self) { [weak self] in
            self?.edge.layer?.backgroundColor = Theme.separator.cgColor
            self?.dressPicker()
            self?.compactPicker.image = NSImage(systemSymbolName: DesignStyle.symbol("sidebar", "sidebar.left"), accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
            self?.compactPicker.contentTintColor = Theme.windowText
            self?.refreshPicker()
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        contentObserver.map(NotificationCenter.default.removeObserver)
    }

    /// Palette themes fill the selected segment with their accent while the window is key. Not otherwise: an accent
    /// fill in an inactive window comes out darker than the other segment and reads as the opposite choice; AppKit's
    /// own inactive look (the selected segment raised) is right in every theme.
    private func dressPicker() {
        picker.selectedSegmentBezelColor = !Tokens.isNative && window?.isKeyWindow == true ? Theme.accent : nil
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // The sidebar can stay on screen showing only the Shelf.
        refreshPicker()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        // Out of a window, `object: nil` would hear every window's key changes.
        guard let window else { return }
        observers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in self?.dressPicker() }
        }
        dressPicker()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows `view` as `tab`'s content (the one view the window keeps for it) and selects its segment.
    func show(_ tab: Tab, _ view: NSView) {
        self.tab = tab
        refreshPicker()
        picker.selectedSegment = tab.index
        guard content !== view else { return }
        content?.removeFromSuperview()
        content = view
        addSubview(view, positioned: .below, relativeTo: edge)
        contentObserver.map(NotificationCenter.default.removeObserver)
        contentObserver = nil
        if let clip = Self.scrollView(in: view)?.contentView {
            clip.postsBoundsChangedNotifications = true
            contentObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) {
                [weak self] _ in self?.updateEdge()
            }
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        updateEdge()
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        view as? NSScrollView ?? view.subviews.lazy.compactMap { $0 as? NSScrollView }.first
    }

    /// The tab's list is scrolled away from its top.
    var contentIsScrolled: Bool {
        guard let content, let scroll = Self.scrollView(in: content), let doc = scroll.documentView else { return false }
        let visible = scroll.documentVisibleRect
        return doc.isFlipped ? visible.minY > 0.5 : visible.maxY < doc.bounds.maxY - 0.5
    }

    private func updateEdge() { edge.isHidden = !contentIsScrolled }

    override func layout() {
        super.layout()
        // Utility panels inside the window use 12-pt margins (DESIGN-CONTRACT S2); 8 above and below the switch.
        let inset = Tokens.Space.m, gap = Tokens.Space.s
        let h = picker.fittingSize.height
        picker.frame = CGRect(x: inset, y: bounds.height - gap - h * 2, width: max(0, bounds.width - inset * 2), height: h * 2)
        let width = picker.frame.width / CGFloat(picker.segmentCount)
        for segment in 0..<picker.segmentCount where picker.width(forSegment: segment) != width {
            picker.setWidth(width, forSegment: segment)
        }
        let contentHeight = compact ? bounds.height : max(0, picker.frame.minY - gap)
        content?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentHeight)
        edge.frame = CGRect(x: 0, y: max(0, contentHeight - 1), width: bounds.width, height: 1)
    }

    @objc private func chosen() {
        guard let t = Tab.allCases[safe: picker.selectedSegment], t != tab else { return }
        onChoose?(t)
    }
}

/// AppKit's segmented bezel has a fixed height. Flexible native button bezels fill the taller control;
/// the segmented cell keeps its input, keyboard and accessibility behavior.
private final class SidebarPickerCell: NSSegmentedCell {
    override func hitTest(for event: NSEvent, in cellFrame: NSRect, of controlView: NSView) -> NSCell.HitResult {
        guard isEnabled, cellFrame.contains(controlView.convert(event.locationInWindow, from: nil)) else { return [] }
        return [.contentArea, .trackableArea]
    }

    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        super.calcDrawInfo(frame)
        let bezel = NSButtonCell(textCell: "")
        bezel.bezelStyle = .regularSquare
        bezel.setButtonType(.pushOnPushOff)
        bezel.isEnabled = isEnabled
        bezel.drawBezel(withFrame: frame, in: controlView)
        for segment in 0..<segmentCount {
            let rect = NSRect(
                x: frame.minX + CGFloat(segment) * frame.width / CGFloat(segmentCount), y: frame.minY,
                width: frame.width / CGFloat(segmentCount), height: frame.height)
            let enabled = isEnabled && isEnabled(forSegment: segment)
            let accent = isSelected(forSegment: segment) ? (controlView as? NSSegmentedControl)?.selectedSegmentBezelColor : nil
            if isSelected(forSegment: segment) {
                if let accent {
                    accent.setFill()
                    NSBezierPath(roundedRect: rect, xRadius: Tokens.Radius.small, yRadius: Tokens.Radius.small).fill()
                } else {
                    bezel.state = .on
                    bezel.isEnabled = enabled
                    bezel.drawBezel(withFrame: rect, in: controlView)
                }
            }
            let color: NSColor = !enabled ? .disabledControlTextColor : (accent == nil ? .controlTextColor : Theme.onAccent)
            let title = NSAttributedString(
                string: label(forSegment: segment) ?? "",
                attributes: [.font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize(for: controlSize)), .foregroundColor: color])
            let size = title.size()
            title.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
    }
}

extension SidebarNavigator.Tab {
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

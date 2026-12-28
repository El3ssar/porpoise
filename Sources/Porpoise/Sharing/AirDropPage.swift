import AppKit
import PorpoiseServices

/// A pane location; device discovery and sending remain in the public system sharing sheet.
final class AirDropPage: NSView {
    private let scroll = NSScrollView()
    private let content = AirDropCanvas()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "AirDrop")
    private let prompt = NSTextField(wrappingLabelWithString: "Drop files to send with AirDrop")
    private let detail = NSTextField(wrappingLabelWithString: "Choose a nearby recipient in the system AirDrop sheet.")
    let chooseButton = EntryButton(title: "Choose Files…", target: nil, action: nil)
    let selectionButton = EntryButton(title: "Send Selection", target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "Change who can discover this Mac in Control Center’s AirDrop controls.")
    private let controlsIcon = NSImageView()
    var selection: () -> [URL] = { [] }
    var selectionAllowed = true
    var selectionAvailable: () -> Bool = { false }
    var choose: ((NSWindow, @escaping ([URL]) -> Void) -> Void)?
    var onActivate: (() -> Void)?
    var onSend: (([URL], NSView) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.documentView = content
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        addSubview(scroll)
        for view in [icon, title, prompt, detail, chooseButton, selectionButton, hint] as [NSView] { content.addSubview(view) }
        controlsIcon.image = NSImage(systemSymbolName: "switch.2", accessibilityDescription: nil)
        controlsIcon.symbolConfiguration = .init(pointSize: Tokens.FontSize.body, weight: .regular)
        controlsIcon.contentTintColor = Theme.viewTextInactive
        controlsIcon.setAccessibilityElement(false)
        content.addSubview(controlsIcon)
        title.font = DesignStyle.font(size: Tokens.FontSize.title + 2, weight: .bold)
        prompt.font = DesignStyle.font(size: Tokens.FontSize.title3 + 1, weight: .medium)
        detail.font = Tokens.font(.body)
        hint.font = Tokens.font(.callout)
        for label in [title, prompt, detail, hint] { label.alignment = .center }
        for button in [chooseButton, selectionButton] { button.bezelStyle = .rounded; button.target = self }
        chooseButton.isPrimaryAction = true
        chooseButton.action = #selector(chooseFiles)
        selectionButton.action = #selector(sendSelection)
        registerForDraggedTypes(DropTargetPolicy.types)
        setAccessibilityElement(false)
        setAccessibilityLabel("AirDrop")
        chooseButton.setAccessibilityHelp("Choose files or folders to send with AirDrop.")
        selectionButton.setAccessibilityHelp("Send the other pane’s selection, or the selection from before opening AirDrop.")
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(chooseButton) ?? false }

    func refreshSelection() { selectionButton.isEnabled = selectionAllowed && selectionAvailable() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let width = max(1, scroll.contentSize.width)
        let textWidth = max(1, min(520, width - 40))
        let stacked = textWidth < 290
        let radius = min(119, width * 0.35, max(52, bounds.height * 0.205))
        let center = max(radius + 16, min(190, bounds.height * 0.32))
        content.origin = CGPoint(x: width / 2, y: center)
        content.radius = radius
        content.usesAccentMark =
            DesignStyle.option("controls", "native") == "frost"
            && ["Native macOS", Icons.nativeColourTheme].contains(Settings.shared.presentationPreferences.iconTheme)
        icon.isHidden = content.usesAccentMark
        if !icon.isHidden { icon.image = Icons.shared.image("airdrop", size: 62) }
        icon.frame = CGRect(x: (width - 62) / 2, y: center - 31, width: 62, height: 62)
        var y = center + max(53, radius * 0.67)
        func label(_ label: NSTextField, spacing: CGFloat) {
            label.textColor = label === title || label === prompt ? Theme.viewText : Theme.viewTextInactive
            label.preferredMaxLayoutWidth = textWidth
            let size = label.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: textWidth, height: 1000)) ?? .zero
            label.frame = CGRect(x: (width - textWidth) / 2, y: y, width: textWidth, height: ceil(size.height))
            y += ceil(size.height) + spacing
        }
        label(title, spacing: Tokens.Space.l + Tokens.Space.xxs)
        label(prompt, spacing: Tokens.Space.s)
        label(detail, spacing: Tokens.Space.xxl + Tokens.Space.xs)
        let buttonWidth = min(140, textWidth)
        chooseButton.frame = CGRect(x: stacked ? (width - buttonWidth) / 2 : width / 2 - 145, y: y, width: buttonWidth, height: 31)
        if stacked { y += 40 }
        selectionButton.frame = CGRect(x: stacked ? (width - buttonWidth) / 2 : width / 2 + 5, y: y, width: buttonWidth, height: 31)
        y = max(y + 59, bounds.height - 44)
        label(hint, spacing: 0)
        let hintWidth = ceil((hint.stringValue as NSString).size(withAttributes: [.font: Tokens.font(.callout)]).width)
        controlsIcon.isHidden = hintWidth + 32 > width
        controlsIcon.frame = CGRect(x: (width - hintWidth) / 2 - 25, y: hint.frame.midY - 8, width: 16, height: 16)
        content.frame = CGRect(x: 0, y: 0, width: width, height: max(bounds.height, y + 22))
        refreshSelection()
        content.needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) { onActivate?(); window?.makeFirstResponder(chooseButton) }

    @objc func chooseFiles() {
        onActivate?()
        guard let window else { return }
        if let choose {
            choose(window) { [weak self] in self?.send($0) }
            return
        }
        let panel = Self.fileChooser()
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK { self?.send(panel.urls) }
        }
    }
    static func fileChooser() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = "Send with AirDrop"; panel.prompt = "Choose"
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        return panel
    }
    @objc func sendSelection() { send(selection()) }
    func send(_ urls: [URL]) {
        guard SharingPreparation.supports(urls) else { return }
        onActivate?()
        onSend?(urls, self)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepted = SharingPreparation.supports(DropTargetPolicy.urls(sender))
        content.highlighted = accepted
        return accepted ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { content.highlighted = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        content.highlighted = false
        let urls = DropTargetPolicy.urls(sender)
        guard SharingPreparation.supports(urls) else { return false }
        send(urls)
        return true
    }
}

private final class AirDropCanvas: NSView {
    var origin = CGPoint.zero
    var radius: CGFloat = 0
    var usesAccentMark = false
    var highlighted = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        Theme.viewBackground.setFill(); bounds.fill()
        for ring in 0...2 {
            let r = radius * (1 - 0.25 * CGFloat(ring))
            let circle = NSBezierPath(ovalIn: CGRect(x: origin.x - r, y: origin.y - r, width: r * 2, height: r * 2))
            if !DesignStyle.opaque {
                Theme.accent.withAlphaComponent(0.025).setFill()
                circle.fill()
            }
            Theme.accent.withAlphaComponent(Theme.increasedContrast ? 0.32 : 0.06 + 0.04 * CGFloat(ring)).setStroke()
            circle.lineWidth = DesignStyle.metric("borderWidth", 1)
            circle.stroke()
        }
        if usesAccentMark {
            // Draw the mark at the backing scale instead of enlarging the small sidebar asset.
            Theme.accent.setStroke()
            Theme.accent.setFill()
            for r: CGFloat in [12.4, 21.7, 31] {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: CGPoint(x: origin.x, y: origin.y - 2.7), radius: r, startAngle: 126, endAngle: 414, clockwise: false)
                arc.lineCapStyle = .round
                arc.lineWidth = 5
                arc.stroke()
            }
            let pointer = NSBezierPath()
            pointer.move(to: origin)
            pointer.line(to: CGPoint(x: origin.x - 15.5, y: origin.y + 27))
            pointer.line(to: CGPoint(x: origin.x + 15.5, y: origin.y + 27))
            pointer.close()
            pointer.fill()
        }
        guard highlighted else { return }
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 20, dy: 20), xRadius: Tokens.Radius.sheet, yRadius: Tokens.Radius.sheet)
        Theme.accent.setStroke()
        border.lineWidth = 2
        border.setLineDash([6, 5], count: 2, phase: 0)
        border.stroke()
    }
}

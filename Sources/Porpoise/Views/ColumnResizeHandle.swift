import AppKit

/// The handle at the foot of a Column view divider, as in Finder: drag it to resize the column on its left,
/// Option-drag to resize every column (and the width new ones open at), double-click it to fit the longest name.
final class ColumnResizeHandle: NSView {
    /// A new width for the column, from the drag; `all` with Option held.
    var onResize: ((_ width: CGFloat, _ all: Bool) -> Void)?
    var onFit: ((_ all: Bool) -> Void)?
    /// Every column as wide as the widest needs (the handle's menu).
    var onFitEqually: (() -> Void)?
    /// The column's width when the drag started.
    var columnWidth: () -> CGFloat = { 0 }
    var onDragEnded: (() -> Void)?

    static let width: CGFloat = 12
    static let gripHeight: CGFloat = 16

    private var dragStart: (x: CGFloat, width: CGFloat)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Column width")
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The whole divider resizes; the grip at its foot shows where.
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    private var hovered = false
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        hoverArea = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func draw(_ dirty: NSRect) {
        guard DesignStyle.current == nil || hovered || Theme.increasedContrast else { return }
        let grip = CGRect(x: bounds.midX - 3, y: bounds.maxY - Self.gripHeight - 4, width: 6, height: Self.gripHeight)
        Theme.viewBackground.setFill()
        NSBezierPath(roundedRect: grip.insetBy(dx: -1, dy: -1), xRadius: Tokens.Radius.xsmall, yRadius: Tokens.Radius.xsmall).fill()
        Theme.separator.setStroke()
        let outline = NSBezierPath(roundedRect: grip, xRadius: Tokens.Radius.xsmall, yRadius: Tokens.Radius.xsmall)
        outline.lineWidth = 1
        outline.stroke()
        let lines = NSBezierPath()
        for x in [grip.midX - 1, grip.midX + 1] {
            lines.move(to: CGPoint(x: floor(x) + 0.5, y: grip.minY + 4))
            lines.line(to: CGPoint(x: floor(x) + 0.5, y: grip.maxY - 4))
        }
        Theme.viewTextInactive.setStroke()
        lines.lineWidth = 1
        lines.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onFit?(event.modifierFlags.contains(.option))
            return
        }
        dragStart = (event.locationInWindow.x, columnWidth())
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        onResize?(start.width + event.locationInWindow.x - start.x, event.modifierFlags.contains(.option))
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        onDragEnded?()
    }

    /// Finder's handle menu: fit this column, every column to its own names, or every column to the widest.
    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        m.addItem(Item("Right Size This Column") { [weak self] in self?.onFit?(false) })
        m.addItem(Item("Right Size All Columns Individually") { [weak self] in self?.onFit?(true) })
        m.addItem(Item("Right Size All Columns Equally") { [weak self] in self?.onFitEqually?() })
        return m
    }

    /// A menu item that runs a closure.
    private final class Item: NSMenuItem {
        private let run: () -> Void
        init(_ title: String, _ run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(choose), keyEquivalent: "")
            target = self
        }
        required init(coder: NSCoder) { fatalError() }
        @objc private func choose() { run() }
    }

    // VoiceOver: the splitter's value is the width; increment and decrement step it.
    override func accessibilityValue() -> Any? { NSNumber(value: Double(columnWidth())) }
    override func accessibilityPerformIncrement() -> Bool { onResize?(columnWidth() + 20, false); onDragEnded?(); return true }
    override func accessibilityPerformDecrement() -> Bool { onResize?(columnWidth() - 20, false); onDragEnded?(); return true }
}

import AppKit
import PorpoiseCore
import PorpoiseServices

/// A custom-drawn status control with the same action for mouse, keyboard and VoiceOver.
class StatusBarButton: NSView {
    var onClick: (() -> Void)?
    init(label: String) {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { KeyboardAccess.isFull() }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: Tokens.Radius.small, yRadius: Tokens.Radius.small).fill() }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(Int(event.keyCode)) { onClick?() } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let onClick else { return false }
        onClick()
        return true
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

final class ZoomGlyph: StatusBarButton {
    let large: Bool
    init(large: Bool) {
        self.large = large
        super.init(label: large ? "Larger Icons" : "Smaller Icons")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        let s: CGFloat = large ? 13 : 8
        let r = CGRect(x: (bounds.width - s) / 2, y: (bounds.height - s) / 2, width: s, height: s)
        let p = NSBezierPath(roundedRect: r, xRadius: large ? 3 : 2, yRadius: large ? 3 : 2)
        Theme.windowText.withAlphaComponent(0.75).setStroke()
        p.lineWidth = 1.3
        p.stroke()
    }
}

import AppKit
import PorpoiseServices

/// The controls keep their native actions, keyboard equivalents and accessibility roles.
final class OnboardingButton: NSButton {
    /// Measure exactly the attributed title used for drawing. Keep space around the text for focus.
    private var compactFont: NSFont {
        let size = min(Theme.fontSize, Tokens.FontSize.title)
        let custom = Theme.font
        if !Settings.shared.presentationPreferences.uiFontName.isEmpty { return NSFontManager.shared.convert(custom, toSize: size) }
        return DesignStyle.font(size: size, weight: .medium)
    }
    var compactTextSize: NSSize { (title as NSString).size(withAttributes: [.font: compactFont]) }
    func compactWidth(minimum: CGFloat) -> CGFloat { max(minimum, ceil(compactTextSize.width) + 2 * Tokens.Space.m) }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard DesignStyle.option("onboarding", "detailed") == "compact" else { super.draw(dirtyRect); return }
        let primary = keyEquivalent == "\r"
        let radius = min(bounds.height / 2, DesignStyle.metric("controlRadius", Tokens.Radius.sheet))
        let area = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: area, xRadius: radius, yRadius: radius)
        if primary {
            DesignStyle.drawSelection(in: area, radius: radius)
        } else {
            Theme.panelBackground.setFill(); path.fill()
            Theme.frame.setStroke()
            path.lineWidth = max(Theme.increasedContrast ? 1 : 0, DesignStyle.metric("borderWidth", 1))
            if path.lineWidth > 0 { path.stroke() }
        }
        if isHighlighted { Theme.buttonPressedBackground.setFill(); path.fill() }
        let color = primary && DesignStyle.option("selection", "solid") != "outline" ? Theme.selectionText : Theme.windowText
        let text = NSAttributedString(
            string: title, attributes: [.font: compactFont, .foregroundColor: color])
        let sz = text.size()
        text.draw(at: CGPoint(x: bounds.midX - sz.width / 2, y: bounds.midY - sz.height / 2))
    }
}

final class OnboardingBackdrop: NSView {
    weak var material: TintedMaterialView?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        Theme.panelBackground.setFill(); bounds.fill()
        if !DesignStyle.opaque {
            NSGradient(starting: Theme.viewBackground.withAlphaComponent(0.35), ending: Theme.windowBackground.withAlphaComponent(0.32))?.draw(
                in: bounds, angle: 58)
        }
    }
}

class OnboardingPage: NSView {
    override var isFlipped: Bool { true }
    @discardableResult func line(
        _ title: String, _ centerY: CGFloat, left: CGFloat? = nil, point: CGFloat = Tokens.FontSize.body, weight: NSFont.Weight = .regular,
        color: NSColor = Theme.windowTextInactive
    ) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = DesignStyle.font(size: point, weight: weight)
        field.textColor = color
        field.alignment = left == nil ? .center : .left
        let x = (left ?? 4) - 2
        let h = field.intrinsicContentSize.height
        field.frame = CGRect(x: x, y: centerY - h / 2, width: bounds.width - x - (left == nil ? x : 2), height: h)
        addSubview(field)
        return field
    }
}
final class OnboardingChoices: OnboardingPage {
    override func draw(_ dirtyRect: NSRect) {
        let radius = DesignStyle.metric("paneRadius", Tokens.Radius.card)
        Theme.viewBackground.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        Theme.frame.setFill()
        CGRect(x: 16, y: 52, width: bounds.width - 32, height: DesignStyle.metric("borderWidth", 1)).fill()
    }
}
final class OnboardingStepBadge: OnboardingPage {
    override func draw(_ dirtyRect: NSRect) {
        Theme.paletteColor(.hover).setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

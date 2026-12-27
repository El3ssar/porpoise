import AppKit

/// Shared presentation for the connection and folder-entry sheets. AppKit still manages
/// sheet attachment, the field editor, default and cancel buttons, and the focus loop.
final class EntryPanel: SecondaryPanel, MaterialBackedWindow {
    init(title: String) {
        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class EntrySurface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let radius = Tokens.Radius.sheet + Tokens.Radius.row
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let base = Theme.panelBackground.usingColorSpace(.sRGB) ?? Theme.panelBackground
        if DesignStyle.current != nil, !DesignStyle.opaque, DesignStyle.option("material", "opaque") == "frost" {
            let start = base.mixed(with: .white, effectiveAppearance.isDark ? 0.05 : 0.35)
            let end = base.mixed(with: Theme.windowBackground, 0.15)
            NSGradient(starting: start, ending: end)?.draw(in: path, angle: -58)
        } else {
            base.setFill()
            path.fill()
        }
        Theme.frame.setStroke()
        path.stroke()
    }

    static func style(_ field: NSTextField, label: String) {
        field.setAccessibilityLabel(label)
        field.bezelStyle = .roundedBezel
        field.controlSize = .large
        field.font = Tokens.font(.body)
        field.textColor = Theme.windowText
        field.backgroundColor = Theme.fieldBackground
    }
}

final class EntryButton: NSButton {
    var isPrimaryAction = false { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize {
        let width = (title as NSString).size(withAttributes: [.font: Tokens.font(.body, weight: .medium)]).width
        return NSSize(width: max(80, ceil(width) + 40), height: 31)
    }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override func draw(_ dirtyRect: NSRect) {
        guard DesignStyle.current != nil else { super.draw(dirtyRect); return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = min(rect.height / 2, DesignStyle.metric("controlRadius", Tokens.Radius.sheet))
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let primary = (isPrimaryAction || keyEquivalent == "\r") && isEnabled
        if primary {
            DesignStyle.drawSelection(in: rect, radius: radius)
        } else {
            Theme.panelBackground.setFill()
            path.fill()
            Theme.frame.setStroke()
            path.stroke()
        }
        if isHighlighted {
            Theme.windowText.withAlphaComponent(0.13).setFill()
            path.fill()
        }
        let textColor = primary && DesignStyle.option("selection", "solid") != "outline" ? Theme.selectionText : Theme.windowText
        let text = NSAttributedString(
            string: title, attributes: [.font: Tokens.font(.body, weight: .medium), .foregroundColor: isEnabled ? textColor : Theme.disabledText])
        text.draw(at: NSPoint(x: bounds.midX - text.size().width / 2, y: bounds.midY - text.size().height / 2))
    }
}

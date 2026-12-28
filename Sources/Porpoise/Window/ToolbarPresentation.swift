import AppKit
import PorpoiseCore
import PorpoiseServices

/// Arrange command groups without changing command dispatch or any pane's model.
struct ToolbarArrangement {
    let groups: [CGRect]
    let title: CGRect
    let search: CGRect
    let condensed: Bool
    let minimal: Bool
    let step: CGFloat

    init(bounds: CGRect, leading: CGFloat, height: CGFloat, gutter: CGFloat) {
        let start = min(bounds.width, leading + 3)
        let end = max(start, bounds.width - 20)
        let width = end - start
        let y = (bounds.height - height) / 2
        let margin = min(22, max(4, gutter * 2.75))
        let minimal = width < 510
        let condensed = width < 770
        let counts: [CGFloat] = minimal ? [3, 1, 1, 1] : [3, 3, 3, 4]
        let spacing: CGFloat = condensed ? 5 : margin
        let control = condensed ? min(32, max(20, (width - 32 - 4 * spacing - 32) / counts.reduce(0, +))) : 36
        let widths = counts.map { $0 * control + 8 }
        let room = max(0, width - widths.reduce(0, +) - 4 * spacing)
        let titleWidth: CGFloat = condensed ? 0 : min(100, max(0, room - 128))
        let searchWidth: CGFloat = condensed ? min(155, room) : min(241, room - titleWidth)
        var x = start
        var frames: [CGRect] = []
        for (i, w) in widths.enumerated() {
            if i == 1 { x += titleWidth }
            frames.append(CGRect(x: x, y: y, width: w, height: height))
            x += w + spacing
        }
        groups = frames
        title = CGRect(x: frames[0].maxX + min(18, spacing), y: y, width: titleWidth, height: height)
        search = CGRect(x: end - searchWidth, y: y, width: searchWidth, height: height)
        self.condensed = condensed; self.minimal = minimal; step = control
    }
}

/// A themed face for the existing button, retaining its keyboard, long-press and VoiceOver behaviour.
final class ToolbarSymbolButton: FlatButton {
    var symbol: String? { didSet { if oldValue != symbol { needsDisplay = true } } }
    var selected = false { didSet { if oldValue != selected { needsDisplay = true } } }
    var searchCaption: String? { didSet { if oldValue != searchCaption { needsDisplay = true } } }
    var shortcut = "" { didSet { if oldValue != shortcut { needsDisplay = true } } }
    private var hovered = false
    override func mouseEntered(with event: NSEvent) { hovered = true; super.mouseEntered(with: event) }
    override func mouseExited(with event: NSEvent) { hovered = false; super.mouseExited(with: event) }

    override func draw(_ dirty: NSRect) {
        guard let symbol else { super.draw(dirty); return }
        let expanded = searchCaption != nil && bounds.width >= 114
        let active = selected || isToggled
        let color = !isEnabled ? Theme.windowTextInactive : active ? Theme.accent : Theme.windowText
        if isEnabled && (active || hovered) {
            let r = bounds.insetBy(dx: 2, dy: 1)
            let radius = min(r.height / 2, DesignStyle.metric("controlRadius", r.height / 2))
            let p = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
            (active ? Theme.paletteColor(.hover) : Theme.buttonHoverBackground).setFill()
            p.fill()
            if active && (Theme.increasedContrast || NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor) {
                Theme.accent.setStroke(); p.stroke()
            }
        }
        let size: CGFloat = expanded ? 14 : 15
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: active ? .semibold : .regular)
            .applying(.init(paletteColors: [color]))
        let key = iconName ?? symbol
        let glyph =
            NSImage(systemSymbolName: DesignStyle.symbol(key, symbol), accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        if let img = glyph?.withSymbolConfiguration(config) {
            let x: CGFloat = expanded ? 19 : bounds.midX
            img.draw(
                in: CGRect(x: x - img.size.width / 2, y: bounds.midY - img.size.height / 2, width: img.size.width, height: img.size.height),
                from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.6, respectFlipped: true, hints: nil)
        }
        guard expanded, let text = searchCaption else { return }
        let font = Theme.font
        let hint = shortcut as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.smallFont, .foregroundColor: Theme.windowTextInactive]
        let sz = hint.size(withAttributes: attrs)
        let showShortcut = !active && !shortcut.isEmpty && bounds.width > sz.width + 105
        let end = bounds.width - 15 - (showShortcut ? sz.width + 8 : 0)
        if showShortcut { hint.draw(at: CGPoint(x: bounds.width - 15 - sz.width, y: bounds.midY - sz.height / 2), withAttributes: attrs) }
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let height = ceil((text as NSString).size(withAttributes: [.font: font]).height)
        (text as NSString).draw(
            in: CGRect(x: 36, y: bounds.midY - height / 2, width: end - 36, height: height),
            withAttributes: [.font: font, .foregroundColor: active ? Theme.windowText : Theme.windowTextInactive, .paragraphStyle: p])
    }
}

/// Reuses the same navigators when a theme moves the path below the tab bar.
final class ToolbarPathBar: NSView {
    weak var owner: ToolbarView?
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); owner?.layoutPathBar() }
}

import AppKit

/// A subdued surface behind an inspector, rename sheet or palette. Keep actual controls and
/// keyboard navigation in AppKit, including when a theme switches while the window is open.
final class CommandDialogSurface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        guard DesignStyle.current != nil else { Theme.windowBackground.setFill(); dirtyRect.fill(); return }
        guard !DesignStyle.opaque, DesignStyle.option("backdrop", "solid") == "gradient" else {
            Theme.panelBackground.setFill(); dirtyRect.fill(); return
        }
        let start = Theme.panelBackground.mixed(with: Theme.viewBackground, 0.32)
        let end = Theme.panelBackground.mixed(with: Theme.windowBackground, 0.18)
        NSGradient(starting: start, ending: end)?.draw(in: bounds, angle: 58)
    }
}

/// A card inside a dialog. For a manually laid-out inspector it can also sit behind the rows.
final class CommandDialogCard: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let radius = DesignStyle.metric("paneRadius", Tokens.Radius.card)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        Theme.viewBackground.setFill(); path.fill()
        (Theme.increasedContrast ? Theme.windowTextInactive : Theme.frame).setStroke()
        path.lineWidth = Theme.increasedContrast ? 1 : DesignStyle.metric("borderWidth", 1)
        if path.lineWidth > 0 { path.stroke() }
    }
}

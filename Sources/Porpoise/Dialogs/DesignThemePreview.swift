import AppKit
import PorpoiseServices

extension ThemePreviewButton {
    /// Each half of Match macOS is the same miniature rendered under a different drawing appearance.
    /// Previews never change a preference, alter the app's appearance, or load a real folder.
    func drawAppearance(_ choice: AppearanceChoice) {
        let preview = CGRect(x: 4, y: 4, width: bounds.width - 8, height: 83)
        guard preview.width > 0 else { return }
        let outline = NSBezierPath(roundedRect: preview, xRadius: Tokens.Radius.card, yRadius: Tokens.Radius.card)
        NSGraphicsContext.saveGraphicsState()
        if !isFlipped {
            let flip = NSAffineTransform()
            flip.translateX(by: 0, yBy: bounds.height)
            flip.scaleX(by: 1, yBy: -1)
            flip.concat()
        }
        for dark in [false, true] where choice == .system || dark == (choice == .dark) {
            NSGraphicsContext.saveGraphicsState()
            outline.addClip()
            if choice == .system {
                NSRect(x: dark ? preview.midX : preview.minX, y: preview.minY, width: preview.width / 2, height: preview.height).clip()
            }
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { drawMiniature(preview) }
            NSGraphicsContext.restoreGraphicsState()
        }
        if state == .on {
            Theme.accent.setStroke()
            let frame = NSBezierPath(roundedRect: preview.insetBy(dx: -3, dy: -3), xRadius: Tokens.Radius.card, yRadius: Tokens.Radius.card)
            frame.lineWidth = Theme.increasedContrast ? 2 : 1.5
            frame.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        let caption = NSAttributedString(
            string: title,
            attributes: [
                .font: Tokens.font(.callout, weight: state == .on ? .semibold : .regular),
                .foregroundColor: state == .on ? Theme.accent : Theme.windowText,
            ])
        caption.draw(at: NSPoint(x: bounds.midX - caption.size().width / 2, y: isFlipped ? bounds.height - 22 : 6))
    }

    /// Miniature measurements are in the reference card's 221 by 83 coordinate space.
    private func drawMiniature(_ area: CGRect) {
        let transform = NSAffineTransform()
        transform.translateX(by: area.minX, yBy: area.minY)
        transform.scaleX(by: area.width / 221, yBy: area.height / 83)
        transform.concat()
        func shape(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        let active = DesignStyle.current
        let radius = DesignStyle.metric("paneRadius", 0) * 0.4
        let gap = DesignStyle.metric("gutter", 8) * 0.75
        let sidebar = NSRect(x: gap, y: gap, width: 59 - gap, height: 83 - gap * 2)
        DesignStyle.drawBackdrop(in: NSRect(x: 0, y: 0, width: 221, height: 83))
        if active != nil {
            DesignStyle.drawFrost(in: sidebar, radius: DesignStyle.metric("sidebarRadius", 0) * 0.26)
        } else {
            shape(sidebar, Theme.sidebarBackground, radius)
        }
        let selection = NSRect(x: sidebar.minX + 5, y: max(20, gap + 2), width: sidebar.width - 10, height: 9)
        DesignStyle.drawSelection(in: selection, radius: DesignStyle.metric("sidebarSelectionRadius", 0) * 0.29)
        let ink = Theme.windowTextInactive.withAlphaComponent(Theme.increasedContrast ? 0.8 : 0.43)
        let controlRadius = DesignStyle.metric("controlRadius", 0) / 3
        for rect in [NSRect(x: 65, y: 6, width: 102, height: 12), NSRect(x: 173, y: 6, width: 42, height: 12)] {
            if active != nil && DesignStyle.option("controls", "flat") == "frost" {
                DesignStyle.drawFrost(in: rect, radius: controlRadius)
            } else {
                shape(rect, Theme.viewBackground, controlRadius)
            }
        }
        shape(NSRect(x: 65, y: 23, width: 150, height: 54), Theme.viewBackground, radius)
        for i in 0..<3 {
            let y = CGFloat(30 + i * 16)
            shape(NSRect(x: sidebar.minX + 7, y: CGFloat(34 + i * 10), width: sidebar.width - 15, height: 3), ink, Tokens.Radius.xsmall)
            shape(NSRect(x: 75, y: y - 1, width: 6, height: 4), Theme.folderTint, Tokens.Radius.xsmall)
            shape(NSRect(x: 75, y: y + 1, width: 14, height: 9), Theme.folderTint, Tokens.Radius.xsmall)
            shape(NSRect(x: 96, y: y + 3, width: i == 1 ? 68 : 50, height: 4), ink, Tokens.Radius.xsmall)
        }
    }
}

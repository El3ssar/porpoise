import AppKit
import PorpoiseCore
import PorpoiseServices

/// AppKit adapter. Layout consumes bounded measurements and presentation choices, never a theme name.
enum DesignStyle {
    static var current: DesignTheme? { Settings.shared.presentationPreferences.designTheme }
    static func metric(_ key: String, _ fallback: CGFloat) -> CGFloat { current?.metric(key) ?? fallback }
    static func option(_ key: String, _ fallback: String) -> String { current?.options[key] ?? fallback }
    static func symbol(_ semantic: String, _ fallback: String) -> String {
        guard let candidate = current?.symbols[semantic], NSImage(systemSymbolName: candidate, accessibilityDescription: nil) != nil else {
            return fallback
        }
        return candidate
    }
    static var variant: DesignTheme.Variant? {
        guard let theme = current else { return nil }
        return NSAppearance.currentDrawing().isDark ? theme.dark : theme.light
    }
    static func color(_ value: ThemeColor) -> NSColor { NSColor(rgb: value.red, value.green, value.blue) }
    static func font(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let design: NSFontDescriptor.SystemDesign
        switch option("font", "system") {
        case "serif": design = .serif
        case "rounded": design = .rounded
        case "monospaced": design = .monospaced
        default: return .systemFont(ofSize: size, weight: weight)
        }
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }
    @MainActor static var opaque: Bool { TintedMaterialView.reducesTransparency() || Theme.increasedContrast }
    @MainActor static func drawBackdrop(in rect: CGRect) {
        guard let v = variant, !opaque, option("backdrop", "solid") == "gradient",
            let stops = v.gradients["window"], let gradient = NSGradient(colors: stops.map(color)),
            let context = NSGraphicsContext.current?.cgContext
        else {
            Theme.windowBackground.setFill(); rect.fill(); return
        }
        gradient.draw(in: NSBezierPath(rect: rect), angle: metric("backdropAngle", 90))
        for light in v.lights {
            let center = CGPoint(x: rect.minX + light.x * rect.width, y: rect.minY + light.y * rect.height)
            let tint = color(light.color)
            let colors = [tint.withAlphaComponent(light.alpha).cgColor, tint.withAlphaComponent(0).cgColor]
            guard let ramp = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) else {
                continue
            }
            context.drawRadialGradient(
                ramp, startCenter: center, startRadius: 0, endCenter: center, endRadius: light.radius * min(rect.width, rect.height), options: [])
        }
    }

    @MainActor static func drawFrost(in rect: CGRect, radius: CGFloat) {
        guard rect.width > 1, rect.height > 1, let v = variant else { return }
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let flat = opaque || option("material", "opaque") == "opaque"
        let tint = v.colors["frost"].map(color) ?? Theme.panelBackground
        if flat {
            Theme.panelBackground.setFill(); shape.fill()
            Theme.windowTextInactive.setStroke()
        } else {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowOffset = CGSize(width: 0, height: -metric("shadowOffset", 0))
            shadow.shadowBlurRadius = metric("shadowBlur", 0) * 2
            shadow.shadowColor = v.colors["shadow"].map(color)?.withAlphaComponent(v.opacity["shadow"] ?? 0)
            shadow.set()
            NSGradient(starting: tint.withAlphaComponent(v.opacity["top"] ?? 1), ending: tint.withAlphaComponent(v.opacity["bottom"] ?? 1))?.draw(
                in: shape, angle: 90)
            NSGraphicsContext.restoreGraphicsState()
            tint.withAlphaComponent(v.opacity["border"] ?? 0).setStroke()
        }
        shape.lineWidth = max(Theme.increasedContrast ? 1 : 0, metric("borderWidth", 0))
        if shape.lineWidth > 0 { shape.stroke() }
    }

    /// Drawing multiple selected rows uses the same immutable ramp. Compare the stops
    /// so a live edit, including an edit with the same theme name, is immediately visible.
    @MainActor private static var selectedRamp: (colors: [ThemeColor], gradient: NSGradient)?
    @MainActor private static func selectionRamp() -> NSGradient? {
        guard let colors = variant?.gradients["selection"] else { return nil }
        if let cached = selectedRamp, cached.colors == colors { return cached.gradient }
        guard let ramp = NSGradient(colors: colors.map(color)) else { return nil }
        selectedRamp = (colors, ramp)
        return ramp
    }

    @MainActor static func drawSelection(in rect: CGRect, radius: CGFloat) {
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        switch option("selection", "solid") {
        case "outline":
            Theme.accent.setStroke(); shape.lineWidth = 2; shape.stroke()
        case "gradient" where !Theme.increasedContrast:
            if let ramp = selectionRamp() {
                ramp.draw(in: shape, angle: metric("selectionAngle", 90))
            } else {
                Theme.selection.setFill(); shape.fill()
            }
        default: Theme.selection.setFill(); shape.fill()
        }
    }

    @MainActor static func stylePane(_ view: NSView) {
        view.wantsLayer = true
        Theme.whenChanged(view) { [weak view] in
            guard let view else { return }
            view.layer?.cornerRadius = metric("paneRadius", 0)
            view.layer?.cornerCurve = .continuous
            view.layer?.masksToBounds = current != nil
            view.needsLayout = true
        }
    }
}

/// Only the decoration is filtered. Text, controls and hit targets remain separate.
final class DesignSurface: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirty: NSRect) {
        DesignStyle.drawFrost(in: bounds, radius: DesignStyle.metric("sidebarRadius", 0))
    }

    func apply(to effect: TintedMaterialView) {
        let material = DesignStyle.option("material", "sidebar")
        let custom = DesignStyle.current != nil
        let system = material == "header" || material == "sidebar"
        let radius = DesignStyle.metric("sidebarRadius", 0)
        effect.material = material == "header" ? .headerView : .sidebar
        effect.isHidden = custom && (!system || DesignStyle.opaque)
        effect.layer?.cornerRadius = radius
        effect.layer?.masksToBounds = custom
        effect.layer?.cornerCurve = .continuous
        isHidden = !custom || (system && !DesignStyle.opaque)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = radius
        let blur = DesignStyle.metric("blur", 0)
        if !isHidden, blur > 0, !DesignStyle.opaque, material == "frost", let filter = CIFilter(name: "CIGaussianBlur") {
            filter.setValue(blur, forKey: kCIInputRadiusKey)
            layer?.backgroundFilters = [filter]
        } else {
            layer?.backgroundFilters = nil
        }
        needsDisplay = true
    }
}

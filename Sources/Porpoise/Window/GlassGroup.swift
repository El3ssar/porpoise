import AppKit
import PorpoiseCore
import PorpoiseServices

/// A capsule of toolbar controls: Liquid Glass on macOS 26+, a frosted material before that.
final class GlassGroup: NSView {
    let content = NSView()
    private var glass: NSView?
    private let ring = Ring()
    /// The accent outline that marks this capsule as the current one: the active pane's location in a split.
    var showsCurrent = false { didSet { ring.isHidden = !showsCurrent } }
    /// The corner radius asked for; nil: a capsule (half the height), whatever height it is given.
    private let fixedRadius: CGFloat?

    init(cornerRadius: CGFloat? = nil) {
        fixedRadius = cornerRadius
        super.init(frame: .zero)
        if #available(macOS 26.0, *) {
            let g = NSGlassEffectView()

            // Resolved again on every change of look or palette (a layer-backed tint keeps the colour it was given).
            Theme.whenChanged(self) { [weak g] in g?.tintColor = Theme.windowBackground.usingColorSpace(.sRGB)?.withAlphaComponent(0.35) }
            glass = g
            addSubview(g)
        } else {
            let v = NSVisualEffectView()
            v.material = .headerView
            v.blendingMode = .withinWindow
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true

            glass = v
            addSubview(v)
        }
        addSubview(content)
        Theme.whenChanged(self) { [weak self] in
            guard let self else { return }
            if let glass {
                // A native material can keep sampling the backdrop in a layer-backed host.
                // Keep one compositor in the hierarchy when the theme supplies its own fill.
                if DesignStyle.option("controls", "native") == "native" {
                    if glass.superview == nil { addSubview(glass, positioned: .below, relativeTo: content) }
                } else {
                    glass.removeFromSuperview()
                }
            }
            needsDisplay = true
            needsLayout = true
        }
        ring.wantsLayer = true
        ring.isHidden = true
        ring.layer?.borderWidth = Ring.width
        ring.layer?.cornerCurve = .continuous
        addSubview(ring)
        Theme.whenChanged(ring) { [weak ring] in ring?.layer?.borderColor = Theme.accent.cgColor }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    private var radius: CGFloat { min(bounds.height / 2, fixedRadius ?? DesignStyle.metric("controlRadius", bounds.height / 2)) }
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) {
        switch DesignStyle.option("controls", "native") {
        case "frost": DesignStyle.drawFrost(in: bounds, radius: radius)
        case "flat":
            Theme.panelBackground.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        default: break
        }
    }

    override func layout() {
        super.layout()
        glass?.frame = bounds
        content.frame = bounds
        ring.frame = bounds
        ring.layer?.cornerRadius = radius
        if #available(macOS 26.0, *), let g = glass as? NSGlassEffectView {
            g.cornerRadius = radius
        } else {
            glass?.layer?.cornerRadius = radius
        }
    }

    /// Drawn over the glass; clicks go through to what it surrounds.
    private final class Ring: NSView {
        /// As the location field's own ring while it's edited: a mark, lighter than the keyboard focus ring.
        static let width: CGFloat = 1.5
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

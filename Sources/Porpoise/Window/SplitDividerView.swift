import AppKit

/// Geometry shared by layout, dragging, VoiceOver and the split flight's destination.
/// A wider divider reserves its own space. The classic hairline keeps its historical
/// whole-window proportions so saved workspaces reopen at exactly the same coordinate.
struct SplitLayout {
    static let minPaneWidth: CGFloat = 160
    enum Directions { case both, left, right }

    let width: CGFloat
    let gap: CGFloat
    init(width: CGFloat, gap: CGFloat) {
        self.width = max(0, width)
        self.gap = min(self.width, max(1, gap.rounded()))
    }

    private var span: CGFloat { gap <= 1 ? width : width - gap }
    var range: ClosedRange<CGFloat>? {
        let lo = Self.minPaneWidth, hi = width - Self.minPaneWidth - gap
        return lo <= hi ? lo...hi : nil
    }

    func clamped(_ x: CGFloat) -> CGFloat {
        guard let range else { return min(width - gap, ((width - gap) / 2).rounded()) }
        return min(max(x.rounded(), range.lowerBound), range.upperBound)
    }

    func lineX(fraction: CGFloat) -> CGFloat { clamped(span * fraction) }
    func share(atX x: CGFloat) -> CGFloat {
        guard span > 0, range != nil else { return 0.5 }
        return clamped(x) / span
    }

    /// Let the gap collapse at the edge as a pane disappears, without changing the
    /// persisted fraction or leaving a sliver of empty space after the last frame.
    func placement(fraction: CGFloat, sliding: Bool) -> (x: CGFloat, gap: CGFloat) {
        guard sliding else { return (lineX(fraction: fraction), gap) }
        let distance = min(fraction, 1 - fraction)
        let threshold = min(0.5, Self.minPaneWidth / max(1, span))
        let visibleGap = (gap * min(1, max(0, distance) / threshold)).rounded()
        let x = min(width - visibleGap, max(0, ((gap <= 1 ? width : width - visibleGap) * fraction).rounded()))
        return (x, visibleGap)
    }

    func directions(atX x: CGFloat) -> Directions {
        guard let r = range, r.lowerBound < r.upperBound else { return .both }
        if x <= r.lowerBound { return .right }
        if x >= r.upperBound { return .left }
        return .both
    }
}

/// The line between the two panes, drawn like a thin NSSplitView divider (the window's hairline) with a wider
/// invisible grab area. Drag moves it, double-click resets it (Dolphin's splitter handle); the cursor shows which ways
/// it can go, as Finder's does. The line is a layer: moving the divider draws nothing.
final class SplitDividerView: NSView {
    static let lineWidth: CGFloat = 1
    /// Grab area on each side of the line (still clear of the overlay scroller's knob).
    static let grabMargin: CGFloat = 3
    static let width = lineWidth + 2 * grabMargin

    private var inset = SplitDividerView.grabMargin
    private var increasedContrast = false

    /// A wide gap is itself the drag target. Narrow gaps keep at least seven points
    /// of hit area without taking any more space from either pane's scroll bar.
    func place(at x: CGFloat, gap: CGFloat, height: CGFloat) {
        let hitWidth = max(Self.width, gap)
        inset = (hitWidth - gap) / 2
        frame = CGRect(x: x - inset, y: 0, width: hitWidth, height: height)
        line.isHidden = gap != Self.lineWidth && !increasedContrast
        updateLine()
    }

    /// Drag: where the line should go, in window coordinates.
    var onDrag: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?
    /// VoiceOver's increment (`right`) and decrement.
    var onStep: ((_ right: Bool) -> Void)?
    /// The left pane's share of the width, for VoiceOver.
    var share: () -> CGFloat = { 0.5 }
    /// Which ways the line can still be dragged (the tab sets it as the line moves).
    var directions = SplitLayout.Directions.both {
        didSet { if directions != oldValue { refreshCursor() } }
    }

    private let line = CALayer()
    /// Pointer offset from the line when the drag started, so the line doesn't jump under the pointer.
    private var grabOffset: CGFloat = 0
    private(set) var isDragging = false
    /// The press was a double-click: what follows until the release is not a drag.
    private var ignoresDrag = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        line.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(line)
        Theme.whenChanged(self) { [weak self] in
            self?.line.backgroundColor = Theme.hairline.cgColor
            self?.increasedContrast = Theme.increasedContrast
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Split view divider")
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The line's color as shown (tests read it).
    var lineColor: CGColor? { line.backgroundColor }

    override var mouseDownCanMoveWindow: Bool { false }
    /// A background window's divider drags at once, like NSSplitView's.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        updateLine()
    }

    private func updateLine() {
        line.frame = CGRect(x: floor((bounds.width - Self.lineWidth) / 2), y: 0, width: Self.lineWidth, height: bounds.height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLine()
    }

    // MARK: Cursor

    var cursor: NSCursor {
        switch directions {
        case .both: return .columnResize(directions: .all)
        case .left: return .columnResize(directions: .left)
        case .right: return .columnResize(directions: .right)
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    /// While dragging, the cursor is held (the pointer leaves the line past a limit); else the cursor rect changes.
    private func refreshCursor() {
        if isDragging { cursor.set() } else { window?.invalidateCursorRects(for: self) }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        ignoresDrag = event.clickCount >= 2
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        grabOffset = convert(event.locationInWindow, from: nil).x - inset
    }

    override func mouseDragged(with event: NSEvent) {
        guard !ignoresDrag else { return }
        isDragging = true
        onDrag?(event.locationInWindow.x - grabOffset)
        cursor.set()
    }

    override func mouseUp(with event: NSEvent) {
        ignoresDrag = false
        guard isDragging else { return }
        isDragging = false
        window?.invalidateCursorRects(for: self)
    }

    /// The line is no scroll view: scrolling on it scrolls the pane on the pointer's side.
    override func scrollWheel(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let beside = convert(CGPoint(x: p.x < bounds.midX ? -1 : bounds.width + 1, y: p.y), to: nil)
        // The window's frame view has no superview: it hit-tests in window coordinates.
        if let target = window?.contentView?.superview?.hitTest(beside), target !== self {
            target.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    // MARK: Accessibility

    override func accessibilityValue() -> Any? { NSNumber(value: Double(share())) }
    override func accessibilityPerformIncrement() -> Bool { onStep?(true); return onStep != nil }
    override func accessibilityPerformDecrement() -> Bool { onStep?(false); return onStep != nil }
}

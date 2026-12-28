import AppKit
import PorpoiseCore
import PorpoiseServices

/// Dolphin's status bar. Full width (default here): a thin translucent strip with folder/selection info on the left,
/// the icon-size slider and a disk-space bar on the right. Small mode: Dolphin's floating box in the view's corner.
final class StatusBarView: NSView {
    var gitText = "" { didSet { if gitText != oldValue { update() } } }
    var text = "" { didSet { if text != oldValue { update() } } }
    /// A message shown for a moment instead of `text` (see `showMessage`).
    var temporaryText: String? { didSet { if temporaryText != oldValue { update() } } }
    var progress: Double? { didSet { if (progress == nil) != (oldValue == nil) { updateSpinner() }; update() } }
    var freeSpaceText = "" { didSet { if freeSpaceText != oldValue { needsLayout = true; canvas.needsDisplay = true } } }
    var usedFraction: Double = 0 { didSet { if usedFraction != oldValue { canvas.needsDisplay = true } } }
    /// Continuous zoom level (0…16) shown by the slider.
    var zoomLevel: Double = 4 {
        didSet {
            if abs(slider.doubleValue - zoomLevel) > 0.001 || describedSize != Self.points(at: zoomLevel) {
                slider.doubleValue = zoomLevel
            }
            describeZoom()
        }
    }
    private var describedSize: Int?
    var onZoom: ((Double) -> Void)?
    var onZoomCommit: (() -> Void)?
    var onDiskClick: (() -> Void)?
    var mode: StatusBarMode = .fullWidth { didSet { update(); updateChrome() } }
    /// The zoom slider and the free-space bar. Split view keeps them on the active pane's bar only (one window's
    /// worth, as ForkLift and QSpace show): the other pane's bar keeps just its folder and selection text.
    var allowsZoom = true { didSet { if allowsZoom != oldValue { updateChrome() } } }
    var showsControls = true { didSet { if showsControls != oldValue { updateChrome() } } }

    private let material = TintedMaterialView(material: .titlebar, alpha: 0.82, blending: .withinWindow)
    private let hairline = NSView()
    private let slider = NSSlider(value: 4, minValue: 0, maxValue: 16, target: nil, action: nil)
    private let small = ZoomGlyph(large: false)
    private let large = ZoomGlyph(large: true)
    private let storage = StatusBarButton(label: "Open Storage")
    private let spinner = NSProgressIndicator()
    /// Text and the disk bar are drawn here, above the material.
    private let canvas = StatusCanvas()
    private var tempTimer: Timer?
    /// Free-space text plus bar (clickable); `.zero` when hidden.
    private var diskRect: CGRect = .zero

    static var height: CGFloat { DesignStyle.metric("statusHeight", 28) }
    /// The theme supplies the initial value. An explicit user choice always wins.
    static var zoomPreference: Bool {
        if Settings.store.object(forKey: "zoomSlider2") != nil { return Settings.shared.showZoomSlider }
        return DesignStyle.option("status", "standard") != "minimal"
    }
    private var minimal: Bool { mode == .fullWidth && DesignStyle.option("status", "standard") == "minimal" }
    private var contentInset: CGFloat { minimal ? 19 : 12 }
    private static let diskBarWidth: CGFloat = 72
    private static let sliderWidth: CGFloat = 96
    private static let messageDuration: TimeInterval = 2.5
    private static let diskFont = Tokens.font(.footnote, digits: true)
    /// The message, in both the full and the small bar (window chrome: macOS's size, not Settings' font size).
    private static let messageFont = Tokens.font(.callout)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        hairline.wantsLayer = true
        Theme.whenChanged(hairline) { [weak hairline] in hairline?.layer?.backgroundColor = Theme.hairline.cgColor }
        slider.controlSize = .mini
        slider.setAccessibilityLabel("Icon Size")
        describeZoom()
        small.toolTip = "Smaller Icons"
        large.toolTip = "Larger Icons"
        storage.toolTip = "Open Storage"
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderMoved)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        small.onClick = { [weak self] in self?.stepZoom(-1) }
        large.onClick = { [weak self] in self?.stepZoom(1) }
        storage.onClick = { [weak self] in self?.onDiskClick?() }
        storage.isHidden = true
        canvas.owner = self
        // Clicks on the bar reach it (disk bar → Storage settings) rather than dragging the window.
        material.movesWindow = false
        for v in [material, canvas, hairline, spinner, small, slider, large, storage] as [NSView] { addSubview(v) }
        setAccessibilityRole(.staticText)
        Theme.whenChanged(self) { [weak self] in self?.updateChrome() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateChrome() {
        let full = mode == .fullWidth
        material.isHidden = !full || minimal
        hairline.isHidden = !full
        wantsSlider = full && Self.zoomPreference && showsControls && allowsZoom
        needsLayout = true
    }

    /// The zoom slider is on (full-width mode and the setting); layout shows it when there is room.
    private var wantsSlider = false
    /// Room the folder/selection text keeps before the slider and then the disk bar give way in a narrow view.
    private static let minTextWidth: CGFloat = 110
    /// Small glyph, slider and large glyph.
    private static let sliderGroupWidth: CGFloat = 18 + sliderWidth + 4 + 16

    private func updateSpinner() {
        if progress != nil { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private static func points(at level: Double) -> Int {
        Int(ZoomLevels.size(forContinuousLevel: level).rounded())
    }

    private func describeZoom() {
        let size = Self.points(at: slider.doubleValue)
        guard describedSize != size else { return }
        describedSize = size
        slider.toolTip = "Icon size: \(size) pt"
        slider.setAccessibilityValueDescription("\(size) points")
    }

    @objc private func sliderMoved() {
        describeZoom()
        onZoom?(slider.doubleValue)
        if let e = NSApp.currentEvent, e.type == .leftMouseUp { onZoomCommit?() }
    }

    private func stepZoom(_ d: Int) {
        let s = ZoomLevels.step(from: ZoomLevels.size(forContinuousLevel: slider.doubleValue), by: d)
        slider.doubleValue = ZoomLevels.continuousLevel(for: s)
        describeZoom()
        onZoom?(slider.doubleValue)
        onZoomCommit?()
    }

    func showMessage(_ s: String, duration: TimeInterval = messageDuration) {
        temporaryText = s
        tempTimer?.invalidate()
        tempTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in self?.temporaryText = nil }
    }

    var displayText: String {
        if let temporaryText { return temporaryText }
        return gitText.isEmpty ? text : gitText + (text.isEmpty ? "" : " · " + text)
    }

    private var textAttrs: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byClipping
        return [
            .font: Self.messageFont,
            .foregroundColor: minimal && !Theme.increasedContrast
                ? Theme.viewTextInactive : Theme.windowText.withAlphaComponent(Theme.increasedContrast ? 1 : 0.88), .paragraphStyle: p,
        ]
    }

    /// Width the floating small bar needs.
    var smallWidth: CGFloat {
        let w = (displayText as NSString).size(withAttributes: [.font: Self.messageFont]).width + 18
        return progress != nil ? max(w + Self.spinnerInset - Self.smallInset, 180) : w
    }

    private static let smallInset: CGFloat = 8
    private static let spinnerInset: CGFloat = 32

    var smallMessageRect: CGRect {
        let start = progress == nil ? Self.smallInset : Self.spinnerInset
        return CGRect(x: start, y: 0, width: max(0, bounds.width - start - Self.smallInset), height: bounds.height)
    }

    private func update() {
        setAccessibilityValue(displayText)
        toolTip = displayText.isEmpty ? nil : displayText
        superview?.needsLayout = true
        needsDisplay = true
        canvas.needsDisplay = true
    }

    override func layout() {
        super.layout()
        material.frame = bounds
        canvas.frame = bounds
        canvas.needsDisplay = true
        let inset: CGFloat = minimal ? 10 : 0
        hairline.frame = CGRect(x: inset, y: 0, width: max(0, bounds.width - 2 * inset), height: minimal && !Theme.increasedContrast ? 0.7 : 1)
        let cy = bounds.height / 2
        spinner.frame = CGRect(x: 10, y: cy - 8, width: 16, height: 16)
        // Right side: [disk text + bar] [gap] [small glyph · slider · large glyph]. In a narrow view the disk bar,
        // then the slider, give way so the text stays readable and nothing is pushed out of the bar.
        var right = bounds.width - contentInset
        let oldDiskRect = diskRect
        defer { if diskRect != oldDiskRect { window?.invalidateCursorRects(for: self) } }
        let textMin = contentInset + Self.minTextWidth + 16
        let sliderW = wantsSlider ? Self.sliderGroupWidth : 0
        let diskW =
            mode != .fullWidth || freeSpaceText.isEmpty || !showsControls
            ? 0
            : (freeSpaceText as NSString).size(withAttributes: [.font: Self.diskFont]).width + (minimal ? 0 : 8 + Self.diskBarWidth) + 18
        let showsDisk = diskW > 0 && textMin + sliderW + diskW <= right
        let showsSlider = wantsSlider && textMin + sliderW <= right
        slider.isHidden = !showsSlider
        small.isHidden = !showsSlider
        large.isHidden = !showsSlider
        if showsDisk {
            let w = diskW - 18
            diskRect = CGRect(x: right - w, y: 0, width: w, height: bounds.height)
            right = diskRect.minX - 18
        } else {
            diskRect = .zero
        }
        storage.isHidden = !showsDisk
        if showsDisk {
            storage.frame = diskRect.insetBy(dx: 0, dy: 3)
            storage.setAccessibilityValue(freeSpaceText)
        }
        if showsSlider {
            large.frame = CGRect(x: right - 16, y: cy - 8, width: 16, height: 16)
            slider.frame = CGRect(x: large.frame.minX - 4 - Self.sliderWidth, y: cy - 8, width: Self.sliderWidth, height: 16)
            small.frame = CGRect(x: slider.frame.minX - 18, y: cy - 8, width: 16, height: 16)
        }
    }

    private var leftContentEnd: CGFloat {
        if !slider.isHidden { return small.frame.minX - 16 }
        if diskRect != .zero { return diskRect.minX - 16 }
        return bounds.width - contentInset
    }

    override func draw(_ dirty: NSRect) {
        if minimal { Theme.viewBackground.setFill(); bounds.intersection(dirty).fill() }
    }

    fileprivate func drawContent() {
        let r = bounds
        if mode == .small {
            if displayText.isEmpty && progress == nil { return }
            // Dolphin's small status bar: a box flush with the view's bottom-left corner.
            let box = CGRect(x: -6, y: 0.5, width: r.width + 5.5, height: r.height + 6)
            let p = NSBezierPath(roundedRect: box, xRadius: Theme.frameRadius, yRadius: Theme.frameRadius)
            Theme.windowBackground.setFill(); p.fill()
            Theme.frame.setStroke(); p.lineWidth = 1; p.stroke()
            let area = smallMessageRect
            guard area.width > 0 else { return }
            let message = fittedMessage(width: area.width, font: Self.messageFont)
            let s = (message as NSString).size(withAttributes: [.font: Self.messageFont])
            (message as NSString).draw(
                in: CGRect(x: area.minX, y: (r.height - s.height) / 2, width: area.width, height: s.height + 2),
                withAttributes: [.font: Self.messageFont, .foregroundColor: Theme.windowText])
            return
        }
        let attrs = textAttrs
        let tx: CGFloat = progress != nil ? Self.spinnerInset : contentInset
        let message = fittedMessage(width: max(0, leftContentEnd - tx), font: Self.messageFont)
        let s = (message as NSString).size(withAttributes: attrs)
        (message as NSString).draw(
            in: CGRect(x: tx, y: (r.height - s.height) / 2, width: max(0, leftContentEnd - tx), height: s.height + 2),
            withAttributes: attrs)
        if diskRect != .zero { drawDisk() }
    }

    private func fittedMessage(width: CGFloat, font: NSFont) -> String {
        return FileFormat.fittingStatusMessage(displayText) {
            ($0 as NSString).size(withAttributes: [.font: font]).width <= width
        }
    }

    /// "786 GiB free" + a capacity bar showing used space.
    private func drawDisk() {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.diskFont,
            .foregroundColor: minimal && !Theme.increasedContrast
                ? Theme.viewTextInactive : Theme.windowText.withAlphaComponent(Theme.increasedContrast ? 1 : 0.72),
        ]
        let ts = (freeSpaceText as NSString).size(withAttributes: attrs)
        let cy = bounds.height / 2
        (freeSpaceText as NSString).draw(at: CGPoint(x: diskRect.minX, y: cy - ts.height / 2), withAttributes: attrs)
        guard !minimal else { return }
        let bar = CGRect(x: diskRect.maxX - Self.diskBarWidth, y: cy - 3, width: Self.diskBarWidth, height: 6)
        CapacityBar.draw(fraction: usedFraction, in: bar, look: .raised)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        if diskRect != .zero { addCursorRect(diskRect, cursor: .pointingHand) }
    }
}

/// Drawing surface of the status bar (sits above its material).
final class StatusCanvas: NSView {
    weak var owner: StatusBarView?
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) { owner?.drawContent() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

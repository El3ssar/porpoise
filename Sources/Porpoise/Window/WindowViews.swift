import AppKit
import PorpoiseCore
import PorpoiseServices

/// Panel split view with a thin, Breeze-colored divider.
final class ThinSplitView: NSSplitView {
    var separatesPanels = false
    var dividerColorOverride: NSColor?
    override var dividerColor: NSColor { separatesPanels && DesignStyle.current != nil ? .clear : (dividerColorOverride ?? Theme.frame) }
    override var dividerThickness: CGFloat { separatesPanels ? DesignStyle.metric("gutter", 1) : 1 }
}

final class DolphinWindow: NSWindow {
    #if PORPOISE_TEST_HOOKS
    var simulatesKeyWindow = false
    override var isKeyWindow: Bool { simulatesKeyWindow || super.isKeyWindow }
    #endif
    /// Traffic-light placement of a macOS 26 window with a unified toolbar.
    private static let trafficLightsLeft: CGFloat = 16
    private static let trafficLightsSpacing: CGFloat = 20

    /// Keeps the traffic lights vertically centered in our taller, unified toolbar.
    func positionTrafficLights() {
        guard !styleMask.contains(.fullScreen),
            let close = standardWindowButton(.closeButton),
            let container = close.superview?.superview
        else { return }
        let h = Theme.toolbarHeight
        var f = container.frame
        f.size.height = h
        f.origin.y = frame.height - h
        container.frame = f
        for (i, t) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let b = standardWindowButton(t) else { continue }
            b.setFrameOrigin(NSPoint(x: Self.trafficLightsLeft + CGFloat(i) * Self.trafficLightsSpacing, y: (h - b.frame.height) / 2))
        }
    }

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        positionTrafficLights()
    }

    // MARK: Tab order

    /// Tab and ⇧Tab follow the window's defined order (`MainWindowController.keyLoop`): AppKit's own loop covers the
    /// content view only, not the title bar, and doesn't follow panels as they come and go.
    override func selectNextKeyView(_ sender: Any?) {
        if !selectKeyView(backwards: false) { super.selectNextKeyView(sender) }
    }

    override func selectPreviousKeyView(_ sender: Any?) {
        if !selectKeyView(backwards: true) { super.selectPreviousKeyView(sender) }
    }

    /// False when the focus is somewhere the defined order doesn't cover (AppKit's own order then applies).
    private func selectKeyView(backwards: Bool) -> Bool {
        guard let wc = windowController as? MainWindowController, let next = wc.keyLoopStop(after: firstResponder, backwards: backwards)
        else { return false }
        return makeFirstResponder(next)
    }

    /// Tab and ⇧Tab move along the defined order from any view that doesn't take Tab itself (the file list, Places and
    /// the custom controls pass it on, and AppKit then went nowhere). Text fields and the terminal keep their Tab.
    /// Esc in the terminal at its prompt goes back to the list (the terminal view takes every key itself). A menu item's
    /// key without ⌘ or ⌃ runs that item (`performMenuKey`).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let wc = windowController as? MainWindowController {
            if wc.leaveTerminalOnEscape(event) || wc.performMenuKey(event) { return }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 48, mods.isEmpty || mods == [.shift], !(firstResponder is NSText),
                firstResponder !== wc.terminal.terminalView, selectKeyView(backwards: mods == [.shift])
            {
                return
            }
        }
        super.sendEvent(event)
    }
}

/// Tab bar (when shown) on top of the current tab's views.
final class CenterColumnView: NSView {
    weak var tabBar: TabBarView?
    weak var pathBar: NSView?
    weak var host: NSView?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        var y: CGFloat = 0
        if let t = tabBar, !t.isHidden {
            t.frame = CGRect(x: 0, y: 0, width: bounds.width, height: TabBarView.height)
            y = TabBarView.height
        }
        if let pathBar {
            let height = DesignStyle.option("navigation", "inline") == "separate" ? DesignStyle.metric("pathHeight", 51) : 0
            pathBar.isHidden = height == 0
            pathBar.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
        guard let host else { return }
        host.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
        host.subviews.forEach { $0.frame = host.bounds }
    }
}

/// Right-hand column next to the full-height sidebar: room for the toolbar (in the title bar) on top,
/// then the views, inspector and terminal.
final class MainColumnView: NSView {
    weak var content: NSView?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let th = Theme.toolbarHeight
        let gap = DesignStyle.metric("gutter", 0)
        let start = (superview as? NSSplitView)?.arrangedSubviews.first === self ? gap : 0
        content?.frame = CGRect(
            x: start, y: th, width: max(0, bounds.width - start - DesignStyle.metric("windowInset", 0)),
            height: max(0, bounds.height - th - DesignStyle.metric("windowInset", 0)))
    }
}

/// The root view: toolbar, tab bar, panels and tab content (flipped, laid out manually).
final class RootView: NSView {
    weak var controller: MainWindowController?
    let sheetShade = SheetShade()
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        controller?.layoutRoot()
    }
    override func draw(_ dirty: NSRect) {
        DesignStyle.drawBackdrop(in: bounds)
    }
}

/// The sheet retains the native keyboard loop, hit testing and animation. Only the parent is shaded.
final class SheetShade: NSView {
    enum Role: String { case scrim, panelScrim, previewScrim }
    var role: Role = .scrim
    func show(on root: RootView) {
        frame = root.bounds
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        root.addSubview(self, positioned: .above, relativeTo: nil)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirty: NSRect) {
        guard let variant = DesignStyle.variant, !DesignStyle.opaque,
            let color = variant.colors[role.rawValue], let opacity = variant.opacity[role.rawValue]
        else { return }
        DesignStyle.color(color).withAlphaComponent(opacity).setFill()
        bounds.intersection(dirty).fill()
    }
}

extension MainWindowController {
    func windowWillBeginSheet(_ notification: Notification) {
        root.sheetShade.show(on: root)
    }

    func windowDidEndSheet(_ notification: Notification) {
        root.sheetShade.removeFromSuperview()
    }
}

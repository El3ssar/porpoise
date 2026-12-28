import AppKit

/// A window beside the main ones (Settings, Properties, Activity, Compare Files, the dialogs and the disk utilities).
/// It is in the app's theme unless it says otherwise (`Theme.dressIfThemed`), so a new window can't miss it; it is kept
/// alive while it is open (`present`, `keepOpen`), and lays its content out in a vertical stack with standard margins.
class SecondaryWindowController: NSWindowController {
    /// Windows kept alive until they close: a window doesn't keep its controller.
    private static var open: [SecondaryWindowController] = []
    private var closeObserver: NSObjectProtocol?
    private weak var browser: RootView?
    private var focusShade: SheetShade?

    /// Nonmodal inspectors only dim their originating browser while they own keyboard focus.
    /// The browser remains interactive and other open browsers are unaffected.
    func trackFocus(over parent: NSWindow?) {
        guard let root = parent?.contentView as? RootView, let window else { return }
        browser = root
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(focusBegan), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(focusEnded), name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(focusEnded), name: NSWindow.willCloseNotification, object: window)
    }
    @objc private func focusBegan(_ note: Notification) { setBrowserFocus(true) }
    @objc private func focusEnded(_ note: Notification) { setBrowserFocus(false) }
    func setBrowserFocus(_ focused: Bool) {
        focusShade?.removeFromSuperview()
        focusShade = nil
        guard focused, let browser, DesignStyle.current != nil else { return }
        let shade = SheetShade()
        shade.role = .panelScrim
        focusShade = shade
        shade.show(on: browser)
    }
    func present(over parent: NSWindow?) {
        trackFocus(over: parent)
        present()
    }

    /// Whether the theme dresses the window (and sheets on it). A window that draws its own look says false.
    var isThemed: Bool { true }

    /// The open windows of one kind, oldest first.
    static func openWindows<T: SecondaryWindowController>(_ kind: T.Type = T.self) -> [T] { open.compactMap { $0 as? T } }

    override func showWindow(_ sender: Any?) {
        let restoredDockRole = AppDelegate.shared.prepareToShowOrdinaryWindow(window)
        super.showWindow(sender)
        if restoredDockRole { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Keeps this controller alive until its window closes, and brings the window to the front.
    func present() {
        keepOpen()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Keeps this controller alive until its window closes (once: asking again changes nothing).
    func keepOpen() {
        guard closeObserver == nil, let window else { return }
        SecondaryWindowController.open.append(self)
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak self] _ in
            guard let self else { return }
            if let o = self.closeObserver { NotificationCenter.default.removeObserver(o) }
            self.closeObserver = nil
            SecondaryWindowController.open.removeAll { $0 === self }
        }
    }

    /// `stack` (a new one by default), vertical and leading-aligned, filling the window's content view inside `insets`;
    /// with `pinBottom` false it keeps its own height, at the top.
    @discardableResult
    func contentStack(
        _ stack: NSStackView = NSStackView(), insets: NSEdgeInsets = Tokens.Metric.windowInsets,
        spacing: CGFloat = Tokens.Space.m, pinBottom: Bool = true
    ) -> NSStackView {
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        guard let content = window?.contentView else { return stack }
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: insets.left),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -insets.right),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: insets.top),
        ])
        if pinBottom { stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -insets.bottom).isActive = true }
        return stack
    }
}

/// A secondary panel that no controller owns (the cloud media preview): in the theme, as a
/// `SecondaryWindowController`'s window is.
class SecondaryPanel: NSPanel {}

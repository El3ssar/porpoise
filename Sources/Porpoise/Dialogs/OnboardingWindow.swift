import AppKit
import PorpoiseCore
import PorpoiseServices

/// First-run welcome: one sheet over the first browser window, in two steps (welcome, then Full Disk Access, the one
/// permission worth asking for up front). Everything else is asked for the first time it's needed: the helper at the
/// first action on a system-owned item, App Management at the first app moved, Local Network at the first Network visit
/// (see `SystemIntegration.FirstNeed`). All of them are listed in Porpoise › Permissions. The welcome step also offers
/// the two choices a newcomer can't find later without knowing where to look: the key set and the default file browser.
final class OnboardingWindowController: SecondaryWindowController, NSPopoverDelegate {
    static var shared: OnboardingWindowController?
    /// Set once the welcome has been seen (finished, skipped or closed): Porpoise asks in context from then on.
    /// Kept from the earlier four-page assistant, so whoever finished that isn't welcomed again.
    static let doneKey = "onboardingDone2"

    /// Until it's been seen once, and while Full Disk Access is off (PORPOISE_FORCE_ONBOARDING shows it in a test instance).
    static var shouldShow: Bool {
        if TestEnvironment.forceOnboarding.isSet { return true }
        return !Settings.isTesting && !Settings.store.bool(forKey: doneKey) && !PrivacyAccess.hasFullDiskAccess
    }

    enum Step: Int, CaseIterable { case welcome, fullDisk }

    /// For tests: the shown step, or "none".
    static var debugStep: String { shared.map { "\($0.step)" } ?? "none" }

    /// Shows the welcome as a sheet on `window` (a standalone window when there is none).
    static func show(at step: Step = .welcome, on window: NSWindow? = nil) {
        if shared == nil { shared = OnboardingWindowController() }
        guard let shared, let sheet = shared.window else { return }
        shared.go(to: step)
        guard sheet.sheetParent == nil, !sheet.isVisible else { return }
        NSApp.activate()
        if let window, window.attachedSheet == nil {
            window.beginSheet(sheet)
        } else {
            shared.present()
            sheet.center()
        }
    }

    private(set) var step: Step = .welcome
    private var timer: Timer?
    private let pages = NSView()
    private let iconImage: NSImage
    private let backdrop = OnboardingBackdrop()
    private var browserPopover: NSPopover?
    private weak var browserButton: NSButton?
    private var compact: Bool { DesignStyle.option("onboarding", "detailed") == "compact" }
    private static let compactSize = NSSize(width: 600, height: 498)
    let primary = OnboardingButton(title: "", target: nil, action: nil)
    let secondary = OnboardingButton(title: "", target: nil, action: nil)
    let back = OnboardingButton(title: "Back", target: nil, action: nil)
    let dots = NSStackView()
    // Welcome page choices.
    let keySet = NSSegmentedControl()
    let keySetHint = NSTextField(labelWithString: "")
    let defaultBrowser = NSButton(checkboxWithTitle: "Show files for other apps in Porpoise, not Finder", target: nil, action: nil)
    /// Makes Porpoise (or Finder) the app that shows files for other apps; tests replace it, it changes a system setting.
    static var setDefaultBrowser: (Bool, @escaping (Error?) -> Void) -> Void = SystemIntegration.setDefaultBrowser
    static var isDefaultBrowser: () -> Bool = { SystemIntegration.isDefaultBrowser }
    // Permission page parts that change live.
    private let statusIcon = NSImageView()
    private let statusText = NSTextField(labelWithString: "")
    private var displayedGrant: Access?

    static let size = NSSize(width: 600, height: 556)
    /// Every page's content starts here (from the top), so nothing jumps between steps.
    static let contentTop: CGFloat = 44
    /// The pager dots: 20 over the 32-pt buttons, which sit 24 over the bottom edge.
    static let dotsBottom = Tokens.Space.xxl + 32 + Tokens.Space.xl
    /// The page above the dots (8 tall) and 8 clear of them.
    static let pagesBottom = dotsBottom + 8 + Tokens.Space.s
    /// The column text and steps are set in, centred.
    static let column: CGFloat = 480

    init(applicationIcon: NSImage? = nil) {
        iconImage = applicationIcon ?? NSApp.applicationIconImage
        let w = NSWindow(
            contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.title = "Welcome to Porpoise"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        super.init(window: w)
        buildChrome()
        Theme.whenChanged(self) { [weak self] in
            guard let self, !self.pages.subviews.isEmpty else { return }
            self.go(to: self.step)
        }
        // Closed with the close button (standalone): seen, as with Not Now.
        observers.append(
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                self?.finish(closing: true)
            })
        // Coming back from System Settings: re-check at once.
        observers.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkAccess()
            })
    }

    private var observers: [NSObjectProtocol] = []

    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate(); observers.forEach(NotificationCenter.default.removeObserver) }

    // MARK: Layout

    private func buildChrome() {
        guard let content = window?.contentView else { return }
        // The material of the browser window's sidebar, so the welcome looks like the app that follows.
        let bg = TintedMaterialView(material: .sidebar, tint: Theme.sidebarBackground, alpha: 0.70)
        bg.frame = content.bounds
        bg.autoresizingMask = [.width, .height]
        content.addSubview(bg)
        backdrop.frame = content.bounds
        backdrop.autoresizingMask = [.width, .height]
        backdrop.material = bg
        content.addSubview(backdrop)
        pages.frame = CGRect(x: 0, y: Self.pagesBottom, width: Self.size.width, height: Self.size.height - Self.pagesBottom)
        content.addSubview(pages)
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(primaryClicked)
        secondary.bezelStyle = .rounded
        secondary.keyEquivalent = "\u{1b}"
        secondary.target = self
        secondary.action = #selector(secondaryClicked)
        back.bezelStyle = .rounded
        back.target = self
        back.action = #selector(backClicked)
        for b in [primary, secondary, back] {
            b.controlSize = .large
            content.addSubview(b)
        }
        dots.orientation = .horizontal
        dots.spacing = Tokens.Space.s
        dots.setAccessibilityElement(true)
        dots.setAccessibilityRole(.staticText)
        content.addSubview(dots)
    }

    /// Unselected pager dots: dark enough to see on the material (3:1 at least; secondaryLabelColor measured 3.05:1 in light).
    static let dotColor = NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .secondaryLabelColor : NSColor.black.withAlphaComponent(0.55)
    }

    private func layoutButtons() {
        for b in [primary, secondary, back] { b.sizeToFit() }
        let pw = max(150, primary.frame.width + 24), sw = secondary.frame.width + 20, bw = back.frame.width + 20
        // Onboarding's hero margins (32 at the sides, 24 under the buttons); buttons in a row 8 apart (S3).
        let side = Tokens.Space.xxxl, bottom = Tokens.Space.xxl
        primary.frame = CGRect(x: Self.size.width - side - pw, y: bottom, width: pw, height: 32)
        secondary.frame = CGRect(x: primary.frame.minX - Tokens.Space.s - sw, y: bottom, width: sw, height: 32)
        back.frame = CGRect(x: side, y: bottom, width: bw, height: 32)
        secondary.isHidden = secondary.title.isEmpty
        back.isHidden = step == .welcome
        dots.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for s in Step.allCases {
            // The current page is an accent capsule, the others round dots.
            let width: CGFloat = s == step ? 16 : 8
            let d = PagerDot(color: s == step ? Theme.accent : Self.dotColor, width: width)
            d.widthAnchor.constraint(equalToConstant: width).isActive = true
            d.heightAnchor.constraint(equalToConstant: 8).isActive = true
            dots.addArrangedSubview(d)
        }
        dots.setAccessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
        let dw = CGFloat(Step.allCases.count - 1) * 16 + 16
        // Centred above the buttons, clear of them on every page.
        dots.frame = CGRect(x: (Self.size.width - dw) / 2, y: Self.dotsBottom, width: dw, height: 8)
    }

    func go(to s: Step) {
        browserPopover?.close()
        browserPopover = nil
        primary.setAccessibilityHelp(nil)
        step = s
        displayedGrant = nil
        pages.subviews.forEach { $0.removeFromSuperview() }
        timer?.invalidate()
        timer = nil
        let size = compact ? Self.compactSize : Self.size
        if window?.contentView?.bounds.size != size { window?.setContentSize(size) }
        backdrop.isHidden = !compact
        backdrop.material?.isHidden = compact
        dots.isHidden = compact
        if compact {
            pages.frame = CGRect(x: 0, y: 74, width: size.width, height: size.height - 74)
            compactPage()
            return
        }
        pages.frame = CGRect(x: 0, y: Self.pagesBottom, width: size.width, height: size.height - Self.pagesBottom)
        switch s {
        case .welcome: buildWelcome()
        case .fullDisk: buildFullDisk()
        }
        layoutButtons()
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.alignment = .center
        l.preferredMaxLayoutWidth = Self.column
        return l
    }

    /// The page's content, from a fixed top, in one centred column.
    private func anchored(_ views: [NSView], spacing: CGFloat = Tokens.Space.l) {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        pages.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: pages.centerXAnchor),
            stack.topAnchor.constraint(equalTo: pages.topAnchor, constant: Self.contentTop),
            stack.widthAnchor.constraint(equalToConstant: Self.column),
        ])
    }

    // MARK: Pages

    private func buildWelcome() {
        let icon = NSImageView(image: iconImage)
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true
        anchored([
            icon,
            label("Welcome to Porpoise", size: Tokens.FontSize.largeTitle, weight: .semibold),
            label(
                "Browse two folders side by side, open a terminal here, or connect a server or cloud drive.",
                size: Tokens.FontSize.body, color: .secondaryLabelColor),
            label(
                "Choose your shortcuts and file browser. You can change these later in Settings.",
                size: Tokens.FontSize.body, color: .secondaryLabelColor),
            choices(),
        ])
        primary.title = "Continue"
        secondary.title = "Skip"
    }

    /// The key set (Mac or Dolphin) and the default file browser: both are in Settings too, but a newcomer from Dolphin
    /// wouldn't look for the first, and the second is what lets Porpoise stand in for Finder.
    private func choices() -> NSView {
        let caption = NSTextField(labelWithString: "Keyboard shortcuts:")
        caption.font = .systemFont(ofSize: Tokens.FontSize.body)
        configureChoices()
        let browser = FormBuilder()
        Self.defaultFileBrowser(browser, integration: SystemIntegration.browser)
        browser.stack.removeFromSuperview()
        browser.stack.edgeInsets = .init(top: 0, left: 0, bottom: 0, right: 0)
        browser.stack.widthAnchor.constraint(equalToConstant: Self.column).isActive = true
        let keys = NSStackView(views: [caption, keySet])
        keys.spacing = Tokens.Space.s
        let stack = NSStackView(views: [keys, keySetHint, browser.stack])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = Tokens.Space.s
        stack.setCustomSpacing(Tokens.Space.l, after: keySetHint)
        return stack
    }

    private func configureChoices() {
        keySet.segmentCount = ShortcutKeySet.allCases.count
        for (i, set) in ShortcutKeySet.allCases.enumerated() { keySet.setLabel(set.title, forSegment: i) }
        keySet.trackingMode = .selectOne
        keySet.selectedSegment = ShortcutKeySet.allCases.firstIndex(of: Settings.shared.shortcutKeySet) ?? 0
        keySet.target = self
        keySet.action = #selector(keySetChanged(_:))
        keySet.setAccessibilityLabel("Keyboard shortcuts")
        keySetHint.font = .systemFont(ofSize: Tokens.FontSize.callout)
        keySetHint.textColor = .secondaryLabelColor
        updateKeySetHint()
        defaultBrowser.target = self
        defaultBrowser.action = #selector(defaultBrowserChanged(_:))
        defaultBrowser.state = Self.isDefaultBrowser() ? .on : .off
    }

    static func defaultFileBrowser(_ form: FormBuilder, integration: BrowserIntegration) {
        SettingsPages.defaultFileBrowser(form, integration: integration)
    }

    private func updateKeySetHint() {
        keySetHint.stringValue =
            Settings.shared.shortcutKeySet == .dolphin
            ? "F2 renames, Return opens, ⌦ moves to the Trash, ⌘H shows hidden files"
            : "As in Finder: Return renames, ⌘O opens, ⌘⌫ moves to the Trash, ⌘I Get Info"
    }

    @objc func keySetChanged(_ sender: NSSegmentedControl) {
        guard let set = ShortcutKeySet.allCases[safe: sender.selectedSegment] else { return }
        Settings.shared.shortcutKeySet = set
        updateKeySetHint()
        keySet.toolTip = keySetHint.stringValue
        keySet.setAccessibilityHelp(keySetHint.stringValue)
    }

    @objc func defaultBrowserChanged(_ sender: NSButton) {
        Self.setDefaultBrowser(sender.state == .on) { [weak self] error in
            sender.state = Self.isDefaultBrowser() ? .on : .off
            if let error { NSAlert(error: error).runSheet(for: self?.window) }
        }
    }

    /// Full Disk Access: what it's for, how to allow it (collapsed to one line once it's on), and its live status.
    private func buildFullDisk() {
        let access = Self.diskAccess()
        let granted = access == .ready
        var views: [NSView] = [
            label(granted ? "Full Disk Access" : "Choose what Porpoise can access", size: Tokens.FontSize.title, weight: .semibold),
            label(
                "Full Disk Access lets Porpoise read protected folders, including other apps’ data. You can use Porpoise without it.",
                size: Tokens.FontSize.body, color: .secondaryLabelColor),
        ]
        if !granted {
            let steps = NSStackView()
            steps.orientation = .vertical
            steps.alignment = .leading
            steps.spacing = Tokens.Space.m
            let texts = [
                "Click **Open System Settings** to see the Full Disk Access list.",
                access == .off
                    ? "Switch on **Porpoise**. If it’s missing, drag this icon to the list."
                    : "Check that **Porpoise Helper** is switched on.",
                "Return to Porpoise to check access.",
            ]
            for (i, text) in texts.enumerated() {
                let row = stepRow(i + 1, text)
                if i == 1 && access == .off {
                    let tile = AppDragTile()
                    tile.widthAnchor.constraint(equalToConstant: 32).isActive = true
                    tile.heightAnchor.constraint(equalToConstant: 32).isActive = true
                    row.addArrangedSubview(tile)
                }
                steps.addArrangedSubview(row)
            }
            steps.widthAnchor.constraint(equalToConstant: Self.column).isActive = true
            views.append(steps)
        }
        displayedGrant = access
        statusText.font = .systemFont(ofSize: Tokens.FontSize.body, weight: .medium)
        let status = NSStackView(views: [statusIcon, statusText])
        status.spacing = Tokens.Space.s
        views.append(status)
        views.append(
            label(
                "Administrator actions, App Management and Local Network are asked for when first needed. "
                    + "All of them are in Porpoise › Permissions.",
                size: Tokens.FontSize.small, color: .secondaryLabelColor))
        anchored(views, spacing: Tokens.Space.xl)
        secondary.title = granted ? "" : "Not Now"
        primary.title = granted ? "Start Using Porpoise" : "Open System Settings"
        watchAccess(access)
    }

    private func watchAccess(_ access: Access) {
        displayedGrant = access
        if access != .ready { timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkAccess() } }
        showAccess(access)
    }

    private func stepRow(_ n: Int, _ markdown: String) -> NSStackView {
        let badge = NSTextField(labelWithString: "\(n)")
        badge.font = .systemFont(ofSize: Tokens.FontSize.callout, weight: .bold)
        badge.alignment = .center
        badge.textColor = .white
        badge.wantsLayer = true
        badge.drawsBackground = true
        badge.backgroundColor = Theme.accent
        badge.layer?.cornerRadius = Tokens.Radius.card
        badge.layer?.masksToBounds = true
        badge.widthAnchor.constraint(equalToConstant: 20).isActive = true
        badge.heightAnchor.constraint(equalToConstant: 20).isActive = true
        let text = NSTextField(labelWithAttributedString: (try? NSAttributedString(markdown: markdown)) ?? NSAttributedString(string: markdown))
        text.font = .systemFont(ofSize: Tokens.FontSize.body)
        text.textColor = .labelColor
        let row = NSStackView(views: [badge, text])
        row.spacing = Tokens.Space.s
        row.alignment = .centerY
        return row
    }

    // MARK: Compact presentation

    /// The compact page uses the same step, permission check and command handlers as the detailed page.
    private func compactPage() {
        let size = Self.compactSize
        let page = OnboardingPage(frame: pages.bounds)
        pages.addSubview(page)
        let welcome = step == .welcome
        let access: Access? = welcome ? nil : Self.diskAccess()
        let granted = access == .ready
        if let access { watchAccess(access) }
        let tile = AppDragTile(frame: CGRect(x: 251, y: 40, width: 98, height: 98))
        tile.image = iconImage
        tile.canDrag = access == .off
        page.addSubview(tile)
        let heading = welcome ? "Welcome to Porpoise" : granted ? "Full Disk Access" : "Choose what Porpoise can access"
        let headingView = page.line(heading, 163, point: 24, weight: .bold, color: Theme.windowText)
        headingView.setAccessibilityElement(true)
        headingView.setAccessibilityLabel("\(heading), Step \(step.rawValue+1) of \(Step.allCases.count)")
        secondary.title = granted ? "" : "Skip"
        primary.title = welcome ? "Continue" : granted ? "Start Using Porpoise" : "Open System Settings"
        if welcome {
            page.line("Browse two folders side by side, open a terminal here,", 204, point: 14)
            page.line("or connect a server or cloud drive.", 224, point: 14)
            configureChoices()
            let choices = OnboardingChoices(frame: CGRect(x: 40, y: 259, width: 520, height: 104))
            page.addSubview(choices)
            choices.line("Keyboard shortcuts", 27, left: 20, weight: .medium, color: Theme.windowText)
            keySet.translatesAutoresizingMaskIntoConstraints = true
            keySet.segmentStyle = .rounded
            keySet.setLabel("Mac", forSegment: 0)
            keySet.toolTip = keySetHint.stringValue
            keySet.setAccessibilityHelp(keySetHint.stringValue)
            keySet.frame = CGRect(x: 294, y: 12, width: 205, height: 30)
            choices.addSubview(keySet)
            let roles = NSButton(title: defaultBrowser.title, target: self, action: #selector(showBrowserRoles(_:)))
            roles.isBordered = false
            roles.imagePosition = .imageLeading
            roles.imageHugsTitle = true
            roles.alignment = .left
            roles.font = Theme.font
            if roles.intrinsicContentSize.width > 452 {
                let font = Theme.font
                roles.font = NSFontManager.shared.convert(font, toSize: floor(font.pointSize * 452 / roles.intrinsicContentSize.width))
            }
            roles.contentTintColor = Theme.windowText
            roles.identifier = .init("onboarding-browser-roles")
            roles.toolTip = "Choose which files, folders and disks open in Porpoise"
            roles.setAccessibilityHelp(roles.toolTip)
            roles.frame = CGRect(x: 20, y: 63, width: 485, height: 30)
            browserButton = roles
            refreshBrowserButton()
            choices.addSubview(roles)
            page.line("You can change these later in Settings.", 388, point: 12)
        } else if let access {
            page.line("Full Disk Access lets Porpoise read protected folders, including other apps’ data.", 203)
            page.line("You can use Porpoise without it.", 223)
            if !granted {
                let middle =
                    access == .off
                    ? "Switch on Porpoise. If it’s missing, drag the app icon to the list." : "Check that Porpoise Helper is switched on."
                let steps = ["Open System Settings and find Full Disk Access.", middle, "Return to Porpoise to check access."]
                for (i, text) in steps.enumerated() {
                    let y = CGFloat(270 + i * 43)
                    let badge = OnboardingStepBadge(frame: CGRect(x: 57, y: y - 12, width: 24, height: 24))
                    badge.line(String(i + 1), 12, point: 12, weight: .semibold, color: Theme.accent)
                    page.addSubview(badge)
                    page.line(text, y, left: 96, color: Theme.windowText)
                }
            }
            if access != .off {
                page.line(statusText.stringValue, granted ? 289 : 396, weight: .medium, color: granted ? Theme.success : Theme.windowText)
            } else {
                primary.setAccessibilityHelp(statusText.stringValue)
            }
            if granted { page.line("Manage access in Porpoise › Permissions.", 329) }
        }
        let bottom: CGFloat = 29
        let width = primary.compactWidth(minimum: welcome ? 117 : 179)
        let skipWidth = secondary.compactWidth(minimum: welcome ? 80 : 72)
        let height = max(
            31, ceil(max(primary.compactTextSize.height, secondary.compactTextSize.height, back.compactTextSize.height)) + Tokens.Space.s)
        primary.frame = CGRect(x: size.width - 30 - width, y: bottom, width: width, height: height)
        secondary.frame = CGRect(x: welcome ? 30 : primary.frame.minX - 10 - skipWidth, y: bottom, width: skipWidth, height: height)
        back.frame = CGRect(x: 30, y: bottom, width: back.compactWidth(minimum: 77), height: height)
        secondary.isHidden = granted
        back.isHidden = welcome
    }

    /// The shortcut to the per-role picker must never switch all three handlers implicitly.
    @objc private func showBrowserRoles(_ sender: NSButton) {
        let browser = FormBuilder()
        Self.defaultFileBrowser(browser, integration: SystemIntegration.browser)
        let panel = NSPopover()
        let controller = NSViewController()
        controller.view = browser.view
        panel.contentViewController = controller
        panel.contentSize = browser.view.fittingSize
        panel.behavior = .transient
        panel.delegate = self
        browserPopover = panel
        panel.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPopover, panel === browserPopover else { return }
        browserPopover = nil
        refreshBrowserButton()
    }

    private func refreshBrowserButton() {
        guard let browserButton else { return }
        let enabled = Self.isDefaultBrowser()
        browserButton.image = NSImage(systemSymbolName: enabled ? "checkmark.square" : "square", accessibilityDescription: nil)
        browserButton.setAccessibilityValue(enabled ? 1 : 0)
        browserButton.setAccessibilityValueDescription(enabled ? "Reveal in Porpoise is on" : "Reveal in Porpoise is off")
    }

    // MARK: Actions

    /// Porpoise's own switch, and the helper's when it's installed (it does the work on system-owned items).
    enum Access { case off, helperOff, helperUnknown, ready }
    static var diskAccess: () -> Access = {
        guard PrivacyAccess.hasFullDiskAccess else { return .off }
        guard PrivilegedHelper.isEnabled else { return .ready }
        guard let helper = PrivilegedHelper.hasFullDiskAccess else { return .helperUnknown }
        return helper ? .ready : .helperOff
    }

    func checkAccess() {
        if step == .welcome { refreshBrowserButton(); return }
        guard step == .fullDisk, let displayedGrant, displayedGrant != Self.diskAccess() else { return }
        // Refresh in place without taking focus away from System Settings.
        go(to: .fullDisk)
    }

    private func showAccess(_ access: Access) {
        let ok = access == .ready
        statusIcon.image = NSImage(systemSymbolName: ok ? "checkmark.circle.fill" : "info.circle", accessibilityDescription: nil)
        statusIcon.contentTintColor = ok ? Theme.success : .secondaryLabelColor
        switch access {
        case .ready: statusText.stringValue = "Full Disk Access is on."
        case .off: statusText.stringValue = "Full Disk Access is off."
        case .helperOff: statusText.stringValue = "Porpoise has access. Porpoise Helper is off."
        case .helperUnknown: statusText.stringValue = "Porpoise has access. Helper access is unknown."
        }
        statusText.textColor = ok ? Theme.success : .secondaryLabelColor
    }

    @objc private func primaryClicked() {
        switch step {
        case .welcome: go(to: .fullDisk)
        case .fullDisk:
            // Make sure "Porpoise Helper" is in the list too, when it's installed.
            let access = Self.diskAccess()
            guard displayedGrant == access else { go(to: .fullDisk); return }
            if access == .ready { finish() } else { HelperSetup.openFullDiskAccess() }
        }
    }

    /// Skip (welcome) or Not Now (Full Disk Access): closes, with nothing left to warn about; Porpoise asks again when a protected folder is opened.
    @objc private func secondaryClicked() { finish() }

    @objc private func backClicked() { go(to: .welcome) }

    private var finished = false

    func finish(closing: Bool = false) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        browserPopover?.close()
        browserPopover = nil
        displayedGrant = nil
        Settings.store.set(true, forKey: Self.doneKey)
        if let w = window, !closing {
            if let parent = w.sheetParent { parent.endSheet(w) } else { w.close() }
        }
        OnboardingWindowController.shared = nil
    }
}

/// One pager dot, drawn in its colour for the current look (a layer colour wouldn't follow light and dark).
private final class PagerDot: NSView {
    private let color: NSColor
    init(color: NSColor, width: CGFloat) {
        self.color = color
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 8))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

/// The app's icon, draggable into System Settings' Full Disk Access list.
private final class AppDragTile: NSView, NSDraggingSource {
    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Drag Porpoise into the list"
    }

    required init?(coder: NSCoder) { fatalError() }

    var image: NSImage?
    var canDrag = true { didSet { toolTip = canDrag ? "Drag Porpoise into the list" : nil } }
    private var icon: NSImage { image ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath) }

    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds) }
    override func resetCursorRects() { if canDrag { addCursorRect(bounds, cursor: .openHand) } }

    override func mouseDown(with event: NSEvent) {
        guard canDrag else { return }
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

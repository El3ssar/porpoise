import AppKit
import PorpoiseCore
import PorpoiseServices

/// The Connect sheet (Go › Connect to Server…, ⌘K): one door for cloud accounts and servers. Cloud tiles sign in
/// through the browser and end on a "connected" page in the same sheet; server tiles show the server form.
final class ConnectSheet: SecondaryWindowController {
    /// The sheet on screen, for the test bridge.
    private(set) static var current: ConnectSheet?

    enum Page: Equatable {
        case pick
        case server(ServerKind)
        case waiting(CloudProvider)
        case connected(String)
        case already(String)
        case failed(CloudProvider, String)
    }

    enum ServerKind: String, CaseIterable {
        case sftp, smb, webdav, ftp, s3, other

        var title: String {
            switch self {
            case .sftp: return "SFTP"
            case .smb: return "Windows (SMB)"
            case .webdav: return "WebDAV"
            case .ftp: return "FTP"
            case .s3: return "S3-compatible"
            case .other: return "Other"
            }
        }

        var symbol: String {
            switch self {
            case .sftp: return "terminal"
            case .smb: return "pc"
            case .webdav: return "globe"
            case .ftp: return "arrow.up.arrow.down"
            case .s3: return "cylinder.split.1x2"
            case .other: return "server.rack"
            }
        }

        var isAvailable: Bool { true }
    }

    private(set) var page: Page = .pick
    private weak var parentWindow: NSWindow?
    private let open: (URL) -> Void
    typealias Connect =
        @MainActor (
            CloudProvider, @escaping (URL) -> Void, @escaping (Result<CloudAccount, CloudConnectError>) -> Void
        ) -> () -> Void
    private let connect: Connect
    private let launchBrowser: @MainActor (URL) -> Void
    private final class SignIn {
        var cancel: (() -> Void)?
        var url: URL?
    }
    private var signIn: SignIn?
    private weak var againButton: NSButton?

    /// Shows the sheet on `window`; `open` navigates the window (to My Drive, or a server).
    @discardableResult
    static func run(window: NSWindow?, start: Page = .pick, open: @escaping (URL) -> Void) -> ConnectSheet {
        let s = ConnectSheet(open: open)
        s.parentWindow = window
        s.show(start)
        if let w = window, let sheet = s.window {
            w.beginSheet(sheet)
        } else {
            s.window?.center()
            s.showWindow(nil)
        }
        current = s
        return s
    }

    init(open: @escaping (URL) -> Void, connect: Connect? = nil, launchBrowser: (@MainActor (URL) -> Void)? = nil) {
        self.open = open
        self.connect = connect ?? CloudAccounts.shared.connect
        self.launchBrowser = launchBrowser ?? Self.openBrowser
        let w =
            DesignStyle.current != nil
            ? EntryPanel(title: "Connect")
            : NSPanel(contentRect: CGRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Connect"
        super.init(window: w)
        NotificationCenter.default.addObserver(self, selector: #selector(accountsChanged), name: CloudAccounts.changed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Pages

    func show(_ p: Page) {
        cancelCurrentSignIn()
        page = p
        let content: NSView
        switch p {
        case .pick: content = pickPage()
        case .server(let kind): content = serverPage(kind)
        case .waiting(let provider): content = waitingPage(provider)
        case .connected(let id): content = connectedPage(id, already: false)
        case .already(let id): content = connectedPage(id, already: true)
        case .failed(let provider, let message): content = failedPage(provider, message)
        }
        let designed = window is EntryPanel
        let box: NSView = designed ? EntrySurface() : ThemedBackgroundView()
        var width = ConnectTile.rowWidth(ServerKind.allCases.count) + 2 * Tokens.Space.xl + (p == .pick ? 8 : 0)
        if designed {
            if case .server = p {
                width = max(470, ServerForm.designWidth + 2 * (Tokens.Space.xl + ServerForm.sideInset))
            } else if p == .pick {
                width = max(730, ConnectTile.rowWidth(ServerKind.allCases.count) + 2 * (Tokens.Space.xl + Tokens.Space.xs))
            }
        }
        box.wantsLayer = true
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            // The sheet's 20-pt margins (S2).
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: Tokens.Space.xl),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: Tokens.Space.xl),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -Tokens.Space.xl),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -Tokens.Space.xl),
            box.widthAnchor.constraint(equalToConstant: width),
        ])
        window?.contentView = box
        if let window { Theme.dress(window) }
        box.layoutSubtreeIfNeeded()
        window?.setContentSize(box.fittingSize)
        // AppKit installs text-interaction gestures on attachment. Availability notes are static.
        if p == .pick, let stack = content as? NSStackView {
            for case let label as NSTextField in stack.arrangedSubviews {
                for recognizer in label.gestureRecognizers { label.removeGestureRecognizer(recognizer) }
            }
        }
    }

    private func pickPage() -> NSView {
        let title = Self.heading("Connect")
        let designed = window is EntryPanel
        if designed { title.font = DesignStyle.font(size: Tokens.FontSize.title - 2, weight: .semibold) }
        let sub = Self.secondary("Add a cloud account or a server. It appears in the sidebar.")
        if designed { sub.font = Tokens.font(.body) }
        // Only what can be added now gets a tile; the rest are named on one quiet line under them.
        let catalog = CloudProviderDescriptor.catalog
        let cloud = NSStackView(
            views: catalog.filter(\.canConnectInProduction).map { descriptor in
                let provider = descriptor.provider
                let t = ConnectTile(
                    title: descriptor.title, image: BrandMarks.image(descriptor.brand, size: 30), available: true, horizontal: designed)
                t.identifier = NSUserInterfaceItemIdentifier("tile-" + provider.rawValue)
                t.onClick = { [weak self] in self?.startCloud(provider) }
                return t
            })
        cloud.spacing = ConnectTile.spacing
        let limits =
            [
                "Google Drive uses your email and profile to identify your account. Connecting lets Porpoise read, create, edit and delete files across your Drive."
            ] + catalog.compactMap(\.connectionLimit)
        let cloudLimits = limits.map(Self.secondary)
        let serverLimits = [
            "macOS mounts SMB, NFS and WebDAV shares. Reconnect a missing share before copying.",
            "Android requires adb and USB debugging on an authorized device.",
            "S3 copies cannot preserve modification dates. Compare by content or size.",
            "Remote files open as read-only copies unless editing is supported.",
        ].map(Self.secondary)
        let servers = NSStackView(
            views: ServerKind.allCases.map { k in
                let t = ConnectTile(title: k.title, image: Self.symbol(k.symbol), available: k.isAvailable)
                t.identifier = NSUserInterfaceItemIdentifier("tile-" + k.rawValue)
                t.onClick = { [weak self] in
                    // S3 has keys and an endpoint rather than a server form: it's set up as a saved connection.
                    if k == .s3 { self?.addS3Connection() } else { self?.show(.server(k)) }
                }
                return t
            })
        servers.spacing = ConnectTile.spacing
        let tip = Self.secondary("Tip: you can also paste a server address or a share link in the location bar.")
        let cancel = Self.button("Cancel", self, #selector(close(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let stack = NSStackView()
        stack.orientation = .vertical
        let accountHeading = Self.row([Self.caption("CLOUD ACCOUNTS"), Self.linkButton("Privacy Policy", self, #selector(openPrivacyPolicy))])
        // The caption and borderless link draw beyond their AppKit alignment rectangles.
        accountHeading.edgeInsets = NSEdgeInsets(top: 0, left: Tokens.Space.xxs, bottom: 0, right: Tokens.Space.xs)
        for v in [title, sub, accountHeading, cloud] as [NSView] { stack.addArrangedSubview(v) }
        for label in cloudLimits { stack.addArrangedSubview(label) }
        stack.addArrangedSubview(Self.caption("SERVERS"))
        stack.addArrangedSubview(servers)
        for label in serverLimits { stack.addArrangedSubview(label) }
        // Layout uses alignment rectangles. Reserve the button bezel and label overhang too.
        stack.edgeInsets = NSEdgeInsets(top: Tokens.Space.xxs, left: Tokens.Space.xs, bottom: Tokens.Space.xxs, right: Tokens.Space.xs)
        let footer = Self.row([tip, NSView(), cancel])
        if designed {
            let rule = NSBox()
            rule.boxType = .separator
            stack.addArrangedSubview(rule)
            rule.widthAnchor.constraint(equalToConstant: ConnectTile.rowWidth(ServerKind.allCases.count)).isActive = true
        }
        let inset = Tokens.Space.xs + Tokens.Space.xxs
        footer.edgeInsets = NSEdgeInsets(top: inset, left: Tokens.Space.xs, bottom: inset, right: Tokens.Space.s)
        stack.addArrangedSubview(footer)
        for label in cloudLimits + serverLimits {
            let width = ConnectTile.rowWidth(ServerKind.allCases.count)
            label.isSelectable = false
            label.action = nil
            label.gestureRecognizers = []
            label.maximumNumberOfLines = 0
            label.usesSingleLineMode = false
            label.lineBreakMode = .byWordWrapping
            label.cell?.wraps = true
            label.cell?.truncatesLastVisibleLine = false
            label.preferredMaxLayoutWidth = width
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
            let needed = label.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: width, height: 10000)).height ?? 16
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: ceil(needed) + 2).isActive = true
        }
        stack.orientation = .vertical
        stack.alignment = .leading
        // Title and its line, then groups 16 apart, each caption 8 over its tiles; the button row 24 under (D1).
        stack.spacing = Tokens.Space.s
        stack.setCustomSpacing(Tokens.Space.xs, after: title)
        stack.setCustomSpacing(Tokens.Space.l, after: sub)
        stack.setCustomSpacing(Tokens.Space.xs, after: cloud)
        if let last = cloudLimits.last { stack.setCustomSpacing(Tokens.Space.l, after: last) }
        stack.setCustomSpacing(Tokens.Space.xs, after: servers)
        if designed {
            stack.setCustomSpacing(0, after: cloud)
            if let first = cloudLimits.first { stack.setCustomSpacing(0, after: first) }
            stack.setCustomSpacing(Tokens.Space.l, after: servers)
            for label in serverLimits { stack.setCustomSpacing(Tokens.Space.xs, after: label) }
            if let last = serverLimits.last { stack.setCustomSpacing(Tokens.Space.l, after: last) }
        }
        footer.widthAnchor.constraint(equalToConstant: ConnectTile.rowWidth(ServerKind.allCases.count)).isActive = true
        return stack
    }

    private func waitingPage(_ provider: CloudProvider) -> NSView {
        let title = Self.heading(provider.title)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let head = NSTextField(labelWithString: "Continue in your browser")
        head.font = .systemFont(ofSize: Tokens.FontSize.body, weight: .semibold)
        let body = Self.secondary(
            provider.descriptor.signInInstructions)
        body.preferredMaxLayoutWidth = 440
        let text = NSStackView(views: [head, body])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = Tokens.Space.xxs
        let info = Self.row([spinner, text])
        info.alignment = .top
        info.spacing = Tokens.Space.m
        let again = Self.linkButton("Browser didn’t open? Open Again", self, #selector(openAgain(_:)))
        again.isEnabled = false
        againButton = again
        let cancel = Self.button("Cancel", self, #selector(cancelWaiting(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let stack = NSStackView(views: [title, info, Self.row([again, NSView(), cancel])])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Tokens.Space.l
        stack.setCustomSpacing(Tokens.Space.xxl, after: info)
        stack.views.last?.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func connectedPage(_ id: String, already: Bool) -> NSView {
        let accounts = CloudAccounts.shared
        guard let a = accounts.account(id) else { return pickPage() }
        let title = Self.heading(already ? "\(a.email) is already connected" : "\(a.provider.title) is connected")
        let card = AccountCard(account: a, avatar: accounts.avatar(id))
        var views: [NSView] = [title, card]
        if !already {
            views.append(Self.secondary("Show in the sidebar:"))
            for root in accounts.availableRows(id) {
                let label = accounts.rootTitle(root, for: id, includeCount: true)
                let check = NSButton(checkboxWithTitle: label, target: self, action: #selector(toggleRow(_:)))
                check.identifier = NSUserInterfaceItemIdentifier(root.rawValue)
                check.state = accounts.shows(root, for: id) ? .on : .off
                views.append(check)
            }
        }
        let close = Self.button("Close", self, #selector(close(_:)))
        close.keyEquivalent = "\u{1b}"
        let primary = Self.button(already ? "Show It" : "Open " + accounts.rootTitle(.myDrive, for: id), self, #selector(openAccount(_:)))
        primary.keyEquivalent = "\r"
        views.append(Self.row([NSView(), close, primary]))
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Tokens.Space.s
        stack.setCustomSpacing(Tokens.Space.m, after: title)
        stack.setCustomSpacing(Tokens.Space.l, after: card)
        if let lastCheck = views.dropLast().last { stack.setCustomSpacing(Tokens.Space.xxl, after: lastCheck) }
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        stack.views.last?.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func failedPage(_ provider: CloudProvider, _ message: String) -> NSView {
        let title = Self.heading("Couldn’t connect to \(provider.title)")
        let body = Self.secondary(message)
        body.preferredMaxLayoutWidth = 500
        let back = Self.button("Back", self, #selector(back(_:)))
        back.keyEquivalent = "\u{1b}"
        let retry = Self.button("Try Again", self, #selector(retry(_:)))
        retry.keyEquivalent = "\r"
        let stack = NSStackView(views: [title, body, Self.row([NSView(), back, retry])])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Tokens.Space.m
        stack.setCustomSpacing(Tokens.Space.xxl, after: body)
        stack.views.last?.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    // MARK: Server form

    private(set) var form: ServerForm?

    private func serverPage(_ kind: ServerKind) -> NSView {
        let f = ServerForm(kind: kind)
        form = f
        let title = Self.heading(kind == .other ? "Connect to a Server" : kind.title)
        let back = Self.button("Back", self, #selector(back(_:)))
        let cancel = Self.button("Cancel", self, #selector(close(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let connect = Self.button("Connect", self, #selector(connectServer(_:)))
        connect.keyEquivalent = "\r"
        let header = Self.row([title])
        if window is EntryPanel {
            title.font = DesignStyle.font(size: Tokens.FontSize.title - 2, weight: .semibold)
            if let image = Self.symbol(kind.symbol) {
                let mark = NSImageView(image: image)
                mark.contentTintColor = Theme.accent
                mark.setAccessibilityElement(false)
                header.insertArrangedSubview(mark, at: 0)
            }
        }
        let stack = NSStackView(views: [header, f.view, Self.row([back, NSView(), cancel, connect])])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Tokens.Space.l
        stack.setCustomSpacing(Tokens.Space.xxl, after: f.view)
        if window is EntryPanel {
            let side = ServerForm.sideInset
            stack.edgeInsets = NSEdgeInsets(top: Tokens.Space.xs, left: side, bottom: Tokens.Space.xs, right: side)
            stack.setCustomSpacing(Tokens.Space.xxl, after: header)
            let rule = NSBox()
            rule.boxType = .separator
            stack.insertArrangedSubview(rule, at: 2)
            rule.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * side).isActive = true
            stack.setCustomSpacing(Tokens.Space.xxl + Tokens.Space.xs, after: rule)
        }
        stack.views.last?.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -stack.edgeInsets.left - stack.edgeInsets.right).isActive =
            true
        DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(f.server) }
        return stack
    }

    private func addS3Connection() {
        let open = self.open
        finish()
        AccountsServersWindow.show(adding: .s3, open: open)
    }

    static var problemShownForTesting: ((String) -> Void)?

    @objc private func connectServer(_ sender: Any?) {
        guard let form, let url = form.url() else { NSSound.beep(); return }
        if form.addToPlaces {
            // Servers the connection manager knows become saved connections (editable in Accounts & Servers); others a place.
            // A server Accounts & Servers manages is saved there, or the form says what's wrong and stays: it never
            // quietly becomes a plain place that Accounts & Servers can't list or edit.
            if let (_, problem) = form.draftProfile(), let problem {
                let alert = NSAlert()
                alert.messageText = "Connection wasn’t saved."
                alert.informativeText = problem
                if let window { alert.beginSheetModal(for: window) }
                Self.problemShownForTesting?(problem)
                return
            }
            if let profile = form.profile() {
                do { try ConnectionProfiles.shared.save(profile).get() } catch {
                    let alert = NSAlert(error: error)
                    alert.messageText = "Connection wasn’t saved."
                    if let window { alert.beginSheetModal(for: window) }
                    return
                }
            } else {
                PlacesModel.shared.add(url, title: form.name)
            }
        }
        finish()
        open(url)
    }

    // MARK: Cloud sign-in

    @objc private func openPrivacyPolicy() {
        NSWorkspace.shared.open(URL(string: "https://porpoise.dev/privacy/")!)
    }

    private func startCloud(_ provider: CloudProvider) {
        guard provider.descriptor.canConnectInProduction else { show(.pick); return }
        show(.waiting(provider))
        let attempt = SignIn()
        signIn = attempt
        attempt.cancel = connect(
            provider,
            { [weak self, weak attempt] url in
                guard let self, let attempt, self.signIn === attempt else { return }
                attempt.url = url
                self.againButton?.isEnabled = true
                self.launchBrowser(url)
            },
            { [weak self, weak attempt] result in
                guard let self, let attempt, self.signIn === attempt else { return }
                self.signIn = nil
                // Signed in in the browser: back to Porpoise, where the sheet shows the account.
                if case .success = result { NSApp.activate() }
                if case .failure(.alreadyConnected) = result { NSApp.activate() }
                switch result {
                case .success(let a): self.show(.connected(a.id))
                case .failure(.alreadyConnected(let a)): self.show(.already(a.id))
                // Closing the browser isn't a failure: back to the tiles, no alert.
                case .failure(.cancelled): self.show(.pick)
                case .failure(.failed(let message)): self.show(.failed(provider, message))
                }
            })
    }

    @objc private func openAgain(_ sender: Any?) {
        if let url = signIn?.url { launchBrowser(url) }
    }

    private func cancelCurrentSignIn() {
        // A provider can call back during cancellation or after another attempt has started.
        let current = signIn
        signIn = nil
        current?.cancel?()
    }

    @objc private func cancelWaiting(_ sender: Any?) { show(.pick) }

    @objc private func retry(_ sender: Any?) {
        if case .failed(let p, _) = page { startCloud(p) }
    }

    @objc private func back(_ sender: Any?) { show(.pick) }

    @objc private func toggleRow(_ sender: NSButton) {
        guard case .connected(let id) = page, let raw = sender.identifier?.rawValue, let root = CloudRoot(rawValue: raw) else { return }
        CloudAccounts.shared.setShows(root, for: id, sender.state == .on)
    }

    @objc private func openAccount(_ sender: Any?) {
        let id: String
        switch page {
        case .connected(let i), .already(let i): id = i
        default: return
        }
        let accounts = CloudAccounts.shared
        let root = accounts.availableRows(id).first { accounts.shows($0, for: id) } ?? .myDrive
        finish()
        if let u = accounts.url(id, root: root) { open(u) }
    }

    @objc private func accountsChanged() {
        // The avatar or quota arrived after the page was built.
        switch page {
        case .connected, .already: show(page)
        default: break
        }
    }

    @objc func close(_ sender: Any?) { finish() }

    private func finish() {
        cancelCurrentSignIn()
        guard let sheet = window else { return }
        if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.orderOut(nil) }
        if Self.current === self { Self.current = nil }
    }

    /// The sign-in page, in the user's browser. Test instances against the fake Drive server can have it fetched
    /// instead (PORPOISE_CLOUD_BROWSER=fetch), which follows the same redirect back without opening a browser tab.
    static func openBrowser(_ url: URL) {
        if Settings.isTesting, TestEnvironment.cloudBrowser.value() == "fetch" {
            URLSession.shared.dataTask(with: url) { _, _, _ in }.resume()
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Building blocks

    static func heading(_ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = .systemFont(ofSize: Tokens.FontSize.title3, weight: .semibold)
        return t
    }

    static func secondary(_ s: String) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: s)
        t.font = .systemFont(ofSize: Tokens.FontSize.callout)
        t.textColor = .secondaryLabelColor
        return t
    }

    static func caption(_ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = .systemFont(ofSize: Tokens.FontSize.caption, weight: .semibold)
        t.textColor = .secondaryLabelColor
        return t
    }

    static func button(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b =
            DesignStyle.current != nil
            ? EntryButton(title: title, target: target, action: action) : NSButton(title: title, target: target, action: action)
        b.bezelStyle = .push
        return b
    }

    static func linkButton(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.isBordered = false
        b.contentTintColor = .linkColor
        b.font = .systemFont(ofSize: Tokens.FontSize.callout)
        return b
    }

    static func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.alignment = .centerY
        r.spacing = Tokens.Space.s
        return r
    }

    static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
    }
}

/// One choice on the Connect sheet: a mark and a name; unavailable ones say "Coming soon".
final class ConnectTile: NSControl {
    var onClick: (() -> Void)?
    private let title: String
    private let image: NSImage?
    private let available: Bool
    private let horizontal: Bool
    private var hovering = false
    private var pressing = false
    /// Wide enough for the longest name ("S3-compatible", "Windows (SMB)") on one line.
    static let size = CGSize(width: 100, height: 78)
    static var spacing: CGFloat { Tokens.Space.s }
    private static var tileWidth: CGFloat { DesignStyle.current == nil ? size.width : max(size.width, (682 - spacing * 5) / 6) }
    static let titleFont = NSFont.systemFont(ofSize: Tokens.FontSize.small, weight: .medium)
    static func rowWidth(_ count: Int) -> CGFloat { CGFloat(count) * tileWidth + CGFloat(max(count - 1, 0)) * spacing }

    init(title: String, image: NSImage?, available: Bool, horizontal: Bool = false) {
        self.horizontal = horizontal
        self.title = title
        self.image = image
        self.available = available
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: horizontal ? 162 : Self.tileWidth).isActive = true
        heightAnchor.constraint(equalToConstant: Self.size.height).isActive = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        toolTip = available ? nil : "\(title) is coming in a later version."
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(available ? title : "\(title), coming soon")
        setAccessibilityEnabled(available)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { available && KeyboardAccess.isFull() }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 2, dy: 2) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: Tokens.Radius.row, yRadius: Tokens.Radius.row).fill()
    }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(Int(event.keyCode)) { _ = accessibilityPerformPress() } else { super.keyDown(with: event) }
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        guard available else { return }
        pressing = true
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressing = false
        needsDisplay = true
        if available, inside { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard available else { return false }
        onClick?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: horizontal ? 13 : 0.5)
        let radius = Tokens.Radius.card + (DesignStyle.current != nil ? Tokens.Space.xxs : 0)
        let path = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        if DesignStyle.current != nil {
            Theme.viewBackground.setFill()
            path.fill()
        }
        let base: CGFloat = pressing ? 0.16 : (hovering && available ? 0.11 : 0.06)
        (DesignStyle.current != nil
            ? Theme.accent.withAlphaComponent(pressing || (hovering && available) ? base : 0) : Theme.windowText.withAlphaComponent(base)).setFill()
        path.fill()
        (DesignStyle.current != nil ? Theme.frame : Theme.windowText.withAlphaComponent(0.08)).setStroke()
        path.lineWidth = 1
        path.stroke()
        let alpha: CGFloat = available ? 1 : 0.4
        if let image {
            let s: CGFloat = DesignStyle.current == nil ? 30 : 25
            let img = image.isTemplate ? Self.tinted(image) : image
            let w = min(s, img.size.width * s / max(img.size.height, 1))
            img.draw(
                in: CGRect(x: (horizontal ? 25 : r.midX) - w / 2, y: (horizontal ? r.midY : 26) - s / 2, width: w, height: s), from: .zero,
                operation: .sourceOver, fraction: alpha,
                respectFlipped: true, hints: nil)
        }
        let p = NSMutableParagraphStyle()
        p.alignment = horizontal ? .left : .center
        p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: horizontal ? Tokens.font(.body, weight: .medium) : Self.titleFont,
            .foregroundColor: Theme.windowText.withAlphaComponent(alpha * 0.9),
            .paragraphStyle: p,
        ]
        let textRect =
            horizontal ? CGRect(x: 50, y: r.midY - 8, width: r.width - 54, height: 18) : CGRect(x: 4, y: 48, width: r.width - 8, height: 15)
        (title as NSString).draw(in: textRect, withAttributes: attrs)
        if !available {
            let small: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: Tokens.FontSize.caption), .foregroundColor: Theme.windowTextInactive, .paragraphStyle: p,
            ]
            ("Coming soon" as NSString).draw(in: CGRect(x: 4, y: 62, width: r.width - 8, height: 12), withAttributes: small)
        }
    }

    /// SF Symbols are templates: drawn in the label colour.
    private static func tinted(_ image: NSImage) -> NSImage {
        NSImage(size: image.size, flipped: false) { r in
            image.draw(in: r)
            (DesignStyle.current != nil ? Theme.accent : Theme.windowText).set()
            r.fill(using: .sourceAtop)
            return true
        }
    }
}

/// The account's picture, name, email and storage, as on the "connected" page and in Settings › Accounts.
final class AccountCard: NSView {
    init(account a: CloudAccount, avatar: Data?, avatarSize: CGFloat = 36) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Tokens.Radius.medium
        layer?.backgroundColor = Theme.windowText.withAlphaComponent(0.05).cgColor
        let pic = NSImageView(image: BrandMarks.avatar(avatar, name: a.displayName, email: a.email, size: avatarSize))
        pic.widthAnchor.constraint(equalToConstant: avatarSize).isActive = true
        pic.heightAnchor.constraint(equalToConstant: avatarSize).isActive = true
        let name = NSTextField(labelWithString: a.displayName.isEmpty ? a.email : a.displayName)
        name.font = .systemFont(ofSize: Tokens.FontSize.body, weight: .semibold)
        var lines: [NSView] = [name]
        if !a.displayName.isEmpty { lines.append(ConnectSheet.secondary(a.email)) }
        if let quota = QuotaBar.make(used: a.quotaUsed, total: a.quotaTotal) { lines.append(quota) }
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = Tokens.Space.xxs
        let row = NSStackView(views: [pic, text])
        row.alignment = .centerY
        row.spacing = Tokens.Space.m
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Tokens.Space.m),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Tokens.Space.m),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Tokens.Space.m),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Tokens.Space.m),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.windowText.withAlphaComponent(0.05).cgColor
        }
    }
}

/// "4.1 GB of 15 GB used" with a capacity bar.
enum QuotaBar {
    static func make(used: Int64?, total: Int64?) -> NSView? {
        guard let used else { return nil }
        let label = ConnectSheet.secondary(text(used: used, total: total))
        guard let total, total > 0 else { return label }
        let bar = CapacityBarView(fraction: StorageCapacity(used: used, total: total).fraction)
        bar.widthAnchor.constraint(equalToConstant: 200).isActive = true
        bar.heightAnchor.constraint(equalToConstant: 4).isActive = true
        let v = NSStackView(views: [bar, label])
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = Tokens.Space.xs
        return v
    }

    static func text(used: Int64, total: Int64?) -> String {
        guard let total, total > 0 else { return "\(FileFormat.size(used)) used" }
        return "\(FileFormat.size(used)) of \(FileFormat.size(total)) used"
    }
}

/// The server fields: the tile is the type, so there's no Type popup (except under Other).
@MainActor final class ServerForm {
    static var sideInset: CGFloat { Tokens.Space.xs + Tokens.Space.xxs }
    private static let labelWidth: CGFloat = 78
    private static let fieldWidth: CGFloat = 332
    static var designWidth: CGFloat { labelWidth + Tokens.Space.s + fieldWidth }

    let kind: ConnectSheet.ServerKind
    let view = NSGridView()
    let server = NSTextField()
    private let nameField = NSTextField()
    let port = NSTextField()
    private let user = NSTextField()
    private let folder = NSTextField()
    private let secure: NSButton?
    private let otherType: NSPopUpButton?
    private let add = NSButton(checkboxWithTitle: "Add to Places", target: nil, action: nil)

    /// Under Other: what the type popup offers.
    static let otherKinds: [(title: String, scheme: String, port: Int)] = [
        ("NFS", "nfs", 2049), ("Apple file server (AFP)", "afp", 548),
    ]

    init(kind: ConnectSheet.ServerKind) {
        self.kind = kind
        switch kind {
        case .webdav: secure = NSButton(checkboxWithTitle: "Secure connection (HTTPS)", target: nil, action: nil)
        case .ftp: secure = NSButton(checkboxWithTitle: "Encrypt with TLS (FTPS)", target: nil, action: nil)
        default: secure = nil
        }
        secure?.state = kind == .webdav ? .on : .off
        if kind == .other {
            let p = NSPopUpButton()
            p.addItems(withTitles: Self.otherKinds.map(\.title))
            otherType = p
        } else {
            otherType = nil
        }
        add.state = .on
        nameField.placeholderString = "My server"
        server.placeholderString = "example.com or 192.168.1.10"
        port.placeholderString = String(defaultPort)
        user.placeholderString = NSUserName()
        folder.placeholderString = kind == .smb ? "Share name" : "/home/me"
        var rows: [[NSView]] = []
        if let otherType { rows.append([Self.label("Type:"), otherType]) }
        rows += [
            [Self.label("Server:"), server], [Self.label("Port:"), port], [Self.label("User:"), user],
            [Self.label(kind == .smb ? "Share:" : "Folder:"), folder], [Self.label("Name:"), nameField],
        ]
        if let secure { rows.append([NSGridCell.emptyContentView, secure]) }
        rows.append([NSGridCell.emptyContentView, add])
        for r in rows { view.addRow(with: r) }
        view.column(at: 0).xPlacement = .trailing
        // The labels keep their width; the fields take the rest, so the form sits under the title.
        view.column(at: 0).width = 90
        view.rowAlignment = .firstBaseline
        view.columnSpacing = Tokens.Space.s
        view.rowSpacing = Tokens.Space.s
        let designed = DesignStyle.current != nil
        if designed {
            view.column(at: 0).xPlacement = .leading
            view.column(at: 0).width = Self.labelWidth
            view.rowSpacing = Tokens.Space.m + Tokens.Space.xxs
        }
        for (f, title) in [(server, "Server"), (nameField, "Name"), (port, "Port"), (user, "User"), (folder, kind == .smb ? "Share" : "Folder")] {
            if designed {
                EntrySurface.style(f, label: title)
                f.heightAnchor.constraint(equalToConstant: 31).isActive = true
            }
            f.widthAnchor.constraint(equalToConstant: designed ? Self.fieldWidth : 300).isActive = true
        }
    }

    private static func label(_ s: String) -> NSTextField {
        let field = NSTextField(labelWithString: DesignStyle.current != nil && s.hasSuffix(":") ? String(s.dropLast()) : s)
        if DesignStyle.current != nil { field.textColor = Theme.windowTextInactive }
        return field
    }

    var name: String? { nameField.stringValue.isEmpty ? nil : nameField.stringValue }
    var addToPlaces: Bool { add.state == .on }

    var scheme: String {
        let on = secure?.state == .on
        switch kind {
        case .sftp: return "sftp"
        case .smb: return "smb"
        case .webdav: return on ? "webdavs" : "webdav"
        case .ftp: return on ? "ftps" : "ftp"
        case .s3: return "s3"
        case .other: return Self.otherKinds[otherType?.indexOfSelectedItem ?? 0].scheme
        }
    }

    var defaultPort: Int {
        switch scheme {
        case "sftp": return 22
        case "smb": return 445
        case "webdav": return 80
        case "webdavs": return 443
        case "ftp", "ftps": return 21
        default: return Self.otherKinds.first { $0.scheme == scheme }?.port ?? 0
        }
    }

    /// The fields as a saved connection, for the kinds the Accounts & Servers window manages.
    func profile() -> ConnectionProfile? {
        guard let (p, problem) = draftProfile(), problem == nil else { return nil }
        return p
    }

    /// The saved connection the fields describe and what's wrong with it, for the kinds Accounts & Servers manages (nil
    /// for others, which become a plain place).
    func draftProfile() -> (ConnectionProfile, problem: String?)? {
        let kind: ConnectionProfile.Kind
        switch scheme {
        case "sftp": kind = .sftp
        case "ftp": kind = .ftp
        case "ftps": kind = .ftps
        case "smb": kind = .smb
        default: return nil
        }
        let host = server.stringValue.trimmingCharacters(in: .whitespaces)
        let u = user.stringValue.trimmingCharacters(in: .whitespaces)
        let p = ConnectionProfile(
            name: name ?? host, kind: kind, host: host, port: Int(port.stringValue).flatMap { $0 == defaultPort ? nil : $0 },
            user: u.isEmpty ? nil : u, path: folder.stringValue.trimmingCharacters(in: .whitespaces))
        return (p, p.problem)
    }

    /// The address the fields describe (nil without a server).
    func url() -> URL? {
        let host = server.stringValue.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return nil }
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        if let p = Int(port.stringValue), p != defaultPort { c.port = p }
        if !user.stringValue.isEmpty { c.user = user.stringValue }
        var path = folder.stringValue.trimmingCharacters(in: .whitespaces)
        if !path.isEmpty && !path.hasPrefix("/") { path = (scheme == "sftp" ? "/~/" : "/") + path }
        c.path = path.isEmpty ? "/" : path
        return c.url
    }
}

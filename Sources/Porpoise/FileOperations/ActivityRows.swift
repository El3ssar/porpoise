import AppKit
import PorpoiseCore
import PorpoiseServices

@MainActor protocol EditActivityCommands: AnyObject {
    var entries: [CloudEditEntry] { get }
    func save(_ id: UUID)
    func keepBoth(_ id: UUID)
    func openBoth(_ id: UUID)
    func replaceWithMine(_ id: UUID)
    func dismiss(_ id: UUID)
}

extension CloudEditCoordinator: EditActivityCommands {}

final class EditActivityRowView: NSView {
    private let editing: any EditActivityCommands
    private let showFolder: (URL) -> Void
    var editID: UUID? { entry?.id }
    private let account = NSTextField(wrappingLabelWithString: "")
    static let conflictHeight: CGFloat = 92
    /// Rows with a choice to make: the explanation on two lines, the buttons under it.
    static func isTall(_ mark: CloudEditMark) -> Bool { mark == .conflict }
    private let title = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let icon = NSImageView()
    private let badge = NSImageView()
    private let buttons = NSStackView()
    private let close = NSButton()
    private var entry: CloudEditEntry?
    private var shownButtons: [EditActivityAction] = []
    private var shownService = ""
    private let alternate: Bool

    override var isFlipped: Bool { true }

    init(
        alternate: Bool, editing: any EditActivityCommands = CloudEditing.shared,
        showFolder: @escaping (URL) -> Void = { (NSApp.delegate as? AppDelegate)?.newWindow(at: $0) }
    ) {
        self.editing = editing
        self.showFolder = showFolder
        self.alternate = alternate
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: Tokens.FontSize.body)
        account.font = .systemFont(ofSize: Tokens.FontSize.small)
        account.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: Tokens.FontSize.small)
        for label in [title, account, detail] {
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 0
            label.usesSingleLineMode = false
            label.cell?.wraps = true
            label.cell?.truncatesLastVisibleLine = false
        }
        icon.imageScaling = .scaleProportionallyDown
        buttons.spacing = Tokens.Space.s
        close.isBordered = false
        close.imagePosition = .imageOnly
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove from the list")
        close.contentTintColor = Theme.windowTextInactive
        close.target = self
        close.action = #selector(dismiss)
        for v in [icon, badge, title, account, detail, buttons, close] as [NSView] { addSubview(v) }
        Theme.whenChanged(self) { [weak self] in
            guard let self, let entry = self.entry else { return }
            self.update(entry)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: 16, y: 10, width: 32, height: 32)
        badge.frame = CGRect(x: 36, y: 28, width: 16, height: 16)
        close.frame = CGRect(x: bounds.width - 34, y: 14, width: 22, height: 22)
        _ = arrange(width: bounds.width, apply: true)
    }

    private func arrange(width: CGFloat, apply: Bool) -> CGFloat {
        let available = max(40, width - (close.isHidden ? 72 : 102))
        var y: CGFloat = 9
        for label in [title, account, detail] {
            let needed = label.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: available, height: 10000)) ?? .zero
            let height = max(18, ceil(needed.height) + 3)
            if apply { label.frame = CGRect(x: 60, y: y, width: available, height: height) }
            y += height + 3
        }
        let size = buttons.fittingSize
        let height = max(26, ceil(size.height))
        if apply {
            buttons.frame = CGRect(x: max(8, min(60, width - size.width - 12)), y: y + 3, width: size.width, height: height)
        }
        return y + height + 13
    }

    func height(for width: CGFloat) -> CGFloat { arrange(width: width, apply: false) }

    override func draw(_ dirtyRect: NSRect) {
        ActivityRowStyle.background(alternate: alternate).setFill()
        bounds.fill()
    }

    static func accountLabel(for entry: CloudEditEntry, in accounts: [CloudAccount]) -> String {
        let match = accounts.first { candidate in
            guard candidate.provider == entry.provider else { return false }
            if UUID(uuidString: candidate.id) == entry.account { return true }
            // Box prefixes the UUID. Dropbox and OneDrive also include a storage root.
            let parts = candidate.id.split(separator: ":", maxSplits: 2)
            guard let scheme = candidate.provider.descriptor.scheme,
                parts.count == (candidate.provider == .box ? 2 : 3), parts[0] == scheme
            else { return false }
            return UUID(uuidString: String(parts[1])) == entry.account
        }
        return match.map { "\(entry.provider.title) · \($0.email)" } ?? entry.provider.title
    }

    func update(_ e: CloudEditEntry) {
        if entry?.id != e.id { icon.image = NSWorkspace.shared.icon(forFile: e.localURL.path) }
        entry = e
        title.attributedStringValue = ActivityRowStyle.title(e.title)
        title.toolTip = e.title
        account.stringValue = Self.accountLabel(for: e, in: CloudAccounts.shared.accounts)
        detail.stringValue = e.detail
        detail.textColor = e.mark.needsAttention ? Theme.transferDanger : e.mark == .saved ? Theme.transferPositive : Theme.viewTextInactive
        let tint: NSColor = e.mark.needsAttention ? Theme.transferDanger : e.mark == .saved ? Theme.transferPositive : Theme.activeText
        badge.image = NSImage(systemSymbolName: e.mark.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [.white, tint])))
        close.isHidden = !(e.mark == .editing || e.mark == .saved)
        let service = e.provider.title
        close.toolTip = "Remove from the list (changes you save later still go to \(service) while it’s open)"
        let want = EditActivityAction.actions(for: e.mark)
        if want != shownButtons || shownService != service {
            shownButtons = want
            shownService = service
            buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for w in want {
                let label = w.title(service: service), tip = w.help(service: service)
                let b = ClosureButton(title: label) { [weak self] _ in self?.run(w) }
                b.bezelStyle = .rounded
                b.controlSize = .small
                b.toolTip = tip
                b.setAccessibilityLabel(tip)
                buttons.addArrangedSubview(b)
            }
        }
        needsLayout = true
        needsDisplay = true
        setAccessibilityLabel(e.title + ". " + e.detail)
    }

    private func run(_ action: EditActivityAction) {
        guard let e = entry else { return }
        switch action {
        case .keepBoth: editing.keepBoth(e.id)
        case .openBoth: editing.openBoth(e.id)
        case .replace: editing.replaceWithMine(e.id)
        case .send: editing.save(e.id)
        case .show: showFolder(e.folder)
        }
    }

    @objc private func dismiss() {
        guard let e = entry else { return }
        editing.dismiss(e.id)
    }
}

enum ActivityRowStyle {
    static func background(alternate: Bool) -> NSColor { alternate ? Theme.viewAlternate : Theme.viewBackground }
    static func title(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString(
            string: text, attributes: [.font: NSFont.systemFont(ofSize: Tokens.FontSize.body), .foregroundColor: Theme.viewText])
        if let range = ActivityPresentation.quotedRange(in: text) {
            result.addAttribute(.font, value: NSFont.systemFont(ofSize: Tokens.FontSize.body, weight: .medium), range: range)
        }
        return result
    }
}

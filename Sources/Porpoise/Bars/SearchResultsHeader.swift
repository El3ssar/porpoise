import AppKit
import PorpoiseCore
import PorpoiseServices

/// The active pane borrows the toolbar's search capsule. Scope and refinements stay with its results.
final class SearchResultsHeader: NSView {
    private let title = NSTextField(labelWithString: "Search results")
    private let count = NSTextField(labelWithString: "")
    private let folder = NSButton()
    private let home = NSButton()
    private let save = NSButton()
    private let options = NSButton()
    private let filter = NSButton()

    private var bar: SearchBar? { superview as? SearchBar }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [title, count] {
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        for button in [folder, home, save, options, filter] {
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            button.bezelStyle = .regularSquare
            button.cell?.lineBreakMode = .byTruncatingTail
            button.target = self
            button.action = #selector(choose(_:))
            addSubview(button)
        }
        options.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: "Search Options")
        options.imagePosition = .imageOnly
        options.toolTip = "Search Options and Saved Searches"
        save.image = NSImage(systemSymbolName: "bookmark", accessibilityDescription: nil)
        save.imagePosition = .imageLeading
        save.toolTip = "Save this filename query for reuse in any folder from Search Options"
        filter.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        filter.imagePosition = .imageTrailing
        Theme.whenChanged(self) { [weak self] in self?.needsLayout = true }
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateCount(_ value: Int?) {
        let text = value.map { $0 == 1 ? "1 match" : "\($0) matches" } ?? ""
        if count.stringValue != text { count.stringValue = text }
    }

    @objc private func choose(_ sender: NSButton) {
        guard let bar else { return }
        switch sender {
        case folder: bar.everywhere = false
        case home: bar.everywhere = true
        case save: bar.toggleSavedQuery()
        case filter: bar.chooseKind(nil)
        default:
            bar.optionsMenu().popUp(positioning: nil, at: CGPoint(x: sender.frame.minX, y: sender.frame.maxY), in: self)
            return
        }
        bar.focus()
    }

    override func layout() {
        super.layout()
        guard let bar else { return }
        let inset: CGFloat = bounds.width < 460 ? 8 : 22
        let width = max(0, bounds.width - inset * 2)
        let accent = Theme.accent, muted = Theme.viewTextInactive
        func text(_ string: String, _ color: NSColor, style: Tokens.TextStyle = .body, weight: NSFont.Weight = .medium) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.foregroundColor: color, .font: Tokens.font(style, weight: weight, scaled: true)])
        }
        title.font = NSFontManager.shared.convert(Theme.boldFont, toSize: Theme.fontSize + 7)
        title.textColor = Theme.viewText
        title.frame = CGRect(x: inset, y: 17, width: min(width, max(154, title.intrinsicContentSize.width)), height: 29)
        count.font = Theme.font
        count.textColor = muted
        save.isHidden = width < 375 || bar.contents || bar.cloudService != nil
        save.frame = CGRect(x: bounds.width - inset - 120, y: 17, width: 120, height: 28)
        save.isEnabled = !bar.effectiveQuery.isEmpty
        let saved = bar.isSavedQuery
        save.contentTintColor = save.isEnabled ? accent : muted
        save.attributedTitle = text(saved ? "Saved" : "Save Search", save.isEnabled ? accent : muted)
        save.toolTip = saved ? "Remove from Saved Searches" : "Save this filename query for reuse in any folder from Search Options"
        let countX = title.frame.maxX + 16
        count.frame = CGRect(x: countX, y: 22, width: max(0, (save.isHidden ? bounds.width - inset : save.frame.minX) - countX), height: 21)
        let showFilter = bar.kind != nil && width >= 320
        let room = max(0, width - (showFilter ? 204 : 32))
        let step = min(122, room / 2)
        let name = bar.scopeFolder?.folderName ?? "Here"
        let hereWidth = min(step, max(76, text(name, accent).size().width + 20))
        folder.frame = CGRect(x: inset, y: 56, width: hereWidth, height: 28)
        home.frame = CGRect(x: inset + step, y: 56, width: min(96, step), height: 28)
        folder.attributedTitle = text(name, bar.everywhere ? muted : accent)
        home.attributedTitle = text(bar.cloudService ?? "Home", bar.everywhere ? accent : muted)
        folder.toolTip = "Search \(name)"
        home.toolTip = bar.cloudService.map { "Search all of \($0)" } ?? "Search your whole home folder"
        folder.setAccessibilityValue(!bar.everywhere)
        home.setAccessibilityValue(bar.everywhere)
        filter.isHidden = !showFilter
        filter.frame = CGRect(x: inset + min(234, step * 2), y: 56, width: 162, height: 28)
        if let kind = bar.kind {
            let label = NSMutableAttributedString(attributedString: text("Kind    ", muted, style: .callout, weight: .regular))
            label.append(text(kind.title + "    ", Theme.viewText, style: .callout))
            filter.attributedTitle = label
            filter.contentTintColor = muted
            filter.toolTip = "Remove the \(kind.title) filter"
            filter.setAccessibilityLabel(filter.toolTip)
        }
        options.frame = CGRect(
            x: min(bounds.width - inset - 28, (showFilter ? filter.frame.maxX : home.frame.maxX) + 9), y: 56, width: 28, height: 28)
        options.contentTintColor = accent
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) {
        guard let bar else { return }
        let radius = DesignStyle.metric("controlRadius", 14)
        Theme.accent.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bar.everywhere ? home.frame : folder.frame, xRadius: radius, yRadius: radius).fill()
        if !filter.isHidden {
            Theme.separator.setStroke()
            NSBezierPath(roundedRect: filter.frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).stroke()
        }
        Theme.separator.setFill()
        CGRect(x: 22, y: bounds.height - 4, width: max(0, bounds.width - 44), height: 0.6).fill()
    }
}

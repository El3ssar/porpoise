import AppKit
import PorpoiseServices

/// Chrome stays outside SwiftTerm's text grid, so selection, IME placement and
/// terminal mouse coordinates all use SwiftTerm's actual content bounds.
final class TerminalHeader: NSView {
    private let glyph = NSImageView()
    private let caption = NSTextField(labelWithString: "Terminal")
    private let detail = NSTextField(labelWithString: "")
    private let add = NSButton()
    private let expand = NSButton()
    private let close = NSButton()
    private var restoreHeight: CGFloat?
    var shell = "" { didSet { updateDetail() } }
    var directory = "" { didSet { updateDetail() } }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for v in [glyph, caption, detail, add, expand, close] as [NSView] { addSubview(v) }
        detail.lineBreakMode = .byTruncatingMiddle
        caption.lineBreakMode = .byTruncatingTail
        for (button, action) in [(add, #selector(openTerminal)), (expand, #selector(toggleHeight)), (close, #selector(hideTerminal))] {
            button.target = self; button.action = action; button.isBordered = false; button.title = ""
            button.imagePosition = .imageOnly
        }
        Theme.whenChanged(self) { [weak self] in self?.refresh() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateDetail() {
        detail.stringValue = [shell, directory].filter { !$0.isEmpty }.joined(separator: "   ·   ")
        detail.toolTip = detail.stringValue
    }

    private func refresh() {
        glyph.image = NSImage(systemSymbolName: DesignStyle.symbol("terminal", "terminal"), accessibilityDescription: nil)?.withSymbolConfiguration(
            .init(pointSize: Tokens.FontSize.body + 1, weight: .regular))
        glyph.contentTintColor = Theme.windowText
        caption.font = DesignStyle.font(size: Theme.fontSize, weight: .semibold)
        caption.textColor = Theme.windowText
        detail.font = DesignStyle.font(size: Theme.fontSize - 1)
        detail.textColor = Theme.windowTextInactive
        for (button, symbol, help) in [
            (add, "plus", "Open Terminal Here"),
            (
                expand, restoreHeight == nil ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                restoreHeight == nil ? "Expand Terminal" : "Restore Terminal Height"
            ), (close, "xmark", "Hide Terminal"),
        ] {
            button.image = NSImage(systemSymbolName: DesignStyle.symbol(symbol, symbol), accessibilityDescription: help)?.withSymbolConfiguration(
                .init(pointSize: Tokens.FontSize.callout, weight: .regular))
            button.contentTintColor = Theme.windowTextInactive
            button.toolTip = help
            button.setAccessibilityLabel(help)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.height > 2, bounds.width > 0 else { return }
        let unit = min(bounds.height, DesignStyle.metric("controlHeight", 36)) - 2
        let gap = DesignStyle.metric("gutter", 8)
        let margin = gap + unit / 2 + 3
        glyph.frame = CGRect(x: gap + 6, y: (bounds.height - 20) / 2, width: 20, height: 20)
        let start = gap + 36
        let x = bounds.width - margin - 2 * unit
        let captionWidth = min(
            max(0, x - unit / 2 - start),
            ceil((caption.stringValue as NSString).size(withAttributes: [.font: caption.font ?? Theme.boldFont]).width) + Tokens.Space.s)
        caption.frame = CGRect(
            x: start, y: (bounds.height - caption.intrinsicContentSize.height) / 2, width: captionWidth, height: caption.intrinsicContentSize.height)
        let leading = max(gap + 118, caption.frame.maxX + gap)
        detail.frame = CGRect(
            x: leading, y: (bounds.height - detail.intrinsicContentSize.height) / 2, width: max(0, x - unit / 2 - leading),
            height: detail.intrinsicContentSize.height)
        for (i, button) in [add, expand, close].enumerated() {
            button.frame = CGRect(x: x + CGFloat(i) * unit - unit / 2, y: 0, width: unit, height: bounds.height)
        }
    }

    private var owner: MainWindowController? { window?.windowController as? MainWindowController }
    @objc private func openTerminal() { owner?.openTerminal(nil) }
    @objc private func hideTerminal() { let item = NSMenuItem(); item.tag = 3; owner?.togglePanel(item) }
    @objc private func toggleHeight() {
        guard let owner, owner.showTerminal else { return }
        let split = owner.vSplit, h = split.bounds.height, d = split.dividerThickness
        let limits = PanelSize.terminalHeight.dividerRange(in: h, divider: d)
        if let height = restoreHeight {
            restoreHeight = nil
            split.setPosition(min(limits.upperBound, max(limits.lowerBound, h - d - height)), ofDividerAt: 0)
        } else {
            restoreHeight = owner.terminal.frame.height
            split.setPosition(limits.lowerBound, ofDividerAt: 0)
        }
        refresh()
    }
}

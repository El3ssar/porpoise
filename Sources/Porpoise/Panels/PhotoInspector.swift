import AppKit
import PorpoiseCore
import PorpoiseServices

/// Compact summary for a single picture. The same inspector still owns the picture,
/// the complete scrollable metadata table, share validity, and selection.
final class PhotoInspector: NSView {
    enum Action: Int, CaseIterable {
        case close, preview, share, tags, more, addTag, details

        var symbol: String {
            switch self {
            case .close: "xmark"
            case .preview: "eye"
            case .share: "square.and.arrow.up"
            case .tags: "tag"
            case .more: "ellipsis.circle"
            case .addTag: "plus.circle"
            case .details: "chevron.right"
            }
        }

        var label: String {
            switch self {
            case .close: "Close Information"
            case .preview: "Quick Look"
            case .share: "Share"
            case .tags: "Tags"
            case .more: "More Actions"
            case .addTag: "Add Tag"
            case .details: "Show All Metadata"
            }
        }
    }

    var action: ((Action, NSButton) -> Void)?
    private let title = NSTextField(labelWithString: "")
    private let kind = NSTextField(labelWithString: "")
    private let tagLabel = NSTextField(labelWithString: "")
    private let keys = ["Dimensions", "Color space", "Modified", "Location"].map { NSTextField(labelWithString: $0) }
    private let values = (0..<4).map { _ in NSTextField(labelWithString: "") }
    private let buttons = Action.allCases.map { _ in NSButton() }
    private var tagColor: NSColor?
    private var expanded = false
    private let compact: Bool
    private var configuration: Configuration?
    private struct Configuration: Equatable {
        let expanded: Bool
        let selected: Bool
        let shareable: Bool
        let hasTags: Bool
    }
    var keyboardControls: [NSView] { buttons.filter { !$0.isHidden && $0.isEnabled } }
    override var isFlipped: Bool { true }

    init(compact: Bool) {
        self.compact = compact
        super.init(frame: .zero)
        if compact { keys.last?.stringValue = "Tags" }
        for label in [title, kind, tagLabel] + keys + values {
            label.lineBreakMode = .byTruncatingMiddle
            label.isSelectable = true
            addSubview(label)
        }
        for label in values { label.alignment = .right }
        for item in Action.allCases {
            let b = buttons[item.rawValue]
            b.tag = item.rawValue
            b.target = self
            b.action = #selector(performAction(_:))
            b.isBordered = false
            b.imagePosition = item == .details ? .imageTrailing : .imageOnly
            b.setAccessibilityLabel(item.label)
            b.toolTip = item.label
            addSubview(b)
        }
        Theme.whenChanged(self) { [weak self] in self?.updateAppearance() }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func performAction(_ sender: NSButton) {
        if let item = Action(rawValue: sender.tag) { action?(item, sender) }
    }

    private func updateAppearance() {
        title.font = Tokens.font(.title2, scaled: true)
        kind.font = Tokens.font(.body, scaled: true)
        for label in keys { label.font = Tokens.font(.callout, scaled: true) }
        for label in values + [tagLabel] { label.font = Tokens.font(.callout, weight: .medium, scaled: true) }
        for label in [kind] + keys { label.textColor = Theme.windowTextInactive }
        for label in [title, tagLabel] + values { label.textColor = Theme.windowText }
        for item in Action.allCases {
            let b = buttons[item.rawValue]
            let header = item == .close || item == .details
            let size: CGFloat = header ? 11 : (item == .addTag ? 15 : 17)
            b.contentTintColor = header ? Theme.windowTextInactive : Theme.accent
            b.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
                .init(pointSize: size, weight: .medium))
        }
        let details = buttons[Action.details.rawValue]
        details.font = Tokens.font(.callout, weight: .semibold, scaled: true)
        details.title = compact ? "Details " : "Information "
        configuration = nil
        details.alignment = .left
        needsDisplay = true
        needsLayout = true
    }

    func display(_ item: FileItem, details: InformationPanel.Details?, date: String) {
        title.stringValue = item.name
        kind.stringValue = item.typeDescription + "  ·  " + FileFormat.size(item.size)
        let dimensions = details?.spotlight.first { $0.0 == "Dimensions:" }?.1
        let color = details?.spotlight.first { $0.0 == "Color space:" }?.1
        let location = item.url.deletingLastPathComponent()
        for (field, value) in zip(values, [dimensions.map { $0 + " px" } ?? "—", color ?? "—", date, location.lastPathComponent]) {
            field.stringValue = value
        }
        for label in [title, kind] + values { label.toolTip = label.stringValue }
        values.last?.toolTip = location.path
        tagLabel.stringValue = details?.tags.joined(separator: ", ") ?? ""
        tagLabel.toolTip = tagLabel.stringValue
        if compact {
            values.last?.stringValue = tagLabel.stringValue.isEmpty ? "—" : tagLabel.stringValue
            values.last?.toolTip = tagLabel.stringValue
        }
        tagColor = FinderTags.standard.first { $0.name == details?.tags.first }.flatMap { FinderTags.color($0.color) }
        needsLayout = true
        needsDisplay = true
    }

    func configure(expanded: Bool, selected: Bool, shareable: Bool) {
        let next = Configuration(expanded: expanded, selected: selected, shareable: shareable, hasTags: !tagLabel.stringValue.isEmpty)
        guard next != configuration else { return }
        configuration = next
        self.expanded = expanded
        let disclosure = buttons[Action.details.rawValue]
        let label = expanded ? "Show Photo Summary" : Action.details.label
        disclosure.setAccessibilityLabel(label)
        disclosure.setAccessibilityValue(expanded ? 1 : 0)
        disclosure.toolTip = label
        disclosure.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        buttons[Action.close.rawValue].isHidden = compact
        for button in buttons where button !== disclosure && button.tag != Action.close.rawValue {
            button.isEnabled = selected && (button.tag != Action.share.rawValue || shareable)
            button.isHidden = expanded || compact
        }
        for label in [title, kind] + keys + values { label.isHidden = expanded }
        tagLabel.isHidden = compact || expanded || tagLabel.stringValue.isEmpty
        needsLayout = true
        needsDisplay = true
    }

    var imageFrame: CGRect {
        if compact {
            let width = max(0, bounds.width - 24)
            return CGRect(x: 12, y: 22, width: width, height: min(max(0, bounds.height - 302), width * 2 / 3))
        }
        return CGRect(x: 20, y: 51, width: max(0, bounds.width - 40), height: max(0, bounds.height - 423))
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let margin: CGFloat = compact ? 12 : 20
        let titleY = imageFrame.maxY + 16
        buttons[Action.close.rawValue].frame = CGRect(x: w - 39, y: 12, width: 28, height: 28)
        buttons[Action.details.rawValue].frame = CGRect(
            x: margin - 2, y: compact && !expanded ? titleY + 206 : 12, width: min(w - 60, 130), height: 28)
        title.frame = CGRect(x: margin, y: titleY, width: w - margin * 2, height: 26)
        kind.frame = CGRect(x: margin, y: titleY + 27, width: w - margin * 2, height: 20)
        let column = min(94, w * 0.37)
        for index in keys.indices {
            let y = titleY + 80 + CGFloat(index) * (compact ? 32 : 36)
            keys[index].frame = CGRect(x: margin, y: y, width: column, height: 20)
            values[index].frame = CGRect(x: column + margin + 4, y: y, width: max(0, w - column - margin * 2 - 4), height: 20)
        }
        guard !compact else { return }
        let tagWidth = min(max(0, w - 105), max(48, ceil(tagLabel.intrinsicContentSize.width) + 10))
        tagLabel.frame = CGRect(x: 46, y: h - 110, width: tagWidth, height: 20)
        buttons[Action.addTag.rawValue].frame = CGRect(x: tagLabel.isHidden ? 13 : tagLabel.frame.maxX + 16, y: h - 114, width: 28, height: 28)
        for (i, item) in [Action.preview, .share, .tags, .more].enumerated() {
            let x = 10 + (CGFloat(i) + 0.5) * (w - 20) / 4
            buttons[item.rawValue].frame = CGRect(x: x - 18, y: h - 57, width: 36, height: 36)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !compact else { return }
        let radius = DesignStyle.metric("paneRadius", 0)
        Theme.viewBackground.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard !expanded else { return }
        Theme.separator.setFill()
        for y in [bounds.height - 294, bounds.height - 132] {
            CGRect(x: 20, y: y, width: bounds.width - 40, height: 1).fill()
        }
        if !tagLabel.isHidden {
            Theme.accent.withAlphaComponent(0.1).setFill()
            let badge = CGRect(x: 20, y: bounds.height - 113, width: tagLabel.frame.width + 37, height: 25)
            NSBezierPath(roundedRect: badge, xRadius: 12, yRadius: 12).fill()
            (tagColor ?? Theme.windowTextInactive).setFill()
            NSBezierPath(ovalIn: CGRect(x: 30, y: badge.midY - 4.5, width: 9, height: 9)).fill()
        }
    }
}

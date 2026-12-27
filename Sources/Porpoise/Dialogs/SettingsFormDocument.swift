import AppKit
import PorpoiseCore

/// One set of bound controls, with a choice of full-width grouped rows or the two-column form.
/// Narrow windows retain the standard two-column measurements and native checkbox cells.
final class SettingsFormDocument: NSView {
    private static let groupedInset: CGFloat = 17
    override var isFlipped: Bool { true }
    private let stack: NSStackView
    private let columnWidth: NSLayoutConstraint
    private var regular: [NSLayoutConstraint] = []
    private var grouped: [NSLayoutConstraint] = []
    private var styleChanges: [(Bool) -> Void] = []
    private(set) var groupedRows = false
    private var groupedHeight: CGFloat = 0

    init(form: FormBuilder) {
        stack = form.stack
        let view = form.view
        columnWidth = view.widthAnchor.constraint(equalToConstant: 777)
        super.init(frame: .zero)
        addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        // Do not constrain the clip to fit the group. The clip must resize first so the
        // document can switch to columns, including while dragging the window narrower.
        columnWidth.priority = .init(999)
        regular.append(view.widthAnchor.constraint(equalTo: widthAnchor))
        grouped.append(columnWidth)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        let rows = stack.arrangedSubviews
        for (i, row) in rows.enumerated() {
            if row.identifier == FormBuilder.helpID {
                styleChanges.append { row.isHidden = $0 }
                continue
            }
            let next = rows.dropFirst(i + 1).first { $0.identifier != FormBuilder.helpID }
            prepare(row, endsSection: next?.identifier == FormBuilder.headingID)
        }
        Theme.whenChanged(self) { [weak self] in self?.applyStyle() }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != bounds.width
        super.setFrameSize(newSize)
        if changed { applyStyle() }
    }

    private func prepare(_ view: NSView, endsSection: Bool) {
        let original = stack.customSpacing(after: view)
        let heading = view.identifier == FormBuilder.headingID
        styleChanges.append { [weak stack] active in
            stack?.setCustomSpacing(active ? (heading ? Tokens.Space.m : endsSection ? Tokens.Space.xl + 3 : 0) : original, after: view)
        }
        if heading, let label = view as? NSTextField {
            styleChanges.append { active in
                label.font = active ? DesignStyle.font(size: Theme.fontSize + 1, weight: .semibold) : Tokens.font(.headline)
            }
            return
        }
        if let usage = view as? OfflineUsageView {
            let original = usage.edgeInsets
            styleChanges.append { active in
                usage.edgeInsets =
                    active ? NSEdgeInsets(top: 0, left: Self.groupedInset, bottom: 0, right: Self.groupedInset) : original
            }
            return
        }
        guard let row = view as? NSStackView, let first = row.arrangedSubviews.first, row.orientation == .horizontal else { return }
        if first is ThemePreviewButton {
            grouped.append(row.heightAnchor.constraint(greaterThanOrEqualToConstant: 137))
            styleChanges.append { active in
                row.edgeInsets =
                    active ? NSEdgeInsets(top: Tokens.Space.m, left: Tokens.Space.l, bottom: Tokens.Space.m, right: Tokens.Space.l) : NSEdgeInsets()
            }
            return
        }
        guard
            let width = first.constraints.first(where: {
                $0.firstAttribute == .width && $0.secondItem == nil && $0.constant >= Tokens.Metric.formLabelColumn
            }),
            let control = row.arrangedSubviews.last
        else { return }
        let field = first as? NSTextField
        let check = control as? SettingsCheckButton
        let labelText = field?.stringValue
        let isNote = field == nil && control is NSTextField
        let isRadio = (control as? ClosureButton)?.isToggle == true
        let isActions = row.identifier?.rawValue == "column-actions"
        let alignment = row.alignment
        let initialInsets = row.edgeInsets
        let isTextEntry = (control as? NSTextField)?.isEditable == true
        let height = row.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        grouped.append(height)
        let full = row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * Tokens.Space.xl)
        full.priority = .init(998)
        grouped.append(full)
        if field != nil && !isTextEntry {
            regular.append(width)
            field?.setContentHuggingPriority(.init(100), for: .horizontal)
            if let popup = control as? NSPopUpButton {
                let w = popup.widthAnchor.constraint(equalToConstant: 200)
                w.priority = .init(900)
                grouped.append(w)
            }
        }
        if let check {
            grouped.append(check.heightAnchor.constraint(greaterThanOrEqualToConstant: 24))
            let fill = check.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -2 * Self.groupedInset)
            fill.priority = .init(990)
            grouped.append(fill)
        }
        if isTextEntry,
            let entryWidth = control.constraints.first(where: { $0.firstAttribute == .width && $0.secondItem == nil && $0.constant == 300 })
        {
            regular.append(entryWidth)
        }
        let helper = control as? NSTextField
        let maxWidth = helper?.preferredMaxLayoutWidth
        styleChanges.append { active in
            let inset: CGFloat = active ? Self.groupedInset : 0
            row.edgeInsets = active ? NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset) : initialInsets
            row.alignment = active ? .centerY : alignment
            if let field, let labelText {
                field.alignment = active ? .left : .right
                field.stringValue = active && labelText.hasSuffix(":") ? String(labelText.dropLast()) : labelText
            } else if !isActions {
                first.isHidden = active
            }
            if isNote, let maxWidth { helper?.preferredMaxLayoutWidth = active ? 620 : maxWidth }
            check?.showsSwitch = active
            let baseline = DesignStyle.metric("settingsRowHeight", 44)
            height.constant = isRadio ? max(32, baseline - 5) : isNote ? max(26, baseline - 12) : isTextEntry || isActions ? baseline + 5 : baseline
        }
    }

    private func applyStyle() {
        let height = DesignStyle.metric("settingsRowHeight", 44)
        let width = DesignStyle.metric("settingsFormWidth", 737) + 2 * Tokens.Space.xl
        let active = DesignStyle.option("settingsForm", "columns") == "grouped" && bounds.width >= max(777, width)
        columnWidth.constant = width
        guard groupedRows != active || groupedHeight != height else { return }
        groupedRows = active
        groupedHeight = height
        NSLayoutConstraint.deactivate(active ? regular : grouped)
        for change in styleChanges { change(active) }
        NSLayoutConstraint.activate(active ? grouped : regular)
        let margin = Tokens.Space.xl
        stack.edgeInsets = NSEdgeInsets(top: active ? margin + 7 : margin, left: margin, bottom: margin, right: margin)
        stack.spacing = active ? 0 : Tokens.Space.s
        needsDisplay = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if groupedRows { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard groupedRows else { return }
        var frames: [NSRect] = []
        let content = stack.convert(stack.bounds, to: self).insetBy(dx: Tokens.Space.xl, dy: 0)
        let radius = DesignStyle.metric("settingsGroupRadius", Tokens.Radius.card)
        let rule = DesignStyle.metric("borderWidth", 1)
        func paint() {
            guard let first = frames.first, let last = frames.last else { return }
            defer { frames.removeAll(keepingCapacity: true) }
            let rect = NSRect(x: content.minX, y: first.minY, width: content.width, height: last.maxY - first.minY)
            guard rect.intersects(dirtyRect) else { return }
            let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            Theme.panelBackground.setFill()
            shape.fill()
            let border = DesignStyle.variant?.colors["border"].map(DesignStyle.color) ?? Theme.separator
            guard rule > 0 else { return }
            border.setStroke()
            shape.lineWidth = rule
            shape.stroke()
            border.setFill()
            for row in frames.dropLast() {
                NSRect(x: rect.minX + Tokens.Space.l, y: row.maxY, width: rect.width - 2 * Tokens.Space.l, height: rule).fill()
            }
        }
        for row in stack.arrangedSubviews where !row.isHidden {
            if row.identifier == FormBuilder.headingID { paint(); continue }
            let frame = row.convert(row.bounds, to: self)
            if frame.height > 0 { frames.append(frame) }
        }
        paint()
    }
}

/// A checkbox keeps its native action, state, keyboard handling and VoiceOver behaviour in either presentation.
final class SettingsCheckButton: NSButton {
    var change: ((Bool) -> Void)?
    var showsSwitch = false { didSet { needsDisplay = true } }
    convenience init(_ title: String, change: @escaping (Bool) -> Void) {
        self.init(checkboxWithTitle: title, target: nil, action: nil)
        self.change = change
        target = self
        action = #selector(apply)
    }
    @objc private func apply() { change?(state == .on) }
    override func draw(_ dirtyRect: NSRect) {
        guard showsSwitch else { super.draw(dirtyRect); return }
        let ink = isEnabled ? Theme.windowText : Theme.disabledText
        let attr: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: ink]
        let label = NSAttributedString(string: title, attributes: attr)
        label.draw(at: NSPoint(x: 0, y: bounds.midY - label.size().height / 2))
        let on = state == .on
        let track = NSRect(x: bounds.maxX - 34, y: bounds.midY - 10, width: 34, height: 20)
        let color = on ? Theme.selection : Theme.windowTextInactive.withAlphaComponent(0.45)
        (isEnabled ? color : Theme.disabledText).setFill()
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        Theme.selectionText.setFill()
        NSBezierPath(ovalIn: NSRect(x: on ? track.maxX - 18 : track.minX + 2, y: track.minY + 2, width: 16, height: 16)).fill()
    }
}

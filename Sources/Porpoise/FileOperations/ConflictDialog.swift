import AppKit
import PorpoiseCore
import PorpoiseServices

/// The type scale, shortened for the text styles in this file.
private typealias FontSize = Tokens.FontSize

/// A window-owned question. No nested modal run loop is used by running transfers.
final class ConflictDialog: NSObject {
    let info: ConflictInfo
    let kind: FileOperationKind
    let window: NSWindow
    private let applyAll = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let method = NSPopUpButton()
    private let rule = NSButton(title: "Apply", target: nil, action: nil)
    private let counts = NSTextField(labelWithString: "")
    private var itemViews: [NSView] = []
    private var ruleViews: [NSView] = []
    private var comparisonVisible = false
    private var completion: ((ConflictAnswer) -> Void)?
    private var retainedSelf: ConflictDialog?
    private let methods: [TransferCompareMethod] = [.sizeAndDate, .sizeOnly, .content]

    init(info: ConflictInfo, kind: FileOperationKind) {
        self.info = info
        self.kind = kind
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 544, height: 380), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = TransferSurface(frame: CGRect(x: 0, y: 0, width: 544, height: 380))
        build()
    }

    private func label(_ text: String, _ rect: CGRect, size: CGFloat = 12, weight: NSFont.Weight = .regular, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = DesignStyle.font(size: size, weight: weight)
        field.textColor = secondary ? Theme.windowTextInactive : Theme.windowText
        field.frame = rect
        window.contentView!.addSubview(field)
        return field
    }

    private func build() {
        let destinationFolder = info.destination.url.deletingLastPathComponent()
        // Google Drive folders are ids in their URLs: their names come from the listing ("My Drive").
        let destinationName =
            PlacesModel.isCloud(destinationFolder)
            ? Activity.name(destinationFolder)
            : LinkedBrowsing.sideNames(info.source.url.deletingLastPathComponent(), destinationFolder).1
        let bothFolders = info.source.isBrowsableFolder && info.destination.isBrowsableFolder
        let delta = info.source.modificationDate.flatMap { source in info.destination.modificationDate.map { source.timeIntervalSince($0) } }
        // No date on either side: neither newer nor older (Return then skips).
        let newer = delta.map { $0 > info.comparisonOptions.timestampTolerance } ?? false
        let older = delta.map { $0 < -info.comparisonOptions.timestampTolerance } ?? false
        window.title = "Names Clash"
        window.backgroundColor = Theme.windowBackground
        let sizeDelta = info.source.size - info.destination.size
        let sizeHint = !bothFolders && sizeDelta != 0 ? " and \(FileFormat.size(abs(sizeDelta))) \(sizeDelta > 0 ? "larger" : "smaller")" : ""
        let hint: String
        if bothFolders {
            hint = "Merge adds items to the existing folder. Names that clash inside will ask again."
        } else if info.source.isDirectory != info.destination.isDirectory {
            hint = "A \(info.source.isDirectory ? "folder" : "file") will replace the existing \(info.destination.isDirectory ? "folder" : "file")."
        } else if newer {
            hint = "The item you’re \(kind == .move ? "moving" : "copying") is newer" + sizeHint + "."
        } else if older {
            hint = "The incoming item is older" + sizeHint + ". Skip keeps the newer version."
        } else if delta == nil {
            hint = "A modification date is unavailable. Compare contents before replacing."
        } else if info.source.size == info.destination.size {
            hint = "They look identical: same size and date. Compare contents to check every byte."
        } else {
            hint = "The items have different sizes."
        }
        let content = window.contentView!
        let total = info.remainingConflicts ?? 1
        let question = (bothFolders ? "Merge" : "Replace") + " “\(info.source.name)”?"
        let headerWidth: CGFloat = total > 1 ? 364 : 496
        let headingField = label(question, CGRect(x: 24, y: 0, width: headerWidth, height: 25), size: 20, weight: .semibold)
        headingField.maximumNumberOfLines = 4
        headingField.cell?.truncatesLastVisibleLine = true
        headingField.toolTip = question
        let heading = "A \(info.destination.isDirectory ? "folder" : "file") with this name already exists in \(destinationName)."
        let subtitle = label(heading, CGRect(x: 24, y: 0, width: 496, height: 20), size: 13.5, secondary: true)
        subtitle.toolTip = heading
        let explanation = label(hint, CGRect(x: 24, y: 290, width: 496, height: 18), secondary: true)
        explanation.toolTip = hint
        func measure(_ field: NSTextField, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
            let frame = CGRect(x: 0, y: 0, width: field.frame.width, height: .greatestFiniteMagnitude)
            return min(maximum, max(minimum, ceil(field.cell?.cellSize(forBounds: frame).height ?? minimum)))
        }
        explanation.frame.size.height = measure(explanation, minimum: 18, maximum: 54)
        subtitle.frame.origin.y = explanation.frame.maxY + 2
        subtitle.frame.size.height = measure(subtitle, minimum: 20, maximum: 60)
        headingField.frame.origin.y = subtitle.frame.maxY + 4
        headingField.frame.size.height = measure(headingField, minimum: 25, maximum: 100)
        window.setContentSize(CGSize(width: 544, height: headingField.frame.maxY + 20))
        if total > 1 {
            _ = label("Conflict 1 of \(total)", CGRect(x: 390, y: headingField.frame.maxY - 21, width: 130, height: 18), size: 11, secondary: true)
        }
        // A merge flows into a folder, whereas file replacement is a side-by-side comparison.
        card(
            info.source, heading: kind.verb, incoming: true, x: bothFolders ? 281 : 24, newer: newer,
            larger: bothFolders
                ? ((info.sourceFolder?.bytes ?? 0) > (info.destinationFolder?.bytes ?? .max)) : info.source.size > info.destination.size,
            summary: info.sourceFolder)
        card(
            info.destination, heading: "In \(destinationName)", incoming: false, x: bothFolders ? 24 : 281, newer: older,
            larger: bothFolders
                ? ((info.destinationFolder?.bytes ?? 0) > (info.sourceFolder?.bytes ?? .max)) : info.destination.size > info.source.size,
            summary: info.destinationFolder)
        if bothFolders { _ = label("←", CGRect(x: 261, y: 195, width: 21, height: 22), size: 15, secondary: true) }

        itemViews = content.subviews
        let compare = NSButton(title: "Comparison options…", target: self, action: #selector(toggleComparison(_:)))
        compare.bezelStyle = .push
        compare.frame = CGRect(x: 340, y: 87, width: 183, height: 30)
        compare.setAccessibilityValue(0)
        content.addSubview(compare)
        applyAll.title = total > 1 ? "Apply to all \(total) conflicts" : "Apply to all conflicts"
        applyAll.target = self
        applyAll.action = #selector(scopeChanged)
        applyAll.toolTip = "Apply this decision to later conflicts in this transfer"
        applyAll.frame = CGRect(x: 23, y: 91, width: 310, height: 22)
        content.addSubview(applyAll)
        let separator = NSBox()
        separator.boxType = .separator
        separator.frame = CGRect(x: 20, y: 78, width: 504, height: 1)
        content.addSubview(separator)
        let ruleTitle = label("Replace if different, skip if identical", CGRect(x: 24, y: 168, width: 496, height: 18), weight: .semibold)
        method.font = .systemFont(ofSize: FontSize.small)
        method.controlSize = .small
        method.frame = CGRect(x: 195, y: 134, width: 169, height: 25)
        method.addItems(withTitles: Self.methodTitles(tolerance: info.comparisonOptions.timestampTolerance))
        method.selectItem(at: methods.firstIndex(of: info.comparisonOptions.method) ?? 0)
        method.target = self; method.action = #selector(methodChanged)
        counts.frame = CGRect(x: 24, y: 138, width: 168, height: 17)
        counts.font = .systemFont(ofSize: FontSize.small); counts.textColor = Theme.windowTextInactive
        counts.lineBreakMode = .byTruncatingTail
        content.addSubview(counts)
        methodChanged()
        method.toolTip = "Size & date compares metadata; Contents reads every byte."
        method.setAccessibilityLabel("Compare files using")
        method.setAccessibilityHelp(method.toolTip)
        content.addSubview(method)
        rule.target = self
        rule.action = #selector(different)
        rule.bezelStyle = .push
        scopeChanged()
        content.addSubview(rule)
        ruleViews = [ruleTitle, method, counts, rule]
        for view in ruleViews { view.isHidden = true }
        // AppKit's own buttons: the default one in the accent, keyboard focus shown, Escape and Return as macOS has them.
        func button(_ title: String, x: CGFloat, width: CGFloat, action: Selector, key: String = "") -> NSButton {
            let button = NSButton(title: title, target: self, action: action)
            button.bezelStyle = .push
            button.controlSize = .large
            button.frame = CGRect(x: x, y: 16, width: width, height: 36)
            button.keyEquivalent = key
            window.contentView!.addSubview(button)
            return button
        }
        _ = button(kind == .move ? "Stop Moving" : "Stop Copying", x: 14, width: 124, action: #selector(cancel), key: "\u{1b}")
        // Return replaces only a same-kind item that is older: a folder is never replaced by a file (nor a file by a
        // folder) just by pressing Return.
        let replacesByDefault = Self.replacesByDefault(
            newer: newer, bothFolders: bothFolders, sameKind: info.source.isDirectory == info.destination.isDirectory)
        _ = button("Skip", x: 162, width: 70, action: #selector(skip), key: replacesByDefault ? "" : "\r")
        let keep = button("Keep Both", x: 234, width: 105, action: #selector(keepBoth), key: "d")
        keep.keyEquivalentModifierMask = .command
        keep.toolTip = "Save as “\(info.suggestedName)”"
        let title =
            bothFolders
            ? "Merge"
            : older
                ? "Replace with Older"
                : info.destination.isDirectory != info.source.isDirectory
                    ? (info.destination.isDirectory ? "Replace Folder" : "Replace File") : "Replace"
        _ = button(title, x: 341, width: bothFolders ? 184 : 148, action: #selector(replace), key: replacesByDefault ? "\r" : "")
        // The conditional rules, in a menu beside Replace.
        let rules = button("", x: 489, width: 36, action: #selector(choices))
        rules.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Conditional replacement rules")
        rules.imagePosition = .imageOnly
        rules.toolTip = "Conditional replacement rules"
        rules.isHidden = bothFolders
    }

    @objc private func scopeChanged() {
        let count = info.remainingConflicts ?? 1
        let all = count > 1 && count < 100_000 ? "Apply to All \(count)" : "Apply to All"
        rule.title = applyAll.state == .on ? all : "Apply"
        rule.sizeToFit()
        rule.frame = CGRect(x: 522 - rule.frame.width, y: 131, width: rule.frame.width, height: 32)
    }

    @objc private func toggleComparison(_ sender: NSButton) {
        comparisonVisible.toggle()
        let delta: CGFloat = comparisonVisible ? 72 : -72
        guard let content = window.contentView else { return }
        for view in itemViews { view.frame.origin.y += delta }
        for view in ruleViews { view.isHidden = !comparisonVisible }
        sender.title = comparisonVisible ? "Hide comparison" : "Comparison options…"
        sender.setAccessibilityValue(comparisonVisible ? 1 : 0)
        window.setContentSize(CGSize(width: content.bounds.width, height: content.bounds.height + delta))
    }

    private func card(_ item: FileItem, heading: String, incoming: Bool, x: CGFloat, newer: Bool, larger: Bool, summary: TransferFolderSummary?) {
        let box = NSView(frame: CGRect(x: x, y: 134, width: 238, height: 140))
        box.wantsLayer = true
        box.layer?.borderWidth = 1
        Theme.whenChanged(box) { [weak box] in
            box?.layer?.cornerRadius = DesignStyle.metric("paneRadius", Tokens.Radius.card)
            box?.layer?.backgroundColor = Theme.viewBackground.cgColor
            box?.layer?.borderColor = Theme.frame.cgColor
        }
        window.contentView!.addSubview(box)
        let category = item.isDirectory ? "folder" : "file"
        let role = (incoming ? "Incoming " : "Existing ") + category
        let roleField = label(role, CGRect(x: x + 12, y: 242, width: 144, height: 20), size: 13, weight: .semibold)
        roleField.toolTip = item.typeDescription
        if newer || larger {
            let badge = ConflictBadge(text: newer && larger ? "Newer · Larger" : newer ? "Newer" : "Larger")
            badge.frame = CGRect(x: x + 143, y: 244, width: 85, height: 16)
            window.contentView!.addSubview(badge)
        }
        let image = TransferThumbnail(frame: CGRect(x: x + 14, y: 169, width: 92, height: 62))
        image.show(item, fallback: Icons.shared.image(for: item, size: 62), size: 92)
        image.toolTip = item.url.absoluteString
        window.contentView!.addSubview(image)

        let sizeText =
            item.isBrowsableFolder
            ? summary.map { FileFormat.itemCount($0.itemCount) + ($0.bytes.map { ", " + FileFormat.size($0) } ?? "") } ?? "Contents not counted"
            : FileFormat.size(item.size)
        let size = label(sizeText, CGRect(x: x + 118, y: 210, width: 110, height: 20), size: 13, weight: .medium)
        size.lineBreakMode = .byTruncatingTail; size.toolTip = sizeText
        if larger { size.textColor = Theme.transferChanged }
        let formatter = DateFormatter()
        formatter.locale = .current; formatter.dateFormat = "d MMM yyyy"
        let dateText = item.modificationDate.map { formatter.string(from: $0) } ?? "Date unavailable"
        formatter.dateFormat = "HH:mm"
        let timeText = item.modificationDate.map { formatter.string(from: $0) } ?? ""
        let date = label(dateText, CGRect(x: x + 118, y: 188, width: 110, height: 18), secondary: !newer)
        date.lineBreakMode = .byTruncatingTail; date.toolTip = dateText
        if newer { date.textColor = Theme.transferChanged }
        _ = label(timeText, CGRect(x: x + 118, y: 170, width: 110, height: 18), secondary: true)
        let parent = Activity.name(item.url.deletingLastPathComponent())
        let shortName = info.source.name == info.destination.name && item.name.count < 30
        let name = label(shortName ? parent : item.name, CGRect(x: x + 12, y: 140, width: 212, height: 18), secondary: true)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = name.stringValue
        let badges = [newer ? "Newer" : nil, larger ? "Larger" : nil].compactMap { $0 }
        box.setAccessibilityElement(true)
        box.setAccessibilityLabel((["\(heading): \(item.name)", parent, sizeText, dateText, timeText] + badges).joined(separator: ", "))
    }

    @objc private func methodChanged() {
        if methods[method.indexOfSelectedItem] == info.comparisonOptions.method, let different = info.differentItems,
            let identical = info.identicalItems
        {
            counts.stringValue = "\(different) different · \(identical) identical so far"
        } else {
            counts.stringValue = "\(info.replacedItems) replaced · \(info.skippedIdenticalItems) identical so far"
        }
        counts.toolTip =
            counts.stringValue + "\nFile comparisons by the selected method. Folders are compared through their contents. Counts exclude folders."
    }

    @objc private func choices(_ sender: NSButton) {
        let menu = NSMenu()
        for (title, action) in [
            ("Replace if Newer", #selector(newer)), ("Replace if Larger", #selector(larger)), ("Replace if Different", #selector(different)),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: sender.bounds.maxY), in: sender)
    }

    private func finish(_ resolution: ConflictResolution) {
        guard let completion else { return }
        self.completion = nil
        let answer = ConflictAnswer(resolution, applyToAll: applyAll.state == .on, comparisonMethod: methods[method.indexOfSelectedItem])
        if let parent = window.sheetParent { parent.endSheet(window) }
        window.orderOut(nil)
        AppDelegate.shared.ordinaryWindowPutAway()
        completion(answer)
        retainedSelf = nil
    }
    @objc func cancel() { finish(.cancel) }
    @objc private func skip() { finish(.skip) }
    @objc private func keepBoth() { finish(.keepBoth) }
    @objc private func newer() { finish(.overwriteIfOlder) }
    @objc private func larger() { finish(.overwriteIfLarger) }
    @objc private func different() { finish(.overwriteIfDifferent) }
    @objc private func replace() { finish(info.source.isBrowsableFolder && info.destination.isBrowsableFolder ? .writeInto : .overwrite) }

    func present(on owner: NSWindow?, completion: @escaping (ConflictAnswer) -> Void) {
        self.completion = completion
        retainedSelf = self
        // A palette theme gives the controls its look and the default button its accent (the native theme keeps macOS's).
        Theme.dress(window)
        if let owner, owner.isVisible { owner.beginSheet(window) } else { window.center(); window.makeKeyAndOrderFront(nil) }
    }

    /// Legacy adapter for callers that aren't transfer workers.
    func run() -> ConflictAnswer {
        var answer = ConflictAnswer(.cancel)
        present(on: nil) {
            answer = $0; NSApp.stopModal()
        }
        NSApp.runModal(for: window)
        return answer
    }

    /// Whether Return replaces: folders merge; otherwise only a newer item of the same kind.
    static func replacesByDefault(newer: Bool, bothFolders: Bool, sameKind: Bool) -> Bool { bothFolders || newer && sameKind }

    /// The comparison methods, the date tolerance as the transfer uses it ("2 s", "1 min").
    static func methodTitles(tolerance: TimeInterval) -> [String] {
        let t = tolerance >= 60 && tolerance.truncatingRemainder(dividingBy: 60) == 0 ? "\(Int(tolerance / 60)) min" : "\(Int(tolerance.rounded())) s"
        return ["Size & date · \(t)", "Size only", "Contents"]
    }
}

private final class ConflictBadge: NSView {
    let text: String
    init(text: String) { self.text = text; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        Theme.transferChanged.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Tokens.Radius.medium, yRadius: Tokens.Radius.medium).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: FontSize.caption, weight: .semibold), .foregroundColor: Theme.transferChanged,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
}

final class ConflictBackdropView: NSView {
    override func draw(_ dirtyRect: NSRect) { Theme.windowBackground.setFill(); bounds.fill() }
}

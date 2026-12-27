import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

/// The type scale, shortened for the many text styles in this file.
private typealias FontSize = Tokens.FontSize

/// Common native table/progress shell. Every window owns and cancels its background task.
class DiskUtilityWindow: SecondaryWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let stack = NSStackView()
    let toolbar = NSStackView()
    let table = NSTableView()
    let status = NSTextField(wrappingLabelWithString: "")
    let progress = NSProgressIndicator()
    let cancelButton = ClosureButton(title: "Cancel") { _ in }
    /// The progress bar and Cancel: on screen only while work runs (DESIGN-CONTRACT E2).
    private(set) var progressRow = NSStackView()
    /// What the table says when it has no rows and nothing runs, centred over it; nil shows nothing.
    var emptyListState: ListState? { didSet { updateEmptyState() } }
    let emptyState = ListStateView()
    var cancellation = DiskCancellation()
    var rows: [[String]] = []
    /// Shown only when a scan had errors: a disabled "No Errors" button read as a status that something had gone wrong.
    let errorsButton = ClosureButton(title: "") { _ in }
    var errors: [String] = [] {
        didSet { errorsButton.isHidden = errors.isEmpty; errorsButton.title = "Errors (\(errors.count))…" }
    }
    var busy = false
    let keys: [String]
    private let scene: UtilityScene
    enum UtilityScene { case standard, usage, duplicates, checksums }
    var drawsUtilityChrome: Bool { scene != .standard && DesignStyle.current != nil }
    var fileRoot: URL?
    /// A single root may be abbreviated in the table. Preserve the full path for help and VoiceOver.
    private func displayPath(_ path: String) -> String {
        guard let root = fileRoot, drawsUtilityChrome else { return path }
        let parent = root.deletingLastPathComponent().path
        let prefix = parent.hasSuffix("/") ? parent : parent + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    init(title: String, columns: [(String, String, CGFloat)], sortable: Bool = false, scene: UtilityScene = .standard) {
        self.scene = scene
        keys = columns.map { $0.0 }
        let w = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false; w.title = title
        super.init(window: w); w.delegate = self
        let custom = drawsUtilityChrome
        if custom {
            w.styleMask.insert(.fullSizeContentView)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            let root = UtilityCanvas(frame: w.contentView?.bounds ?? .zero)
            root.title = title
            root.hasField = scene == .checksums
            root.hasSystemToolbar = scene == .usage
            w.contentView = root
            let edge = Tokens.Space.xxl
            let top: CGFloat = scene == .checksums ? 60 : 74
            contentStack(stack, insets: NSEdgeInsets(top: top, left: edge, bottom: edge, right: edge))
            if scene != .usage { w.setContentSize(NSSize(width: 1200, height: 750)) }
        } else {
            contentStack(stack)
        }
        toolbar.orientation = .horizontal; toolbar.spacing = Tokens.Space.s
        if custom && scene != .usage { toolbar.isHidden = true }
        stack.addArrangedSubview(toolbar)
        progress.style = .bar; progress.isIndeterminate = true
        progressRow = NSStackView(views: [progress, cancelButton]); progressRow.spacing = Tokens.Space.s
        progressRow.isHidden = true
        stack.addArrangedSubview(progressRow)
        progressRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        progress.setContentHuggingPriority(.defaultLow, for: .horizontal)
        cancelButton.handler = { [weak self] _ in
            self?.cancellation.cancel(); self?.status.stringValue = "Cancelling…"
        }
        for (key, title, width) in columns {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key)); c.title = title; c.width = width; c.minWidth = 50
            if sortable { c.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true) }
            table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false; table.rowHeight = 25
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true;
        scroll.borderType = .bezelBorder
        if custom {
            table.style = .plain
            table.usesAlternatingRowBackgroundColors = false
            table.rowHeight = scene == .checksums ? 41 : scene == .duplicates ? 44 : 38
            table.backgroundColor = Theme.viewBackground
            // AppKit's uniform distribution narrows long digests to the width of the algorithm.
            // Keep compact controls stable and give spare width to the content column.
            table.columnAutoresizingStyle = .noColumnAutoresizing
            table.intercellSpacing = NSSize(width: Tokens.Space.m, height: Tokens.Space.xxs)
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            for column in table.tableColumns {
                let key = column.identifier.rawValue
                let flexible: Bool
                let preferred: CGFloat
                switch scene {
                case .checksums:
                    flexible = key == "digest"
                    preferred = ["path": 300, "algorithm": 142, "digest": 620][key] ?? column.width
                    if flexible { column.minWidth = 500 }
                case .duplicates:
                    flexible = key == "path"
                    preferred = ["marked": 64, "group": 72, "path": 420, "size": 145, "sharing": 245][key] ?? column.width
                case .usage:
                    flexible = key == "name"
                    preferred = ["name": 340, "logical": 215, "allocated": 245, "files": 215][key] ?? column.width
                case .standard:
                    flexible = true
                    preferred = column.width
                }
                column.resizingMask = flexible ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
                column.width = preferred
                if ["logical", "allocated", "files", "size"].contains(key) { column.headerCell.alignment = .right }
                if ["group", "marked"].contains(key) { column.headerCell.alignment = .center }
            }
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        }
        stack.addArrangedSubview(scroll)
        // Over the list, not in it: a scroll view lays out only its own parts.
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        stack.addSubview(emptyState, positioned: .above, relativeTo: scroll)
        NSLayoutConstraint.activate([
            emptyState.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: scroll.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
        ])
        emptyState.show(nil)
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        // One footer line, secondary (UI-10).
        status.isSelectable = true; status.maximumNumberOfLines = 4; status.font = Tokens.font(.callout)
        status.textColor = Theme.windowTextInactive
        errorsButton.handler = { [weak self] _ in self?.showErrors() }; errorsButton.isHidden = true
        let footer = NSStackView(views: [status, errorsButton]); footer.alignment = .firstBaseline; footer.spacing = Tokens.Space.s
        stack.addArrangedSubview(footer); footer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        w.minSize = NSSize(width: 860, height: 500); w.center()
    }
    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) { cancellation.cancel() }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard drawsUtilityChrome else { return nil }
        let id = NSUserInterfaceItemIdentifier("utilityResultRow")
        let view = tableView.makeView(withIdentifier: id, owner: nil) as? UtilityResultRow ?? UtilityResultRow()
        view.identifier = id
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let key = column?.identifier.rawValue, let index = keys.firstIndex(of: key),
            rows[row].indices.contains(index)
        else { return nil }
        let source = rows[row][index]
        let label = NSTextField(labelWithString: key == "path" ? displayPath(source) : source); label.lineBreakMode = .byTruncatingMiddle
        label.font =
            key == "digest"
            ? .monospacedSystemFont(ofSize: FontSize.small, weight: .regular) : .systemFont(ofSize: FontSize.callout)
        label.toolTip = source; label.isSelectable = true
        guard drawsUtilityChrome else { return label }
        if key == "path" { label.setAccessibilityLabel(source) }
        label.font = key == "digest" ? .monospacedSystemFont(ofSize: FontSize.callout, weight: .regular) : Tokens.font(.body)
        if ["logical", "allocated", "files", "size"].contains(key) { label.alignment = .right }
        if key == "group" { label.alignment = .center }
        let cell = NSTableCellView()
        cell.textField = label
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        var leading = cell.leadingAnchor
        if key == "path" || key == "name" {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            image.imageScaling = .scaleProportionallyUpOrDown
            let url = fileURLForRow(row) ?? URL(fileURLWithPath: source)
            image.image = Icons.shared.image(
                for: FileItem(url: url, name: url.lastPathComponent, isDirectory: isDirectoryRow(row)),
                size: 26)
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor), image.widthAnchor.constraint(equalToConstant: 26),
                image.heightAnchor.constraint(equalToConstant: 26), image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            leading = image.trailingAnchor
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leading, constant: cell.imageView == nil ? 0 : Tokens.Space.m),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
    func isDirectoryRow(_ row: Int) -> Bool { false }
    func fileURLForRow(_ row: Int) -> URL? { nil }

    /// Keep a single control for keyboard navigation, validation, mouse and accessibility.
    func addTool(_ control: NSButton, _ symbol: String, _ width: CGFloat) {
        guard let root = window?.contentView as? UtilityCanvas else { toolbar.addArrangedSubview(control); return }
        let capsule = GlassGroup()
        if !(control is NSPopUpButton) {
            control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            control.imagePosition = .imageLeading
        }
        control.isBordered = false
        control.font = Tokens.font(.body, weight: .medium)
        control.toolTip = control.title
        if !(control is NSPopUpButton) { control.setAccessibilityLabel(control.title) }
        capsule.content.addSubview(control)
        control.autoresizingMask = [.width, .height]
        capsule.frame = CGRect(x: 0, y: 0, width: width, height: 36)
        capsule.content.frame = capsule.bounds
        control.frame = capsule.bounds.insetBy(dx: 6, dy: 3)
        root.addSubview(capsule)
        root.tools.append((capsule, control, width))
        root.needsLayout = true
    }
    /// Shows `emptyListState` while the table has no rows and nothing runs.
    func updateEmptyState() { emptyState.show(rows.isEmpty && !busy ? emptyListState : nil) }

    /// Work started or ended: the progress row shows only meanwhile.
    private func setBusy(_ on: Bool) {
        busy = on
        progressRow.isHidden = !on
        if on { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        cancelButton.isEnabled = on
        updateEmptyState()
        workChanged()
    }

    /// Called when work starts or ends (a toolbar to re-validate).
    func workChanged() {}

    func showErrors() {
        let alert = NSAlert(); alert.messageText = errors.isEmpty ? "No scan errors" : "\(errors.count) scan errors"
        alert.informativeText = errors.prefix(20).joined(separator: "\n"); alert.runSheet(for: window) { _ in }
    }
    func perform<T>(_ work: @escaping (DiskCancellation, @escaping (DiskProgress) -> Void) throws -> T, done: @escaping (T) -> Void) {
        cancellation.cancel(); let token = DiskCancellation(); cancellation = token
        setBusy(true); status.stringValue = "Working…"
        let throttle = NSLock(); var last = Date.distantPast
        let report: (DiskProgress) -> Void = { [weak self] update in
            guard
                throttle.withLock({
                    if Date().timeIntervalSince(last) < 0.1 { return false }; last = Date(); return true
                })
            else { return }
            DispatchQueue.main.async {
                guard let self, self.cancellation === token, !token.isCancelled else { return }
                self.status.stringValue = "\(update.files.formatted()) items · \(FileFormat.size(update.bytes)) processed · \(update.path)"
            }
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let result = try work(token, report)
                DispatchQueue.main.async {
                    guard let self, self.cancellation === token else { return }
                    self.setBusy(false)
                    if token.isCancelled { self.status.stringValue = "Cancelled"; return }
                    done(result)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.cancellation === token else { return }
                    self.setBusy(false)
                    self.status.stringValue = error is CancellationError ? "Cancelled" : error.localizedDescription
                }
            }
        }
    }
    /// A line of help above the footer; `details` (the fine print) shows as its tooltip.
    func note(_ text: String, details: String? = nil, action: NSButton? = nil) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = Theme.windowTextInactive; label.font = .systemFont(ofSize: FontSize.callout)
        label.toolTip = details
        let row: NSView
        if let action {
            let group = NSStackView(views: [label, action])
            group.spacing = Tokens.Space.m
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row = group
        } else {
            row = label
        }
        stack.insertArrangedSubview(row, at: stack.arrangedSubviews.count - 1)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
}

private final class UtilityCanvas: NSView {
    var tools: [(GlassGroup, NSButton, CGFloat)] = []
    var hasField = false
    var hasSystemToolbar = false
    var title = ""
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let wanted = tools.reduce(CGFloat.zero) { $0 + $1.2 + 12 }
        let compact = wanted + min(365, 120 + CGFloat(title.count) * 9) > bounds.width
        var x = bounds.width - 22
        for (capsule, button, width) in tools.reversed() {
            let symbolOnly = compact && !(button is NSPopUpButton) && button.image != nil
            let position: NSControl.ImagePosition = symbolOnly ? .imageOnly : .imageLeading
            if !(button is NSPopUpButton), button.imagePosition != position { button.imagePosition = position }
            let w: CGFloat = symbolOnly ? 42 : width
            x -= w
            capsule.frame = NSRect(x: x, y: 13, width: w, height: 36)
            x -= 12
        }
        needsDisplay = true
    }
    override func draw(_ dirty: NSRect) {
        DesignStyle.drawBackdrop(in: bounds)
        if !hasSystemToolbar {
            let width = max(0, (tools.first?.0.frame.minX ?? bounds.width) - 110)
            let text = NSMutableParagraphStyle(); text.lineBreakMode = .byTruncatingTail
            (title as NSString).draw(
                in: NSRect(x: 97, y: 20, width: width, height: 25),
                withAttributes: [.font: DesignStyle.font(size: 18, weight: .semibold), .foregroundColor: Theme.windowText, .paragraphStyle: text])
        }
        let y: CGFloat = hasField ? 109 : 62
        let r = DesignStyle.metric("paneRadius", Tokens.Radius.sheet)
        Theme.viewBackground.setFill()
        NSBezierPath(roundedRect: NSRect(x: 10, y: y, width: bounds.width - 20, height: bounds.height - y - 10), xRadius: r, yRadius: r).fill()
        Theme.hairline.setFill()
        NSRect(x: 23, y: bounds.height - 50, width: bounds.width - 46, height: 1).fill()
    }
}

private final class UtilityResultRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard DesignStyle.current != nil, selectionHighlightStyle != .none else { super.drawSelection(in: dirtyRect); return }
        DesignStyle.drawSelection(in: bounds.insetBy(dx: 0, dy: 1), radius: Tokens.Radius.medium)
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSelected && DesignStyle.current != nil && DesignStyle.option("selection", "solid") != "outline"
            ? .emphasized : super.interiorBackgroundStyle
    }
}

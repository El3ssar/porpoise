import AppKit
import PorpoiseCore
import PorpoiseServices

final class AppCleanupWindow: DiskUtilityWindow {
    private let applications: [URL]
    private let catalogRoots: [URL]
    private var review: CleanupReview?
    /// Enabled rows come first. The review and the verified snapshots retain their original ordering.
    private var displayed: [CleanupCandidate] = []
    private var snapshots: (originals: ReviewedTrash.Items, candidates: ReviewedTrash.Items)?
    private var marked = Set<URL>()
    private var completion: ((ReviewedTrash?) -> Void)?
    private let trashButton = EntryButton(title: "Move to Trash", target: nil, action: nil)

    init(
        applications: [URL], originals: [URL], libraries: [URL], catalogRoots: [URL],
        displayHome: URL = FileManager.default.homeDirectoryForCurrentUser, completion: @escaping (ReviewedTrash?) -> Void
    ) {
        self.applications = applications; self.catalogRoots = catalogRoots; self.completion = completion
        super.init(
            title: "Application Cleanup",
            columns: [
                ("mark", "Trash", 50), ("path", "Related File", 370), ("size", "Size", 78), ("reason", "Why It Matches", 268),
            ])
        let names = originals.prefix(5).map(\.lastPathComponent).joined(separator: ", ")
        let more = originals.count > 5 ? " and \(originals.count - 5) more items" : ""
        let heading = NSTextField(wrappingLabelWithString: "Move \(names)\(more) to Trash. Select any related files to include.")
        heading.font = Tokens.font(.title3, weight: .medium)
        heading.textColor = Theme.windowText
        toolbar.addArrangedSubview(heading)
        toolbar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        heading.widthAnchor.constraint(equalTo: toolbar.widthAnchor).isActive = true
        heading.maximumNumberOfLines = 3
        let guidance = NSTextField(wrappingLabelWithString: "Related files start unchecked. Shared or uncertain data is kept.")
        guidance.textColor = Theme.windowTextInactive
        guidance.font = Tokens.font(.body)
        stack.insertArrangedSubview(guidance, at: 1)
        guidance.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let cancel = EntryButton(title: "Cancel", target: self, action: #selector(cancelReview))
        cancel.keyEquivalent = "\u{1b}"
        trashButton.isPrimaryAction = true
        trashButton.target = self
        trashButton.action = #selector(accept)
        trashButton.isEnabled = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancel, trashButton])
        buttons.spacing = Tokens.Space.s
        stack.addArrangedSubview(buttons)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 91).isActive = true
        trashButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        configureReviewWindow()
        cancelButton.handler = { [weak self] _ in self?.finish(nil) }
        cancelButton.title = "Cancel Scan"; cancelButton.isHidden = true
        let installedURLs = runningAndSelected()
        perform({ [applications] token, progress in
            let originalItems = try ReviewedTrash.Items(originals, cancellation: token)
            let catalog = AppCleanupScanner.catalog(roots: catalogRoots, including: installedURLs, cancellation: token)
            let paths = Set(applications.map { $0.standardizedFileURL.path })
            let selected = catalog.applications.filter { paths.contains($0.url.standardizedFileURL.path) }
            let review = AppCleanupScanner.scan(
                applications: selected, installed: catalog, libraries: libraries, cancellation: token, progress: progress)
            let candidates = try ReviewedTrash.Items(review.candidates.filter(\.canRemove).map(\.url), cancellation: token)
            return (review, originalItems, candidates)
        }) { [weak self] result in
            guard let self else { return }
            let (review, originals, candidates) = result
            self.snapshots = (originals, candidates)
            self.review = review; self.errors = review.errors
            let prefix = displayHome.path + "/"
            self.displayed = review.candidates.filter(\.canRemove) + review.candidates.filter { !$0.canRemove }
            self.rows = self.displayed.map { item in
                let path = item.url.path
                let short = path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
                let reason = review.applications.count == 1 && item.reason.hasPrefix("Bundle identifier:") ? "Matches bundle identifier" : item.reason
                return ["", short, FileFormat.size(item.bytes), item.canRemove ? reason : "Kept — ownership uncertain"]
            }
            self.table.reloadData(); self.trashButton.isEnabled = true
            self.progress.superview?.isHidden = true
            self.window?.layoutIfNeeded()
            self.table.sizeLastColumnToFit()
            self.status.stringValue =
                "\(review.candidates.count) related files found. Each item is checked again before moving to Trash."
                + (review.groupOwnershipComplete ? "" : " Group containers with unverifiable ownership are kept.")
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    private func configureReviewWindow() {
        guard let window, let content = window.contentView else { return }
        let icon = NSImageView(image: NSImage(systemSymbolName: "trash", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: Tokens.FontSize.title - 1, weight: .regular)
        icon.contentTintColor = Theme.accent
        let title = NSTextField(labelWithString: window.title)
        title.font = DesignStyle.font(size: Tokens.FontSize.title2 + 1, weight: .semibold)
        title.textColor = Theme.windowText
        let header = NSStackView(views: [icon, title])
        header.spacing = Tokens.Space.m
        stack.insertArrangedSubview(header, at: 0)
        stack.setCustomSpacing(Tokens.Space.xxl, after: header)
        stack.setCustomSpacing(Tokens.Space.s, after: toolbar)
        stack.spacing = Tokens.Space.xl
        table.style = .fullWidth
        table.intercellSpacing = NSSize(width: Tokens.Space.xs, height: Tokens.Space.xxs)
        table.usesAlternatingRowBackgroundColors = false
        table.rowHeight = DesignStyle.metric("rowHeight", 35)
        table.backgroundColor = Theme.viewBackground
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (column, minimum) in zip(table.tableColumns, [50, 365, 76, 195] as [CGFloat]) {
            column.minWidth = minimum
            column.width = minimum
        }
        if let scroll = table.enclosingScrollView {
            scroll.borderType = .noBorder
            scroll.autohidesScrollers = true
            scroll.wantsLayer = true
            scroll.layer?.masksToBounds = true
            Theme.whenChanged(scroll) { [weak scroll] in
                scroll?.layer?.cornerRadius = Tokens.Radius.card
                scroll?.layer?.borderWidth = DesignStyle.metric("borderWidth", 1)
                scroll?.layer?.borderColor = Theme.frame.cgColor
            }
        }
        if DesignStyle.current != nil {
            table.headerView?.frame.size.height = 36
            for column in table.tableColumns {
                column.headerCell = CleanupHeader(textCell: column.title)
                if column.identifier.rawValue == "mark" { column.headerCell.alignment = .center }
            }
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = true
            }
            window.isMovableByWindowBackground = true
            let surface = EntrySurface(frame: content.bounds)
            surface.autoresizingMask = [.width, .height]
            content.addSubview(surface, positioned: .below, relativeTo: stack)
            for constraint in content.constraints where constraint.firstItem === stack && constraint.secondItem === content {
                constraint.constant = constraint.constant.sign == .minus ? -28 : 28
            }
        }
        window.minSize = NSSize(width: 720, height: 416)
        window.setContentSize(NSSize(width: 840, height: 416))
        window.center()
    }

    @objc private func cancelReview() { finish(nil) }

    override func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard column?.identifier.rawValue == "mark", displayed.indices.contains(row) else {
            let view = super.tableView(tableView, viewFor: column, row: row)
            if let label = view as? NSTextField, let key = column?.identifier.rawValue, displayed.indices.contains(row) {
                let item = displayed[row]
                label.textColor = key == "path" ? Theme.viewText : Theme.viewTextInactive
                label.font = DesignStyle.font(size: DesignStyle.metric("metadataSize", Tokens.FontSize.callout))
                if key == "path" { label.toolTip = item.url.path; label.setAccessibilityLabel(item.url.path) }
                if key == "reason", item.canRemove { label.toolTip = item.reason; label.setAccessibilityLabel(item.reason) }
            }
            guard let label = view as? NSTextField else { return view }
            let cell = NSTableCellView()
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
        let item = displayed[row]
        let check = ClosureButton(checkboxWithTitle: "") { [weak self] sender in
            guard let self, !self.busy, item.canRemove else { return }
            if sender.state == .on { self.marked.insert(item.url) } else { self.marked.remove(item.url) }
            self.trashButton.title = self.marked.isEmpty ? "Move to Trash" : "Move to Trash with \(self.marked.count) Related Files"
        }
        check.state = marked.contains(item.url) ? .on : .off; check.isEnabled = !busy && item.canRemove
        check.setAccessibilityLabel("Include \(item.url.lastPathComponent)"); return check
    }
    override func workChanged() {
        trashButton.isEnabled = review != nil && !busy
        table.reloadData()
    }
    @objc private func accept() {
        guard let review, let snapshots, !busy else { return }
        // The worker requests a fresh inventory for every related item. Capture
        // immutable inputs only, since the review window closes before dispatch.
        let testing = Settings.isTesting
        perform({ [catalogRoots, marked, applications] _, _ in
            try ReviewedTrash.cleanup(
                originals: snapshots.originals, candidates: snapshots.candidates,
                review: review, selected: marked,
                running: {
                    if testing { return [] }
                    return DispatchQueue.main.sync {
                        NSWorkspace.shared.runningApplications.compactMap(\.bundleURL).filter { $0.pathExtension.lowercased() == "app" }
                    }
                }
            ) { token, running in
                AppCleanupScanner.catalog(roots: catalogRoots, including: applications + running, cancellation: token)
            }
        }) { [weak self] review in self?.finish(review) }
    }
    private func runningAndSelected() -> [URL] {
        if Settings.isTesting { return applications }
        return applications + NSWorkspace.shared.runningApplications.compactMap(\.bundleURL).filter { $0.pathExtension.lowercased() == "app" }
    }
    private func finish(_ urls: ReviewedTrash?) {
        let done = completion; completion = nil; cancellation.cancel(); close(); done?(urls)
    }
    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        let done = completion; completion = nil; done?(nil)
    }
}

/// Keep the native table's columns, resize handles, and accessibility hierarchy.
private final class CleanupHeader: NSTableHeaderCell {
    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        Theme.viewBackground.setFill()
        frame.fill()
        let text = NSAttributedString(
            string: stringValue,
            attributes: [
                .font: Tokens.font(.callout, weight: .medium), .foregroundColor: Theme.viewTextInactive,
            ])
        let size = text.size()
        let x = alignment == .center ? frame.midX - size.width / 2 : frame.minX + Tokens.Space.xs
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: frame).addClip()
        text.draw(at: CGPoint(x: x, y: frame.midY - size.height / 2))
        NSGraphicsContext.restoreGraphicsState()
        Theme.frame.setFill()
        CGRect(x: frame.minX, y: frame.maxY - 1, width: frame.width, height: 1).fill()
    }
}

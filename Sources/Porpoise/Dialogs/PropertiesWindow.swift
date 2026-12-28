import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

private final class PropertiesDocument: NSView {
    // The local inspector's cards grow with optional fields and long metadata.
    func card(from top: CGFloat, to bottom: CGFloat) {
        let surface = CommandDialogCard(frame: NSRect(x: 0, y: bottom, width: bounds.width, height: top - bottom))
        surface.autoresizingMask = [.width, .minYMargin]
        addSubview(surface, positioned: .below, relativeTo: nil)
    }
}

/// KPropertiesDialog.
final class PropertiesWindow: SecondaryWindowController, NSTextFieldDelegate {
    private let urls: [URL]
    private let knownItems: [FileItem]
    private(set) var localItems: [FileItem] = []
    private var localInformation: LocalInformation?
    private let informationCancellation = DiskCancellation()
    private let informationQueue = DispatchQueue(label: "app.porpoise.properties-info", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var pageSelector: NSView?
    private struct LocalInformation: Sendable {
        let items: [FileItem]
        let locked: Bool
        let hiddenExtension: Bool
        let comment: String
        let freeSpace: (available: String, detail: String)?
    }
    private var nameField: NSTextField?
    var itemRenaming = ItemRenaming()
    private var renaming = false
    private var renamedURL: URL?
    private let showingHidden: Bool
    let sizeLabel = NSTextField(labelWithString: "Calculating…")
    private var closeObserver: NSObjectProtocol?
    private var thumbnailObserver: NSObjectProtocol?
    /// Set when the window closes, so the background size count stops early.
    var sizeCount = DiskCancellation()
    let sizeQueue = DispatchQueue(label: "app.porpoise.properties-size", qos: .userInitiated, autoreleaseFrequency: .workItem)
    lazy var recalculateButton = NSButton(title: "Recalculate", target: self, action: #selector(recalculate(_:)))

    /// Local files, and one cloud item (Google Drive: its sharing instead of permissions). Other remote and virtual
    /// locations (sftp://, recent:/…) have no local path to inspect. `items`: what the view knows about them.
    static func show(urls: [URL], items: [FileItem] = [], showingHidden: Bool = false, owner: NSWindow? = nil) {
        if let cloud = urls.first(where: PlacesModel.isCloud) {
            PropertiesWindow(cloud: cloud, item: items.first { $0.url == cloud }).present(over: owner)
            return
        }
        let urls = urls.filter(\.isFileURL)
        guard !urls.isEmpty else { NSSound.beep(); return }
        PropertiesWindow(urls: urls, items: items, showingHidden: showingHidden).present(over: owner)
    }

    /// The cloud item shown (nil: local items).
    let cloudItem: (url: URL, item: FileItem?)?

    convenience init(cloud url: URL, item: FileItem?) { self.init(urls: [url], cloud: (url, item)) }

    init(urls: [URL], cloud: (url: URL, item: FileItem?)? = nil, items: [FileItem] = [], showingHidden: Bool = false) {
        self.urls = urls
        self.showingHidden = showingHidden
        knownItems = items
        cloudItem = cloud
        let size = NSSize(width: 514, height: cloud == nil ? 630 : 710)
        let w = PropertiesPanel(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        w.titlebarAppearsTransparent = true
        w.contentView = CommandDialogSurface(frame: CGRect(origin: .zero, size: size))
        w.contentMinSize = NSSize(width: 480, height: size.height)
        w.backgroundColor = Theme.windowBackground
        w.isReleasedWhenClosed = false
        super.init(window: w)
        let name = cloud.map { $0.item?.name ?? $0.url.folderName } ?? urls[0].lastPathComponent
        w.title = urls.count == 1 ? "Properties for \(name)" : "Properties for \(urls.count) items"
        build()
        w.center()
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sizeCount.cancel()
            self.informationCancellation.cancel()
            if self.cloudItem == nil { self.commitComment() }
            if let o = self.closeObserver { NotificationCenter.default.removeObserver(o) }
            if let o = self.thumbnailObserver { NotificationCenter.default.removeObserver(o) }
        }
        w.cancelNameEditing = { [weak self] in self?.cancelNameEditing() }
        if cloud == nil { readLocalInformation() }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { informationCancellation.cancel() }

    private var pages: [NSView] = []

    /// Read missing file metadata and volume information on a private queue. The window already exists, with
    /// a loading page; large selections do not make its initializer stat every path before it can appear.
    private func readLocalInformation() {
        let urls = urls, known = knownItems, cancellation = informationCancellation
        informationQueue.async { [weak self] in
            let byURL = Dictionary(known.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            var items: [FileItem] = []
            for url in urls {
                guard !cancellation.isCancelled else { return }
                let item = byURL[url] ?? autoreleasepool { FileItem.load(url) }
                if let item { items.append(item) }
            }
            guard !cancellation.isCancelled else { return }
            let locked = urls.allSatisfy { url in
                !cancellation.isCancelled && (try? url.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable) == true
            }
            let single = urls.count == 1
            let hidden = single && (try? urls[0].resourceValues(forKeys: [.hasHiddenExtensionKey]).hasHiddenExtension) == true
            let comment = single ? FinderComment.read(urls[0]) : ""
            var freeSpace: (available: String, detail: String)?
            if single, let volume = try? urls[0].resourceValues(forKeys: [.volumeURLKey]).volume,
                let space = StorageCapacity.volume(at: volume)
            {
                let name = (try? volume.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? volume.lastPathComponent
                let available = FileFormat.size(space.free)
                freeSpace = (available, "\(available) free of \(FileFormat.size(space.total)) on “\(name)”")
            }
            let information = LocalInformation(items: items, locked: locked, hiddenExtension: hidden, comment: comment, freeSpace: freeSpace)
            DispatchQueue.main.async { [weak self] in
                guard let self, !cancellation.isCancelled else { return }
                self.localInformation = information
                self.localItems = information.items
                self.build()
            }
        }
    }

    private func build() {
        guard let content = window?.contentView else { return }
        pages.forEach { $0.removeFromSuperview() }
        pageSelector?.removeFromSuperview()
        // Cloud items: one General page; Unix permissions mean nothing there, sharing is shown instead.
        let ready = cloudItem != nil || localInformation != nil
        let single = urls.count == 1 && cloudItem == nil && ready
        if let cloudItem {
            pages = [cloudGeneralView(cloudItem.url, item: cloudItem.item)]
        } else if ready {
            pages = [generalView()] + (single ? [permissionsView()] : [])
        } else {
            let loading = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
            let label = label("Reading file information…")
            label.frame = CGRect(x: 20, y: 530, width: 360, height: 30)
            loading.addSubview(label)
            pages = [loading]
        }
        let seg = NSSegmentedControl(
            labels: single ? ["General", "Permissions"] : ["General"], trackingMode: .selectOne,
            target: self, action: #selector(switchPage(_:)))
        seg.selectedSegment = 0
        seg.controlSize = .large
        seg.segmentStyle = .rounded
        seg.sizeToFit()
        seg.frame = CGRect(x: (content.bounds.width - 260) / 2, y: content.bounds.height - 83, width: 260, height: 32)
        seg.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        content.addSubview(seg)
        pageSelector = seg
        for (i, p) in pages.enumerated() {
            p.frame = CGRect(x: 20, y: 16, width: content.bounds.width - 40, height: seg.frame.minY - 33)
            p.autoresizingMask = [.width, .height]
            p.isHidden = i != 0
            content.addSubview(p)
            if let scroll = p as? NSScrollView, let document = scroll.documentView {
                document.frame.size.width = scroll.contentSize.width
                document.scroll(NSPoint(x: 0, y: max(0, document.bounds.height - scroll.contentSize.height)))
            }
        }
        // Async pages can arrive after the window became key, after the normal theme hook already ran.
        if let window { Theme.dressIfThemed(window) }
    }

    @objc private func switchPage(_ s: NSSegmentedControl) {
        for (i, p) in pages.enumerated() { p.isHidden = i != s.selectedSegment }
    }

    func row(_ k: String, _ v: NSView, y: inout CGFloat, in view: NSView) {
        let grouped = view is PropertiesDocument
        let inset: CGFloat = grouped ? 17 : 0
        let l = NSTextField(labelWithString: grouped && k.hasSuffix(":") ? String(k.dropLast()) : k)
        l.alignment = grouped ? .left : .right
        l.textColor = Theme.windowTextInactive
        l.font = DesignStyle.font(size: grouped ? DesignStyle.metric("metadataSize", Tokens.FontSize.callout) : Tokens.FontSize.body)
        let valueWidth = view.bounds.width - inset * 2 - 110 - Tokens.Space.s
        var h = max(v.frame.height, 20)
        if let t = v as? NSTextField, t.maximumNumberOfLines != 1 {
            t.preferredMaxLayoutWidth = valueWidth
            h = max(h, ceil(t.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: valueWidth, height: 400)).height ?? 20))
        }
        let container = NSView(frame: CGRect(x: inset, y: y - h + 18, width: view.bounds.width - inset * 2, height: h))
        container.autoresizingMask = [.width, .minYMargin]
        for child in [l, v] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        // The label sits on the value's first baseline (a field, a pop-up, a checkbox, wrapped text), or on its middle
        // when it has no text (the tag dots), as System Settings lines up its rows.
        let alignment =
            v is NSControl
            ? l.firstBaselineAnchor.constraint(equalTo: v.firstBaselineAnchor) : l.centerYAnchor.constraint(equalTo: v.centerYAnchor)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            l.widthAnchor.constraint(equalToConstant: 110),
            alignment,
            l.heightAnchor.constraint(equalToConstant: 18),
            v.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: Tokens.Space.s),
            v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.topAnchor),
            v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view.addSubview(container)
        y -= h + (grouped ? 5 : 8)
    }

    func label(_ s: String) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: s)
        f.isSelectable = true
        f.textColor = Theme.windowText
        f.font = .systemFont(ofSize: Tokens.FontSize.body)
        f.toolTip = s
        return f
    }

    private func pathLabel(_ path: String) -> NSTextField {
        let f = label(path)
        f.maximumNumberOfLines = 1
        f.lineBreakMode = .byTruncatingMiddle
        return f
    }

    /// The item's own picture (a photo, a PDF page), as Finder's Get Info shows it, once Thumbnails has made it.
    private func showThumbnail(of item: FileItem, in view: PreviewImageView) {
        guard Thumbnails.wantsPreview(item) else { return }
        if let image = Thumbnails.shared.thumbnail(for: item, size: 128, exact: true) {
            view.image = image
            view.isPicture = true
            return
        }
        thumbnailObserver = NotificationCenter.default.addObserver(forName: Thumbnails.ready, object: nil, queue: .main) {
            [weak self, weak view] n in
            guard (n.object as? URL) == item.url, let view, let image = Thumbnails.shared.thumbnail(for: item, size: 128, exact: true)
            else { return }
            view.image = image
            view.isPicture = true
            if let o = self?.thumbnailObserver { NotificationCenter.default.removeObserver(o) }
            self?.thumbnailObserver = nil
        }
    }

    private func generalView() -> NSView {
        let v = PropertiesDocument(frame: CGRect(x: 0, y: 0, width: 474, height: 800))
        var top = v.bounds.height
        let items = localItems
        let icon = PreviewImageView(frame: CGRect(x: 17, y: top - 88, width: 108, height: 72))
        icon.autoresizingMask = [.minYMargin]
        icon.image = items.count == 1 ? Icons.shared.image(for: items[0], size: 72) : Icons.shared.image("document-multiple", size: 72)
        v.addSubview(icon)
        let heading: NSTextField
        if items.count == 1 {
            let item = items[0]
            showThumbnail(of: item, in: icon)
            heading = NSTextField(string: item.name)
            heading.controlSize = .large; heading.bezelStyle = .roundedBezel
            heading.setAccessibilityLabel("Name")
            heading.delegate = self
            nameField = heading
            let type = pathLabel(item.typeDescription)
            type.textColor = Theme.windowTextInactive
            type.frame = CGRect(x: 145, y: top - 82, width: 312, height: 20)
            type.autoresizingMask = [.width, .minYMargin]
            v.addSubview(type)
        } else {
            heading = label("\(items.count) items")
        }
        heading.frame = CGRect(x: 142, y: top - 54, width: 315, height: 32)
        heading.autoresizingMask = [.width, .minYMargin]
        v.addSubview(heading)
        let separator = NSBox(frame: CGRect(x: 17, y: top - 105, width: 440, height: 1))
        separator.boxType = .separator
        separator.autoresizingMask = [.width, .minYMargin]
        v.addSubview(separator)
        var y = top - 132
        if items.count == 1 {
            let it = items[0]
            if let mime = it.mimeType { row("MIME type:", pathLabel(mime), y: &y, in: v) }
            let folder = it.url.deletingLastPathComponent().path
            let location = pathLabel((folder as NSString).abbreviatingWithTildeInPath)
            location.toolTip = folder
            row("Location:", location, y: &y, in: v)
            if let l = it.linkDestination { row("Points to:", pathLabel(l), y: &y, in: v) }
        }
        // Two lines only when there is a second to show (file and subfolder counts: a folder, or several items); a
        // file's size is one line, and a two-line row left a 44 pt gap before Free space.
        let twoLines = items.count > 1 || items.contains(where: \.isDirectory)
        let sizeRow = NSView(frame: CGRect(x: 0, y: 0, width: 282, height: twoLines ? 44 : 22))
        sizeLabel.font = .systemFont(ofSize: Tokens.FontSize.body)
        sizeLabel.textColor = Theme.windowText
        sizeLabel.maximumNumberOfLines = twoLines ? 2 : 1
        sizeLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.isSelectable = true
        sizeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        recalculateButton.controlSize = .small
        recalculateButton.font = .systemFont(ofSize: Tokens.FontSize.small)
        recalculateButton.bezelStyle = .rounded
        for child in [sizeLabel, recalculateButton] {
            child.translatesAutoresizingMaskIntoConstraints = false
            sizeRow.addSubview(child)
        }
        NSLayoutConstraint.activate([
            sizeLabel.leadingAnchor.constraint(equalTo: sizeRow.leadingAnchor),
            sizeLabel.topAnchor.constraint(equalTo: sizeRow.topAnchor),
            sizeLabel.bottomAnchor.constraint(equalTo: sizeRow.bottomAnchor),
            recalculateButton.leadingAnchor.constraint(equalTo: sizeLabel.trailingAnchor, constant: 8),
            // A push button's bezel sits 1.5 pt further in than a popup's: this lines it up with Open with's (measured).
            recalculateButton.trailingAnchor.constraint(equalTo: sizeRow.trailingAnchor, constant: 1.5),
            recalculateButton.topAnchor.constraint(equalTo: sizeRow.topAnchor),
            recalculateButton.widthAnchor.constraint(equalToConstant: 86),
        ])
        row("Size:", sizeRow, y: &y, in: v)
        countSize()
        if let freeSpace = localInformation?.freeSpace {
            let available = pathLabel(freeSpace.available)
            available.toolTip = freeSpace.detail
            available.setAccessibilityHelp(freeSpace.detail)
            row("Free space:", available, y: &y, in: v)
        }
        v.card(from: top, to: y + 10)
        top = y - 2
        y = top - 30
        if items.count == 1 {
            let it = items[0]
            let beforeDates = y
            for (name, date) in [("Created:", it.creationDate), ("Modified:", it.modificationDate), ("Accessed:", it.accessDate)] {
                guard let date else { continue }
                row(name, label(FileFormat.longDate(date)), y: &y, in: v)
                y -= 4
            }
            if y != beforeDates {
                v.card(from: top, to: y + 15)
                top = y + 3
                y = top - 32
            }
            if !it.isBrowsableFolder && !it.isApplication && it.url.isFileURL {
                // Finder's "Open with" + "Change All…".
                let pop = NSPopUpButton(frame: CGRect(x: 0, y: 0, width: 270, height: 26), pullsDown: false)
                pop.controlSize = .large; pop.frame.size.height = 31
                let def = NSWorkspace.shared.urlForApplication(toOpen: it.url)
                openWithApps = NSWorkspace.shared.urlsForApplications(toOpen: it.url).filter { $0.lastPathComponent != "Finder.app" }
                for a in openWithApps {
                    pop.addItem(withTitle: FileManager.default.displayName(atPath: a.path).replacingOccurrences(of: ".app", with: ""))
                    let icon = NSWorkspace.shared.icon(forFile: a.path); icon.size = NSSize(width: 16, height: 16)
                    pop.lastItem?.image = icon
                }
                if let d = def, let i = openWithApps.firstIndex(of: d) { pop.selectItem(at: i) }
                pop.target = self
                pop.action = #selector(openWithChanged(_:))
                if !openWithApps.isEmpty { row("Open with:", pop, y: &y, in: v) }
            }
        }
        if items.allSatisfy({ $0.url.isFileURL }) {
            y -= 4
            let tags = TagDotsView.view(for: urls) { [weak self] tag in self?.toggleTag(tag) }
            tags.frame.size = CGSize(width: 230, height: 30)
            row("Tags:", tags, y: &y, in: v)
            let locked = NSButton(checkboxWithTitle: "Locked", target: self, action: #selector(lockedChanged(_:)))
            locked.toolTip = "Prevents the item from being changed, renamed or moved to the Trash (Finder's Locked flag)"
            locked.state = localInformation?.locked == true ? .on : .off
            locked.frame.size = CGSize(width: 240, height: 20)
            let flags = NSStackView(views: [locked]); flags.spacing = Tokens.Space.xl
            if items.count == 1 && !items[0].isBrowsableFolder && !items[0].fileExtension.isEmpty {
                let hide = NSButton(checkboxWithTitle: "Hide extension", target: self, action: #selector(hideExtChanged(_:)))
                hide.state = localInformation?.hiddenExtension == true ? .on : .off
                hide.frame.size = CGSize(width: 240, height: 20)
                flags.addArrangedSubview(hide)
            }
            if items.count == 1 {
                let c = NSTextField(string: localInformation?.comment ?? "")
                c.placeholderString = "Add comments"
                c.setAccessibilityLabel("Comments")
                c.controlSize = .large; c.bezelStyle = .roundedBezel
                c.frame.size = CGSize(width: 270, height: 31)
                c.target = self
                c.action = #selector(commentChanged(_:))
                commentField = c
                row("Comments:", c, y: &y, in: v)
            }
            flags.addArrangedSubview(NSView())
            flags.frame.size = CGSize(width: 320, height: 22)
            row("", flags, y: &y, in: v)
            v.card(from: top, to: y + 6)
        }
        v.frame.size.height = max(1, v.bounds.height - y - 6)
        v.autoresizingMask = .width
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 474, height: 514))
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.contentView.drawsBackground = false
        scroll.documentView = v
        return scroll
    }

    @objc private func recalculate(_ sender: Any?) {
        if let c = cloudItem { countCloudSize(c.url) } else { countSize() }
    }

    /// A private queue keeps filesystem work off both the main thread and GCD's shared worker pool.
    private func countSize() {
        sizeCount.cancel()
        let cancellation = DiskCancellation()
        sizeCount = cancellation
        let all = urls
        recalculateButton.isEnabled = false
        sizeLabel.stringValue = "Calculating…\n0 bytes, 0 items"
        sizeLabel.toolTip = sizeLabel.stringValue
        sizeQueue.async { [weak self] in
            let total = TreeMeasure.measure(all, cancellation: cancellation) { partial in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.sizeCount === cancellation, !cancellation.isCancelled else { return }
                    let text = "Calculating…\n\(FileFormat.size(partial.bytes)), \(partial.items.formatted()) items"
                    self.sizeLabel.stringValue = text
                    self.sizeLabel.toolTip = text
                }
            }
            guard let total else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sizeCount === cancellation, !cancellation.isCancelled else { return }
                let text = Self.sizeDescription(total, selectionCount: all.count)
                self.sizeLabel.stringValue = text
                self.sizeLabel.toolTip = text
                self.recalculateButton.isEnabled = true
            }
        }
    }

    /// A scan with unreadable descendants is a lower bound, not a complete smaller folder.
    static func sizeDescription(_ total: TreeMeasure.Progress, selectionCount: Int) -> String {
        let sub = max(0, total.folders - (selectionCount == 1 && total.folders > 0 ? 1 : 0))
        var text = (total.errors.isEmpty ? "" : "At least ") + "\(FileFormat.size(total.bytes)) (\(total.bytes.formatted()) bytes)"
        if total.folders > 0 || selectionCount > 1 {
            text += "\n\(total.files.formatted()) \(total.files == 1 ? "file" : "files"), \(sub.formatted()) \(sub == 1 ? "subfolder" : "subfolders")"
        }
        if !total.errors.isEmpty { text += " (some items couldn’t be read)" }
        return text
    }

    private func permissionsView() -> NSView {
        // As tall as the General page, rows from the top (not floating in the middle of the window).
        let v = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        guard let it = localItems.first else { return v }
        var y: CGFloat = 550
        let groups = [("Owner:", 6), ("Group:", 3), ("Others:", 0)]
        var popups: [NSPopUpButton] = []
        for (title, shift) in groups {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            let choices =
                it.isDirectory
                ? ["Forbidden", "Can View Content", "Can View & Modify Content"]
                : ["Forbidden", "Can Only View", "Can View & Modify"]
            popup.addItems(withTitles: choices)
            let bits = (it.posixPermissions >> shift) & 0o7
            popup.selectItem(at: bits & 0o2 != 0 ? 2 : (bits & 0o4 != 0 ? 1 : 0))
            popup.tag = shift
            popup.target = self
            popup.action = #selector(permChanged(_:))
            popup.frame.size = CGSize(width: 240, height: 26)
            row(title, popup, y: &y, in: v)
            popups.append(popup)
        }
        let exec = NSButton(
            checkboxWithTitle: it.isDirectory ? "Allow listing (execute)" : "Is executable", target: self, action: #selector(execChanged(_:)))
        exec.state = it.posixPermissions & 0o100 != 0 ? .on : .off
        exec.frame.size = CGSize(width: 240, height: 20)
        row("", exec, y: &y, in: v)
        y -= 10
        // Owner and group: as yourself when you may, else with an administrator's approval (Porpoise's helper).
        let attributes = try? FileManager.default.attributesOfItem(atPath: urls[0].path)
        let uid = (attributes?[.ownerAccountID] as? NSNumber)?.uint32Value, gid = (attributes?[.groupOwnerAccountID] as? NSNumber)?.uint32Value
        ownerPopup = Self.idPopup(Self.people(including: uid), selected: uid, action: #selector(ownerChanged(_:)), target: self)
        groupPopup = Self.idPopup(Self.groups(including: gid), selected: gid, action: #selector(ownerChanged(_:)), target: self)
        row("Owner:", ownerPopup!, y: &y, in: v)
        row("Group:", groupPopup!, y: &y, in: v)
        modeLabel.stringValue = Self.modeText(it)
        row("Mode:", modeLabel, y: &y, in: v)
        permControls = (popups, exec)
        return v
    }

    private static func modeText(_ it: FileItem) -> String {
        FileFormat.permissions(it.posixPermissions, isDirectory: it.isDirectory) + "  (\(String(it.posixPermissions & 0o777, radix: 8)))"
    }

    private lazy var modeLabel = label("")
    private var ownerPopup: NSPopUpButton?
    private var groupPopup: NSPopUpButton?

    /// The people who can own an item: root and everyone with a login (uid 501 and up), plus its current owner.
    static func people(including current: uid_t?) -> [(id: UInt32, name: String)] {
        var out: [(UInt32, String)] = [(0, "system (root)")]
        setpwent()
        while let pw = getpwent() {
            let name = String(cString: pw.pointee.pw_name)
            if pw.pointee.pw_uid >= 501, pw.pointee.pw_uid != uid_t(bitPattern: -2), !name.hasPrefix("_") { out.append((pw.pointee.pw_uid, name)) }
        }
        endpwent()
        if let current, !out.contains(where: { $0.0 == current }) {
            out.append((current, getpwuid(current).map { String(cString: $0.pointee.pw_name) } ?? "\(current)"))
        }
        return out.sorted { $0.0 == 0 || ($1.0 != 0 && $0.1.localizedStandardCompare($1.1) == .orderedAscending) }.map { (id: $0.0, name: $0.1) }
    }

    /// The groups an item can belong to: the ordinary ones (not the system's own "_…" and "com.apple.…"), plus its own.
    static func groups(including current: gid_t?) -> [(id: UInt32, name: String)] {
        var out: [(UInt32, String)] = []
        setgrent()
        while let gr = getgrent() {
            let name = String(cString: gr.pointee.gr_name)
            if !name.hasPrefix("_"), !name.hasPrefix("com.apple."), !out.contains(where: { $0.0 == gr.pointee.gr_gid }) {
                out.append((gr.pointee.gr_gid, name))
            }
        }
        endgrent()
        if let current, !out.contains(where: { $0.0 == current }) {
            out.append((current, getgrgid(current).map { String(cString: $0.pointee.gr_name) } ?? "\(current)"))
        }
        return out.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }.map { (id: $0.0, name: $0.1) }
    }

    private static func idPopup(_ ids: [(id: UInt32, name: String)], selected: UInt32?, action: Selector, target: AnyObject) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: CGRect(x: 0, y: 0, width: 240, height: 26), pullsDown: false)
        for (id, name) in ids {
            popup.addItem(withTitle: name)
            popup.lastItem?.tag = Int(id)
        }
        if let selected { popup.selectItem(withTag: Int(selected)) }
        popup.target = target
        popup.action = action
        return popup
    }

    /// chown, asking to authenticate when you may not (giving an item away, or one that isn't yours); then this page
    /// shows what the item really has.
    @objc private func ownerChanged(_ p: NSPopUpButton) {
        guard let owner = ownerPopup?.selectedItem?.tag, let group = groupPopup?.selectedItem?.tag else { return }
        let path = urls[0].path
        do {
            try FileManager.default.setAttributes([.ownerAccountID: owner, .groupOwnerAccountID: group], ofItemAtPath: path)
        } catch {
            FileOperationsController.shared.authorize(
                verb: "change the owner of", items: [urls[0]], commands: [["/usr/sbin/chown", "-h", "--", "\(owner):\(group)", path]], window: window)
        }
        refreshPermissions()
        FileOperationsController.notifyChanged(urls)
    }
    private var permControls: (popups: [NSPopUpButton], exec: NSButton?) = ([], nil)

    /// Shows the permissions the item really has now (after a change, or a cancelled/failed one).
    private func refreshPermissions() {
        guard let it = FileItem.load(urls[0]) else { return }
        modeLabel.stringValue = Self.modeText(it)
        for p in permControls.popups {
            let bits = (it.posixPermissions >> p.tag) & 0o7
            p.selectItem(at: bits & 0o2 != 0 ? 2 : (bits & 0o4 != 0 ? 1 : 0))
        }
        permControls.exec?.state = it.posixPermissions & 0o100 != 0 ? .on : .off
        let attributes = try? FileManager.default.attributesOfItem(atPath: urls[0].path)
        if let uid = (attributes?[.ownerAccountID] as? NSNumber)?.intValue { ownerPopup?.selectItem(withTag: uid) }
        if let gid = (attributes?[.groupOwnerAccountID] as? NSNumber)?.intValue { groupPopup?.selectItem(withTag: gid) }
    }

    private var openWithApps: [URL] = []
    private var commentField: NSTextField?

    @objc private func openWithChanged(_ p: NSPopUpButton) {
        guard let app = openWithApps[safe: p.indexOfSelectedItem], let t = FileItem.load(urls[0])?.utType else { return }
        let name = p.titleOfSelectedItem ?? app.lastPathComponent
        let a = NSAlert()
        a.messageText = "Do you want to open all documents like this one with “\(name)”?"
        a.informativeText = "This change will apply to all “\(t.localizedDescription ?? t.identifier)” documents."
        a.addButton(withTitle: "Change All")
        a.addButton(withTitle: "Open This File Now")
        a.addButton(withTitle: "Cancel")
        let urls = urls
        // The popup shows the app that really opens this kind of document: put it back unless the default changes.
        let revert = { [weak self, weak p] in
            guard let self, let p else { return }
            let def = NSWorkspace.shared.urlForApplication(toOpen: urls[0])
            if let d = def, let i = self.openWithApps.firstIndex(of: d) { p.selectItem(at: i) }
        }
        a.runSheet(for: window) { [weak self] r in
            switch r {
            case .alertFirstButtonReturn:
                NSWorkspace.shared.setDefaultApplication(at: app, toOpen: t) { err in
                    DispatchQueue.main.async {
                        revert()
                        if let err { NSAlert(error: err).runSheet(for: self?.window) { _ in } }
                    }
                }
            case .alertSecondButtonReturn:
                NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                revert()
            default:
                revert()
            }
        }
    }

    private func toggleTag(_ tag: String) {
        let urls = urls
        FinderTags.toggleAsync(tag, on: urls) { [weak self] failures in
            FileOperationsController.notifyChanged(urls)
            guard let self, let first = failures.first else { return }
            let alert = NSAlert()
            alert.messageText = "Couldn’t change tags on \(FileFormat.itemCount(failures.count))."
            alert.informativeText = first.message
            alert.runSheet(for: self.window) { _ in }
        }
    }

    @objc private func lockedChanged(_ b: NSButton) {
        var failed: Error?
        for u in urls {
            var u = u
            var rv = URLResourceValues()
            rv.isUserImmutable = b.state == .on
            do { try u.setResourceValues(rv) } catch { failed = failed ?? error }
        }
        // Show what the items really are now (some may belong to someone else).
        b.state = urls.allSatisfy({ (try? $0.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable) == true }) ? .on : .off
        if let failed { NSAlert(error: failed).runSheet(for: window) { _ in } }
        FileOperationsController.notifyChanged(urls)
    }

    @objc private func hideExtChanged(_ b: NSButton) {
        var u = urls[0]
        var rv = URLResourceValues()
        rv.hasHiddenExtension = b.state == .on
        do { try u.setResourceValues(rv) } catch {
            b.state = b.state == .on ? .off : .on
            NSAlert(error: error).runSheet(for: window) { _ in }
        }
        FileOperationsController.notifyChanged(urls)
    }

    @objc private func commentChanged(_ f: NSTextField) { FinderComment.write(f.stringValue, to: urls[0]) }

    @objc private func permChanged(_ p: NSPopUpButton) {
        guard let it = FileItem.load(urls[0]) else { return }
        var mode = it.posixPermissions
        let shift = p.tag
        let exec = (mode >> shift) & 0o1
        let newBits: Int = [0, 0o4, 0o6][p.indexOfSelectedItem] | exec
        mode = (mode & ~(0o7 << shift)) | (newBits << shift)
        setMode(mode)
    }

    @objc private func execChanged(_ b: NSButton) {
        guard let it = FileItem.load(urls[0]) else { return }
        var mode = it.posixPermissions
        if b.state == .on { mode |= ((mode & 0o444) >> 2) } else { mode &= ~0o111 }
        setMode(mode)
    }

    /// chmod, asking to authenticate for items you don't own; then the view and this page show the result.
    private func setMode(_ mode: Int) {
        do { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: urls[0].path) } catch {
            FileOperationsController.shared.authorize(
                verb: "change the permissions of", items: [urls[0]],
                commands: [["/bin/chmod", "-h", "--", String(mode & 0o777, radix: 8), urls[0].path]], window: window)
        }
        refreshPermissions()
        FileOperationsController.notifyChanged(urls)
    }

    private func commitComment() {
        let url = renamedURL ?? urls[0]
        if let field = commentField, field.stringValue != FinderComment.read(url) {
            FinderComment.write(field.stringValue, to: url)
        }
    }

    private func cancelNameEditing() {
        window?.makeFirstResponder(nil)
        nameField?.stringValue = urls[0].lastPathComponent
    }

    private func commitName() {
        guard !renaming else { return }
        guard cloudItem == nil, let field = nameField, urls.count == 1,
            field.stringValue != urls[0].lastPathComponent, !field.stringValue.isEmpty
        else { window?.performClose(nil); return }
        guard let item = localItems.first(where: { $0.url == urls[0] }) ?? knownItems.first(where: { $0.url == urls[0] }) else { return }
        commitComment()
        renaming = true
        itemRenaming.rename(item, to: field.stringValue, showingHidden: showingHidden, window: window) { [weak self] renamed in
            guard let self else { return }
            self.renaming = false
            if let renamed { self.renamedURL = renamed; self.window?.performClose(nil) }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { cancelNameEditing(); return true }
        if sel == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            commitName(); return true
        }
        return false
    }
}

/// Closing shortcuts stay local to Properties, including when another Porpoise window is open.
final class PropertiesPanel: NSWindow {
    var cancelNameEditing: (() -> Void)?
    override func cancelOperation(_ sender: Any?) {
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            cancelNameEditing?()
        } else {
            performClose(sender)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if flags == .command {
            if [".", "w"].contains(event.charactersIgnoringModifiers ?? "") { performClose(nil); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

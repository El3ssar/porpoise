import AppKit
import PorpoiseCore
import PorpoiseServices

final class BatchRenameDialog: SecondaryWindowController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let sources: [URL]
    private let done: ([URL]) -> Void
    private var snapshot: BatchRenameSnapshot?
    private var plan: BatchRenamePlan?
    private var rows: [BatchRenameRuleRow] = []
    private let rules = NSStackView()
    private var ruleHeight: NSLayoutConstraint!
    private let previewItems: [FileItem]
    private var thumbnailObserver: NSObjectProtocol?
    private let presetMenu = NSPopUpButton()
    private let presetName = NSTextField(string: "")
    private let extensionMenu = NSPopUpButton()
    private let extensionText = NSTextField(string: "")
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "Reading files…")
    private let apply = NSButton(title: "Rename", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private var busy = false
    private let previewQueue = DispatchQueue(label: "app.porpoise.rename-preview", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var previewWork: DispatchWorkItem?
    private var previewCancellation = DiskCancellation()
    private var previewGeneration = 0
    private var snapshotGeneration = 0
    private var finished = false

    static func run(_ sources: [URL], window: NSWindow?, items: [FileItem] = [], done: @escaping ([URL]) -> Void) {
        let controller = BatchRenameDialog(sources, items: items, done: done)
        guard let sheet = controller.window else { return }
        if let window {
            window.beginSheet(sheet) { _ in controller.window?.orderOut(nil) }
        } else {
            controller.showWindow(nil); NSApp.runModal(for: sheet)
        }
    }

    init(_ sources: [URL], snapshot: BatchRenameSnapshot? = nil, items: [FileItem] = [], done: @escaping ([URL]) -> Void) {
        self.sources = sources; self.done = done
        previewItems = items
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 914, height: 650), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        window.title = "Batch Rename"; window.minSize = NSSize(width: 900, height: 640)
        window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.contentView = CommandDialogSurface(frame: NSRect(x: 0, y: 0, width: 914, height: 650))
        super.init(window: window)
        build()
        // Its rows' text colors are the palette's at the time they are made.
        Theme.whenChanged(self) { [weak self] in self?.table.reloadData() }
        if !items.isEmpty {
            thumbnailObserver = NotificationCenter.default.addObserver(forName: Thumbnails.ready, object: nil, queue: .main) { [weak self] note in
                guard let self, let url = note.object as? URL else { return }
                let visible = self.table.rows(in: self.table.visibleRect)
                guard visible.location != NSNotFound else { return }
                for row in visible.location..<NSMaxRange(visible) where self.sources[safe: row] == url {
                    self.table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
                }
            }
        }
        addRule(.replace(find: "", with: "", regex: false, caseSensitive: true))
        if let snapshot { self.snapshot = snapshot; updatePreview() } else { refreshSnapshot() }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let thumbnailObserver { NotificationCenter.default.removeObserver(thumbnailObserver) } }

    private func build() {
        guard window?.contentView != nil else { return }
        let stack = contentStack()
        func add(_ view: NSView, stretch: Bool = true) {
            stack.addArrangedSubview(view)
            if stretch { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
        let title = NSTextField(labelWithString: "Rename \(sources.count) items")
        title.font = DesignStyle.font(size: 20, weight: .semibold)
        let refresh = ClosureButton(title: "Refresh Files") { [weak self] _ in self?.refreshSnapshot() }
        refresh.controlSize = .large
        add(NSStackView(views: [title, NSView(), refresh]))
        presetMenu.target = self; presetMenu.action = #selector(loadPreset); reloadPresets()
        presetMenu.setAccessibilityLabel("Saved rename presets"); presetMenu.widthAnchor.constraint(equalToConstant: 210).isActive = true
        presetName.placeholderString = "Preset name"; presetName.setAccessibilityLabel("Preset name")
        let save = ClosureButton(title: "Save Preset") { [weak self] _ in self?.savePreset() }
        let delete = ClosureButton(title: "Delete Preset") { [weak self] _ in self?.deletePreset() }
        presetName.widthAnchor.constraint(equalToConstant: 220).isActive = true
        for button in [presetMenu, save, delete] { button.controlSize = .large }
        presetName.controlSize = .large; presetName.bezelStyle = .roundedBezel
        let presets = NSStackView(views: [presetMenu, presetName, save, delete, NSView()]); presets.spacing = Tokens.Space.s; add(presets)
        let card = CommandDialogCard()
        let editor = NSStackView()
        editor.orientation = .vertical; editor.alignment = .leading; editor.spacing = Tokens.Space.m
        card.addSubview(editor); editor.translatesAutoresizingMaskIntoConstraints = false
        let pad = Tokens.Space.l
        NSLayoutConstraint.activate([
            editor.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            editor.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -pad),
            editor.topAnchor.constraint(equalTo: card.topAnchor, constant: pad),
            editor.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -pad),
        ])
        add(card)

        rules.orientation = .vertical; rules.alignment = .leading; rules.spacing = Tokens.Space.s
        let document = FlippedView(); document.addSubview(rules); rules.translatesAutoresizingMaskIntoConstraints = false
        let ruleScroll = NSScrollView(); ruleScroll.hasVerticalScroller = true; ruleScroll.autohidesScrollers = true
        ruleScroll.drawsBackground = false; ruleScroll.contentView.drawsBackground = false
        ruleScroll.documentView = document; document.translatesAutoresizingMaskIntoConstraints = false
        editor.addArrangedSubview(ruleScroll)
        ruleHeight = ruleScroll.heightAnchor.constraint(equalToConstant: 40)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: ruleScroll.contentView.widthAnchor),
            rules.leadingAnchor.constraint(equalTo: document.leadingAnchor), rules.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            rules.topAnchor.constraint(equalTo: document.topAnchor, constant: Tokens.Space.xs),
            rules.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -Tokens.Space.xs),
            ruleHeight, ruleScroll.widthAnchor.constraint(equalTo: editor.widthAnchor),
        ])
        let addButton = ClosureButton(title: "Add Rule") { [weak self] _ in
            self?.addRule(.replace(find: "", with: "", regex: false, caseSensitive: true)); self?.updatePreview()
        }
        extensionMenu.addItems(withTitles: ["Keep extension", "Lowercase extension", "Change extension", "Include extension in rules"])
        extensionMenu.target = self; extensionMenu.action = #selector(extensionChanged); extensionMenu.setAccessibilityLabel("Extension handling")
        extensionText.placeholderString = "New extension"; extensionText.delegate = self; extensionText.isEnabled = false
        extensionText.setAccessibilityLabel("New extension"); extensionText.widthAnchor.constraint(equalToConstant: 110).isActive = true
        addButton.controlSize = .large; extensionMenu.controlSize = .large
        extensionText.isHidden = true
        let controls = NSStackView(views: [addButton, extensionMenu, extensionText]); controls.spacing = Tokens.Space.s
        editor.addArrangedSubview(controls)
        let hint = NSTextField(
            labelWithString:
                "Rules run from top to bottom. Positions start at 0. Use −1 to insert at the end.")
        hint.font = Tokens.font(.callout); hint.textColor = Theme.viewTextInactive
        let help = ClosureButton(title: "Rule Help") { [weak self] _ in
            guard let window = self?.window else { return }
            let alert = NSAlert()
            alert.messageText = "Rename rules"
            alert.informativeText = """
                Regex replacement uses $1, $2… for capture groups.

                Template tokens include {name}, {ext}, {created:yyyy-MM-dd}, {modified:yyyy-MM-dd}, {exif:yyyy-MM-dd}, {width}, {height}, {artist}, {album}, {title}.

                Missing metadata blocks that row.
                """
            alert.beginSheetModal(for: window)
        }
        help.bezelStyle = .helpButton; help.setAccessibilityLabel("Rename rules and template tokens")
        editor.addArrangedSubview(NSStackView(views: [hint, help]))
        for (id, title, width) in [("old", "Current name", 294.0), ("new", "New name", 378.0), ("status", "Status", 145.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width
            column.minWidth = 100
            column.resizingMask = id == "new" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
        }
        table.style = .plain; table.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        table.dataSource = self; table.delegate = self; table.backgroundColor = .clear
        table.intercellSpacing = .zero; table.rowHeight = 40; table.setAccessibilityLabel("Batch rename preview")
        let preview = NSScrollView(); preview.documentView = table; preview.hasVerticalScroller = true; preview.hasHorizontalScroller = true
        preview.autohidesScrollers = true; preview.drawsBackground = false; preview.contentView.drawsBackground = false
        let previewCard = CommandDialogCard()
        previewCard.addSubview(preview); preview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: previewCard.leadingAnchor, constant: pad),
            preview.trailingAnchor.constraint(equalTo: previewCard.trailingAnchor, constant: -pad),
            preview.topAnchor.constraint(equalTo: previewCard.topAnchor, constant: Tokens.Space.s),
            preview.bottomAnchor.constraint(equalTo: previewCard.bottomAnchor, constant: -Tokens.Space.s),
            preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 135),
        ])
        add(previewCard)
        status.font = Tokens.font(.body)
        apply.target = self; apply.action = #selector(applyRename); apply.keyEquivalent = "\r"; apply.isEnabled = false
        cancel.target = self; cancel.action = #selector(cancelRename); cancel.keyEquivalent = "\u{1b}"
        for button in [cancel, apply] {
            button.controlSize = .large
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 92).isActive = true
        }
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [status, spacer, cancel, apply]); buttons.spacing = Tokens.Space.s
        stack.setCustomSpacing(Tokens.Space.xxl, after: previewCard); add(buttons)
    }

    private func reloadPresets() {
        presetMenu.removeAllItems(); presetMenu.addItem(withTitle: "Saved presets…")
        // Items of their own (addItems(withTitles:) merges equal titles, so a preset named "Saved presets…" would
        // shift every other one), each carrying its preset's name.
        for name in Settings.shared.batchRenamePresets.map(\.name) {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.representedObject = name
            presetMenu.menu?.addItem(item)
        }
    }
    private func preset() throws -> BatchRenamePreset {
        let mode: RenameExtension
        switch extensionMenu.indexOfSelectedItem {
        case 1: mode = .lowercase
        case 2: mode = .change(extensionText.stringValue)
        case 3: mode = .includeInRules
        default: mode = .keep
        }
        return try BatchRenamePreset(name: presetName.stringValue, rules: rows.map { try $0.rule() }, extensionMode: mode)
    }
    private func addRule(_ rule: BatchRenameRule) {
        let row = BatchRenameRuleRow(
            rule: rule,
            remove: { [weak self] row in
                guard let self else { return }; self.rows.removeAll { $0 === row }; self.syncRows()
            },
            move: { [weak self] row, direction in
                guard let self, let index = self.rows.firstIndex(where: { $0 === row }) else { return }
                let target = index + direction
                guard self.rows.indices.contains(target) else { return }
                self.rows.swapAt(index, target); self.syncRows()
            })
        row.changed = { [weak self] in self?.updatePreview() }; rows.append(row); syncRows()
    }
    private func syncRows() {
        rules.arrangedSubviews.forEach {
            rules.removeArrangedSubview($0); $0.removeFromSuperview()
        }
        ruleHeight.constant = CGFloat(min(3, max(1, rows.count))) * 40
        for (index, row) in rows.enumerated() {
            rules.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rules.widthAnchor).isActive = true
            row.updateMoveActions(canMoveUp: index > 0, canMoveDown: index + 1 < rows.count)
        }
        updatePreview()
    }
    private func refreshSnapshot() {
        guard !busy else { return }
        invalidatePreview()
        snapshotGeneration += 1; let version = snapshotGeneration
        snapshot = nil; plan = nil; apply.isEnabled = false; status.stringValue = "Reading files and metadata…"
        let sources = sources
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try BatchRenameService.snapshot(sources) }
            DispatchQueue.main.async {
                guard let self, !self.finished, self.snapshotGeneration == version else { return }
                switch result {
                case .success(let snapshot): self.snapshot = snapshot; self.updatePreview()
                case .failure(let error): self.status.stringValue = error.localizedDescription; self.status.textColor = Theme.negativeText
                }
            }
        }
    }
    private func invalidatePreview() {
        previewGeneration += 1; previewWork?.cancel(); previewCancellation.cancel(); previewWork = nil
    }
    private func updatePreview() {
        guard !busy, !finished else { return }
        invalidatePreview()
        plan = nil; apply.isEnabled = false
        guard let snapshot else { return }
        do {
            let preset = try preset(), version = previewGeneration
            let cancellation = DiskCancellation(); previewCancellation = cancellation
            status.stringValue = "Updating preview…"; status.textColor = Theme.viewTextInactive
            let work = DispatchWorkItem { [weak self] in
                do {
                    let plan = try BatchRenameService.preview(snapshot, preset: preset, cancellation: cancellation)
                    let errors = plan.rows.filter { $0.problem != nil }.count
                    let changes = plan.changes.count, canApply = plan.canApply
                    try cancellation.check()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.finished, self.previewGeneration == version, !cancellation.isCancelled else { return }
                        self.plan = plan
                        self.status.stringValue =
                            errors > 0
                            ? "\(errors) blocked row(s). Resolve collisions or invalid names before renaming."
                            : "\(changes) of \(plan.rows.count) items will change. The whole batch can be undone in one step."
                        self.status.textColor = errors > 0 ? Theme.negativeText : Theme.viewTextInactive
                        self.apply.isEnabled = canApply
                        self.table.reloadData()
                    }
                } catch is CancellationError {
                    // A newer input or a closed dialog owns the preview now.
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.finished, self.previewGeneration == version else { return }
                        self.status.stringValue = error.localizedDescription; self.status.textColor = Theme.negativeText
                    }
                }
            }
            previewWork = work
            previewQueue.asyncAfter(deadline: .now() + 0.15, execute: work)
        } catch {
            status.stringValue = error.localizedDescription; status.textColor = Theme.negativeText; table.reloadData()
        }
    }
    @objc private func extensionChanged() {
        extensionText.isEnabled = extensionMenu.indexOfSelectedItem == 2; extensionText.isHidden = !extensionText.isEnabled; updatePreview()
    }
    func controlTextDidChange(_ obj: Notification) { updatePreview() }
    @objc private func loadPreset() {
        guard let name = presetMenu.selectedItem?.representedObject as? String,
            let preset = Settings.shared.batchRenamePresets.first(where: { $0.name == name })
        else { return }
        presetName.stringValue = preset.name
        rows = []
        switch preset.extensionMode {
        case .keep: extensionMenu.selectItem(at: 0)
        case .lowercase: extensionMenu.selectItem(at: 1)
        case .change(let ext): extensionMenu.selectItem(at: 2); extensionText.stringValue = ext
        case .includeInRules: extensionMenu.selectItem(at: 3)
        }
        for rule in preset.rules { addRule(rule) }; syncRows(); extensionChanged()
    }
    private func savePreset() {
        do {
            let preset = try preset()
            guard !preset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                status.stringValue = "Enter a name for the preset."; return
            }
            Settings.shared.saveBatchRenamePreset(preset); reloadPresets()
            presetMenu.select(presetMenu.itemArray.first { $0.representedObject as? String == preset.name })
            status.stringValue = "Preset saved."
        } catch { status.stringValue = error.localizedDescription }
    }
    private func deletePreset() {
        guard let name = presetMenu.selectedItem?.representedObject as? String else { return }
        Settings.shared.batchRenamePresets.removeAll { $0.name == name }; reloadPresets()
    }
    @objc private func cancelRename() { guard !busy else { return }; finish() }
    private func finish() {
        finished = true; invalidatePreview(); snapshotGeneration += 1
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            if NSApp.modalWindow === window { NSApp.stopModal() }
            window.orderOut(nil)
        }
    }
    @objc private func applyRename() {
        guard !busy, let plan, plan.canApply, let snapshot else { return }
        invalidatePreview()
        busy = true; apply.isEnabled = false; cancel.isEnabled = false; status.stringValue = "Renaming…"
        window?.makeFirstResponder(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try BatchRenameService.execute(plan, snapshot: snapshot) }
            DispatchQueue.main.async {
                guard let self else { return }; self.busy = false; self.cancel.isEnabled = true
                switch result {
                case .success(let result):
                    self.done(FileOperationsController.shared.finishBatchRename(result, snapshot: snapshot)); self.finish()
                case .failure(let error):
                    self.status.stringValue = error.localizedDescription; self.status.textColor = Theme.negativeText
                    self.snapshot = nil; self.plan = nil
                    FileOperationsController.notifyChanged(snapshot.entries.map(\.url))
                }
            }
        }
    }
    #if PORPOISE_TEST_HOOKS
    func testPreviewExtension(_ value: String) {
        extensionMenu.selectItem(at: 2); extensionText.stringValue = value; extensionChanged()
    }
    var testPlan: BatchRenamePlan? { plan }
    var testCanApply: Bool { apply.isEnabled }
    func testFinish() { finish() }
    #endif
    func numberOfRows(in tableView: NSTableView) -> Int { plan?.rows.count ?? sources.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        let row = plan?.rows[safe: index]
        let value: String
        switch tableColumn?.identifier.rawValue {
        case "old": value = row?.source.lastPathComponent ?? sources[index].lastPathComponent
        case "new": value = row?.proposedName ?? "—"
        default: value = row?.problem ?? (row?.changes == true ? "Ready" : "Unchanged")
        }
        let text = NSTextField(labelWithString: value); text.lineBreakMode = .byTruncatingMiddle; text.toolTip = value
        let id = tableColumn?.identifier.rawValue
        text.font = Tokens.font(.body, weight: id == "new" ? .medium : .regular)
        text.textColor = row?.problem != nil ? Theme.negativeText : (id == "status" ? Theme.viewTextInactive : Theme.viewText)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if id == "new" { return CommandTextCell(text) }
        let icon = NSImageView()
        icon.setAccessibilityElement(false)
        icon.widthAnchor.constraint(equalToConstant: id == "old" ? 30 : 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let cell = NSStackView(views: [icon, text]); cell.spacing = Tokens.Space.s
        if id == "old" {
            let url = sources[index]
            let item = previewItems[safe: index].flatMap { $0.url == url ? $0 : nil }
            if let item, url.isFileURL, Thumbnails.wantsPreview(item), let image = Thumbnails.shared.thumbnail(for: item, size: 30) {
                icon.image = image
            } else {
                icon.image = NSImage(systemSymbolName: item?.isDirectory == true ? "folder.fill" : "doc", accessibilityDescription: nil)
                icon.contentTintColor = Theme.accent
            }
            let arrow = NSImageView()
            arrow.image = NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil)
            arrow.contentTintColor = Theme.windowTextInactive
            arrow.setAccessibilityElement(false)
            cell.addArrangedSubview(NSView()); cell.addArrangedSubview(arrow)
            cell.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: Tokens.Space.xl)
        } else {
            let ready = row?.changes == true && row?.problem == nil
            let symbol = row?.problem != nil ? "exclamationmark.triangle.fill" : (ready ? "checkmark.circle.fill" : "minus.circle")
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.contentTintColor = ready ? Theme.positiveText : text.textColor
        }
        return cell
    }
}

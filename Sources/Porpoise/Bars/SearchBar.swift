import AppKit
import PorpoiseCore
import PorpoiseServices

protocol SearchBarDelegate: AnyObject {
    func searchBar(_ bar: SearchBar, search text: String, everywhere: Bool, contents: Bool)
    func searchBarEditing(_ bar: SearchBar)
    func searchBarClosed(_ bar: SearchBar)
    /// How to use the operator being typed (ext:, size:…), or what's wrong with it; nil when there's nothing to say.
    func searchBar(_ bar: SearchBar, hint: String?)
}

/// Dolphin's search bar (Ctrl+F): field, Here / Everywhere, Filename / Contents, close.
final class SearchBar: NSView, NSSearchFieldDelegate {
    static let debounceSeconds = 0.3
    weak var delegate: SearchBarDelegate?
    let field = NSSearchField()
    private let hereButton = FlatButton(icon: "folder", title: "Here")
    private let everywhereButton = FlatButton(icon: "system-search", title: "Everywhere")
    private let namesButton = FlatButton(icon: "edit-rename", title: "Filename")
    private let contentsButton = FlatButton(icon: "document-preview", title: "Contents")
    let patternButton = FlatButton(icon: nil, title: "Pattern", tooltip: "Use a regular expression on each line")
    var pattern = false {
        didSet {
            guard oldValue != pattern else { return }
            updateButtons()
            updatePlaceholder()
            if contents && cloudService == nil { fire() }
        }
    }
    private let closeButton = FlatButton(icon: "dialog-close", tooltip: "Quit Searching")
    private let optionsButton = FlatButton(icon: "view-filter", tooltip: "Search Options")
    /// The home folder, or the folder shown.
    var everywhere = false { didSet { if everywhere != oldValue { updateButtons(); updatePlaceholder(); fire() } } }
    /// Local modes are exclusive. Cloud providers retain combined searches.
    var contents = false {
        didSet {
            guard contents != oldValue else { return }
            updateTooltips()
            updatePlaceholder()
            updateButtons()
            fire()
        }
    }
    var scopeFolder: URL? {
        didSet {
            updateTooltips()
            updatePlaceholder()
        }
    }
    private var indexObserver: NSObjectProtocol?
    /// The cloud service searched instead of this Mac ("Dropbox"), when the folder is in one: its own search runs,
    /// names (or names and contents) in the folder or everywhere in the account.
    var cloudService: String? {
        didSet {
            guard cloudService != oldValue else { return }
            namesButton.title = cloudService == nil ? "Filename" : "Names"
            contentsButton.title = cloudService == nil ? "Contents" : "+ Contents"
            updateButtons()
            updateTooltips()
            updatePlaceholder()
        }
    }

    private func updateTooltips() {
        if let service = cloudService {
            hereButton.toolTip = "Search the items in “\(scopeFolder.map(\.folderName) ?? "this folder")” (\(service) doesn’t search subfolders)"
            everywhereButton.toolTip = "Search all of \(service)"
            namesButton.toolTip = "Find names in \(service)"
            contentsButton.toolTip = "Also find files by the text inside them (\(service) searches their contents)"
            return
        }
        everywhereButton.toolTip =
            contents
            ? "Search downloaded files in your home folder. If the read limit is reached, use Here to search a smaller folder."
            : "Search your whole home folder"
        namesButton.toolTip = "Find names. Indexed search supports ext:pdf, path:work, size:>10mb, dm:today, folder:, file:, regex:pattern"
        contentsButton.toolTip = "Find text inside files"
        hereButton.toolTip = "Limit the search to “\(scopeFolder?.lastPathComponent ?? "")” and its subfolders"
    }

    /// Local searches share operator syntax; a ready index also advertises instant results.
    private func updatePlaceholder() {
        if let service = cloudService {
            field.placeholderString = contents ? "Search names and contents in \(service)…" : "Search \(service)…"
            field.toolTip = nil
            return
        }
        let scope = everywhere ? FileManager.default.homeDirectoryForCurrentUser : scopeFolder
        let indexed = !contents && (scope.map { SearchIndex.shared.hasReadySnapshot(for: $0) } ?? false)
        field.placeholderString =
            contents
            ? (pattern ? "Search contents by pattern…" : "Search file contents…")
            : indexed ? "Search the index — try ext:pdf size:>10mb dm:today" : "Search…"
        field.toolTip =
            contents
            ? nil
            : (indexed ? SearchIndex.shared.statusText + "\n" : "") + "Operators: " + IndexQuery.operators.joined(separator: " ")
                + " · ⌥⎋ completes them"
    }
    private var pending: DispatchWorkItem?
    private var pendingLocalEdit = false
    private var hasSubmittedQuery = false
    private var folderSession = SearchRunner.FolderSession()
    private var composing: Bool { (field.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    func cancelPending() {
        pending?.cancel()
        pending = nil
        pendingLocalEdit = false
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        field.placeholderString = "Search…"
        field.font = Theme.font
        field.delegate = self
        field.focusRingType = .exterior
        field.sendsWholeSearchString = false
        hereButton.onClick = { [weak self] in self?.everywhere = false }
        everywhereButton.onClick = { [weak self] in self?.everywhere = true }
        namesButton.onClick = { [weak self] in self?.contents = false }
        namesButton.toolTip = "Find names. Indexed search supports ext:pdf, path:work, size:>10mb, dm:today, folder:, file:, regex:pattern"
        contentsButton.onClick = { [weak self] in
            guard let self else { return }
            self.contents = self.cloudService == nil || !self.contents
        }
        patternButton.onClick = { [weak self] in self?.pattern.toggle() }
        contentsButton.toolTip = "Find text inside files"
        indexObserver = NotificationCenter.default.addObserver(forName: SearchIndex.changed, object: nil, queue: .main) { [weak self] _ in
            self?.updatePlaceholder()
        }
        closeButton.onClick = { [weak self] in self.map { $0.delegate?.searchBarClosed($0) } }
        optionsButton.showsMenuIndicator = true
        optionsButton.menuProvider = { [weak self] in self?.optionsMenu() }
        for v in [field, hereButton, everywhereButton, namesButton, contentsButton, patternButton, closeButton, optionsButton] as [NSView] {
            addSubview(v)
        }
        updateButtons()
        updateTooltips()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { indexObserver.map(NotificationCenter.default.removeObserver) }

    override var isFlipped: Bool { true }

    private func updateButtons() {
        hereButton.isToggled = !everywhere
        everywhereButton.isToggled = everywhere
        namesButton.isToggled = !contents
        contentsButton.isToggled = contents
        patternButton.isToggled = pattern
        patternButton.isHidden = !contents || cloudService != nil
        needsLayout = true
    }

    /// Between where to search and what to search: a thin line.
    private var dividerX: CGFloat = 0

    override func layout() {
        super.layout()
        let h = bounds.height
        let showPattern = contents && cloudService == nil
        let buttons = [hereButton, everywhereButton, namesButton, contentsButton] + (showPattern ? [patternButton] : [])
        let required = buttons.reduce(CGFloat(0)) { $0 + $1.intrinsicContentSize.width } + 220
        let compact = bounds.width < required
        buttons.forEach { $0.isHidden = compact }
        optionsButton.isHidden = !compact
        closeButton.frame = CGRect(x: bounds.width - 34, y: (h - 28) / 2, width: 28, height: 28)
        if compact {
            optionsButton.frame = CGRect(x: closeButton.frame.minX - 36, y: (h - 28) / 2, width: 32, height: 28)
            field.frame = CGRect(x: 8, y: (h - 24) / 2, width: max(24, optionsButton.frame.minX - 16), height: 24)
            needsDisplay = true
            return
        }
        var x = closeButton.frame.minX - 6
        var controls: [FlatButton?] = [contentsButton, namesButton, nil, everywhereButton, hereButton]
        if showPattern { controls.insert(patternButton, at: 0) }
        for b in controls {
            guard let b else {
                dividerX = round(x - 6) + 0.5
                x -= 16
                continue
            }
            let w = b.intrinsicContentSize.width
            x -= w
            b.frame = CGRect(x: x, y: (h - 28) / 2, width: w, height: 28)
            x -= 2
        }
        field.frame = CGRect(x: 8, y: (h - 24) / 2, width: x - 14, height: 24)
        needsDisplay = true  // the pairs' tracks follow the buttons
    }

    override func draw(_ dirty: NSRect) {
        Theme.windowBackground.setFill(); bounds.fill()
        // Each pair (where, what) on one track, so it reads as a segmented control: one choice of two.
        for pair in [(hereButton, everywhereButton), (namesButton, contentsButton)] {
            guard !pair.0.isHidden else { continue }
            let track = pair.0.frame.union(pair.1.frame).insetBy(dx: -2, dy: -2)
            Theme.windowText.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: track, xRadius: Tokens.Radius.row + 2, yRadius: Tokens.Radius.row + 2).fill()
        }
        Theme.separator.setFill()
        if optionsButton.isHidden { CGRect(x: dividerX - 0.5, y: bounds.midY - 9, width: 1, height: 18).fill() }
        let l = NSBezierPath(); l.move(to: CGPoint(x: 0, y: bounds.height - 0.5)); l.line(to: CGPoint(x: bounds.width, y: bounds.height - 0.5))
        Theme.separator.setStroke(); l.stroke()
    }

    private func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, tag, selected) in [
            ("This Folder", 0, !everywhere), ("Everywhere", 1, everywhere), (cloudService == nil ? "Filename" : "Names Only", 2, !contents),
            (cloudService == nil ? "Contents" : "Names and Contents", 3, contents), ("Pattern", 4, pattern),
        ] {
            if tag == 4 && (!contents || cloudService != nil) { continue }
            if tag == 2 { menu.addItem(.separator()) }
            let item = NSMenuItem(title: title, action: #selector(chooseOption(_:)), keyEquivalent: "")
            item.target = self; item.tag = tag; item.state = selected ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func chooseOption(_ item: NSMenuItem) {
        if item.tag == 4 { pattern.toggle() } else if item.tag < 2 { everywhere = item.tag == 1 } else { contents = item.tag == 3 }
        field.window?.makeFirstResponder(field)
    }

    func controlTextDidChange(_ obj: Notification) {
        let text = field.stringValue
        let delayed = contents || cloudService != nil
        let marked = composing
        // The first edit already retired the old rows. The queued work reads
        // the latest field value, so a burst needs only one cancellation,
        // status update and operator parse. Marked text and clear still win.
        if !delayed && !marked && !text.isEmpty && pendingLocalEdit { return }
        cancelPending()
        // Keep content and cloud results updating until the replacement actually fires.
        // On clear, leave the current rows available for the folder transition.
        // Retiring an empty search invalidates the entire directory view.
        // Leave it alone until there is actually a runner or rows to retire.
        if !delayed && hasSubmittedQuery && (marked || !text.isEmpty) {
            hasSubmittedQuery = false
            delegate?.searchBarEditing(self)
        }
        guard !marked else { return }
        if text.isEmpty { return fire() }
        if delayed { delegate?.searchBar(self, hint: nil) }
        let work = DispatchWorkItem(qos: delayed ? .unspecified : .userInteractive) { [weak self] in
            guard let self else { return }
            if delayed { return self.fire() }
            if self.everywhere {
                self.delegate?.searchBar(self, hint: IndexQuery.hint(for: self.field.stringValue))
                return self.fire()
            }
            SearchRunner.withFilenameEdit {
                self.fire()
                self.delegate?.searchBar(self, hint: IndexQuery.hint(for: self.field.stringValue))
            }
        }
        pending = work
        pendingLocalEdit = !delayed
        if delayed {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceSeconds, execute: work)
        } else {
            // Take the first opportunity after the editing stack unwinds. AppKit
            // can service run-loop blocks before draining pending main-queue
            // drawing work, or already be draining the queue during this edit.
            // fire() clears pending, so only one callback can submit this edit.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self, weak work] in
                guard let self, let work, self.pending === work else { return }
                work.perform()
            }
            DispatchQueue.main.async { [weak self, weak work] in
                guard let self, let work, self.pending === work else { return }
                work.perform()
            }
        }
    }

    /// ⌥Esc (or F5) on a word: the operators it can start.
    func control(
        _ control: NSControl, textView: NSTextView, completions words: [String], forPartialWordRange range: NSRange,
        indexOfSelectedItem index: UnsafeMutablePointer<Int>
    ) -> [String] {
        let partial = (textView.string as NSString).substring(with: range)
        return IndexQuery.completions(for: partial) + words.filter { !$0.hasSuffix(":") }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard !composing else { return false }
        if sel == #selector(NSResponder.cancelOperation(_:)) { cancelPending(); delegate?.searchBarClosed(self); return true }
        if sel == #selector(NSResponder.insertNewline(_:)) { fire(); NotificationCenter.default.post(name: .focusView, object: window); return true }
        return false
    }

    /// Searches now; a pending debounced search is dropped so it doesn't run the same query again.
    func fire() {
        cancelPending()
        guard !composing else { return }
        let text = field.stringValue
        hasSubmittedQuery = !text.isEmpty
        if !hasSubmittedQuery { folderSession = SearchRunner.FolderSession() }
        folderSession.withSearch {
            delegate?.searchBar(self, search: text, everywhere: everywhere, contents: contents)
        }
    }

    func focus() { window?.makeFirstResponder(field) }

    func clear() {
        cancelPending()
        hasSubmittedQuery = false
        folderSession = SearchRunner.FolderSession()
        field.stringValue = ""
        if !isHidden { delegate?.searchBar(self, search: "", everywhere: everywhere, contents: contents) }
    }
}

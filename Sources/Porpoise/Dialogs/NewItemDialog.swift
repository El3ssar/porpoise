import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

enum NewItemKind: Int, CaseIterable, Sendable {
    case folder, textFile, htmlFile, emptyFile, link, urlLink

    var menuTitle: String {
        switch self {
        case .folder: return "Folder…"
        case .textFile: return "Text File…"
        case .htmlFile: return "HTML File…"
        case .emptyFile: return "Empty File…"
        case .link: return "Link to File or Folder…"
        case .urlLink: return "Link to Location (URL)…"
        }
    }

    var icon: String {
        switch self {
        case .folder: return "folder-new"
        case .textFile: return "text-plain"
        case .htmlFile: return "text-html"
        case .emptyFile: return "document-new"
        case .link: return "insert-link"
        case .urlLink: return "link"
        }
    }

    /// Contents of a new HTML file.
    static let htmlTemplate = Data(
        "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n<title></title>\n</head>\n<body>\n</body>\n</html>\n".utf8)

    var defaultName: String {
        switch self {
        case .folder: return "New Folder"
        case .textFile: return "Text File.txt"
        case .htmlFile: return "HTML File.html"
        case .emptyFile: return "Empty File"
        case .link: return "Link"
        case .urlLink: return "Link.webloc"
        }
    }
}

/// KIO's "Create New" dialogs: name field with live validation (exists / leading dot / slashes).
final class NewItemDialog: NSObject, NSTextFieldDelegate {
    private let kind: NewItemKind
    private let folder: URL
    private let alert = NSAlert()
    private let nameField = NSTextField()
    private let targetField = NSTextField()
    private weak var createButton: NSButton?
    private let message = NSTextField(labelWithString: "")
    private static var active: NewItemDialog?
    private var knownNames: Set<String> = []
    /// A cloud folder or a server's: the names in it (for the suggested name and the check), its name, and what
    /// creates the item.
    private var named: (names: Set<String>, title: String, create: (String) -> Void)?

    init(kind: NewItemKind, folder: URL) {
        self.kind = kind
        self.folder = folder
        super.init()
    }

    static func run(kind: NewItemKind, in folder: URL, window: NSWindow?, existingNames: Set<String> = [], done: @escaping (URL) -> Void) {
        let d = NewItemDialog(kind: kind, folder: folder)
        d.knownNames = existingNames
        active = d
        d.present(window: window, done: done)
    }

    /// The same dialog for a folder elsewhere (a cloud service, a server); `create` gets the name and makes the item.
    /// Where the service allows two items of the same name (Drive) an existing name is only noted; elsewhere it is
    /// refused, ignoring case as many services and servers do.
    static func runNamed(
        _ kind: NewItemKind = .folder, in folder: URL, title: String, names: Set<String>, window: NSWindow?, create: @escaping (String) -> Void
    ) {
        let d = NewItemDialog(kind: kind, folder: folder)
        d.named = (names, title, create)
        active = d
        d.present(window: window) { _ in }
    }

    private func present(window: NSWindow?, done: @escaping (URL) -> Void) {
        let existing = named?.names ?? knownNames
        var name = kind.defaultName
        if existing.contains(name) { name = FileFormat.suggestedName(for: name, existing: existing) }
        nameField.stringValue = name
        let handler: (NSApplication.ModalResponse) -> Void = { [self] r in
            defer { NewItemDialog.active = nil }
            guard r == .alertFirstButtonReturn else { return }
            if let named { named.create(nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)); return }
            let request = NewItemCreation(kind: kind, folder: folder, name: finalName, target: targetField.stringValue)
            StatusCenter.post("Creating “\(request.name)”…")
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try request.create() }
                DispatchQueue.main.async { [self] in
                    switch result {
                    case .success(let url): done(url)
                    case .failure(let error) where FileErrorKind.classify(error) == .permission:
                        authorizeCreation(request, window: window, done: done)
                    case .failure(let error): showCreationError(error, window: window)
                    }
                }
            }
        }
        if kind == .folder, DesignStyle.current != nil, let window, window.isVisible {
            let panel = folderPanel()
            window.beginSheet(panel, completionHandler: handler)
        } else {
            configureAlert()
            alert.runSheet(for: window, handler)
        }
        // Select the name without extension.
        DispatchQueue.main.async { [self] in
            if let ed = nameField.currentEditor() {
                let ns = nameField.stringValue as NSString
                let ext = ns.pathExtension
                ed.selectedRange = NSRange(location: 0, length: ext.isEmpty || kind == .folder ? ns.length : ns.length - ext.count - 1)
            }
        }
    }

    private func configureAlert() {
        alert.messageText = kind == .folder ? "Create New Folder" : "Create \(kind.menuTitle.replacingOccurrences(of: "…", with: ""))"
        alert.informativeText = kind == .folder ? "Create new folder in:\n\(named?.title ?? folder.path)" : "File name:"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.icon = Icons.shared.image(kind.icon, size: 64)
        let hasTarget = kind == .link || kind == .urlLink
        let v = NSView(frame: CGRect(x: 0, y: 0, width: 340, height: hasTarget ? 86 : 50))
        nameField.frame = CGRect(x: 0, y: v.frame.height - 24, width: 340, height: 24)
        nameField.delegate = self
        message.frame = CGRect(x: 0, y: v.frame.height - 46, width: 340, height: 18)
        message.font = Theme.smallFont
        v.addSubview(nameField)
        v.addSubview(message)
        if hasTarget {
            targetField.placeholderString = kind == .urlLink ? "https://…" : "Path to the target"
            targetField.frame = CGRect(x: 0, y: 4, width: 340, height: 24)
            targetField.delegate = self
            v.addSubview(targetField)
        }
        alert.accessoryView = v
        alert.window.initialFirstResponder = nameField
        createButton = alert.buttons.first
        validate()
    }

    /// The folder panel uses the same validation, suggestion, and exclusive creation path as the standard prompt.
    func folderPanel() -> EntryPanel {
        let title = "Create New Folder"
        let panel = EntryPanel(title: title)
        let content = EntrySurface(frame: CGRect(x: 0, y: 0, width: 452, height: 222))
        let heading = NSTextField(labelWithString: title)
        heading.font = DesignStyle.font(size: Tokens.FontSize.title2 + 2, weight: .semibold)
        heading.textColor = Theme.windowText
        heading.frame = CGRect(x: 86, y: 179, width: 342, height: 26)
        let folderImage = NSImageView(frame: CGRect(x: 24, y: 158, width: 46, height: 46))
        folderImage.image = Icons.shared.image("folder", size: 46, folder: true, symbols: false)
        folderImage.setAccessibilityElement(false)
        let destination = named?.title ?? (folder.path as NSString).abbreviatingWithTildeInPath
        let detail = NSTextField(labelWithString: "Create new folder in " + destination)
        detail.font = Tokens.font(.body)
        detail.textColor = Theme.windowTextInactive
        detail.frame = CGRect(x: 86, y: 155, width: 342, height: 20)
        detail.lineBreakMode = .byTruncatingMiddle
        detail.toolTip = detail.stringValue
        EntrySurface.style(nameField, label: "Folder name")
        nameField.identifier = NSUserInterfaceItemIdentifier("folder-name")
        nameField.delegate = self
        nameField.frame = CGRect(x: 24, y: 104, width: 404, height: 31)
        message.frame = CGRect(x: 24, y: 64, width: 404, height: 34)
        message.font = Tokens.font(.callout)
        message.maximumNumberOfLines = 2
        message.lineBreakMode = .byWordWrapping
        let cancel = EntryButton(title: "Cancel", target: self, action: #selector(cancelFolder(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = CGRect(x: 233, y: 28, width: 88, height: 31)
        let create = EntryButton(title: "Create", target: self, action: #selector(confirmFolder(_:)))
        create.keyEquivalent = "\r"
        create.frame = CGRect(x: 332, y: 28, width: 96, height: 31)
        for child in [heading, folderImage, detail, nameField, message, cancel, create] as [NSView] { content.addSubview(child) }
        panel.setContentSize(content.frame.size)
        panel.contentView = content
        panel.initialFirstResponder = nameField
        panel.defaultButtonCell = create.cell as? NSButtonCell
        createButton = create
        validate()
        Theme.dress(panel)
        return panel
    }

    @objc private func confirmFolder(_ sender: NSButton) {
        validate()
        guard sender.isEnabled, let panel = sender.window else { return }
        panel.sheetParent?.endSheet(panel, returnCode: .alertFirstButtonReturn)
    }

    @objc private func cancelFolder(_ sender: NSButton) {
        guard let panel = sender.window else { return }
        panel.sheetParent?.endSheet(panel, returnCode: .alertSecondButtonReturn)
    }

    private func showCreationError(_ error: Error, window: NSWindow?) {
        StatusCenter.error(error.localizedDescription)
        NSAlert(error: error).runSheet(for: window) { _ in }
    }

    private func authorizeCreation(_ request: NewItemCreation, window: NSWindow?, done: @escaping (URL) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let prepared = Result { try request.prepareAuthorization() }
            DispatchQueue.main.async { [self] in
                switch prepared {
                case .failure(let error): showCreationError(error, window: window)
                case .success(let preparation):
                    let ok = FileOperationsController.shared.authorize(
                        verb: "create an item in", items: [request.folder], commands: preparation.commands, window: window)
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { if let temp = preparation.contentsFile { try? FileManager.default.removeItem(at: temp) } }
                        guard ok else { return }
                        let result = Result {
                            try preparation.verifyPublication(at: request.url)
                            return request.url
                        }
                        DispatchQueue.main.async {
                            switch result {
                            case .success(let url): done(url)
                            case .failure(let error): self.showCreationError(error, window: window)
                            }
                        }
                    }
                }
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) { validate() }

    /// The name the item gets: a link to a location ends in ".webloc".
    private var finalName: String { Self.finalName(nameField.stringValue, kind: kind) }

    static func finalName(_ n: String, kind: NewItemKind) -> String { kind == .urlLink && !n.hasSuffix(".webloc") ? n + ".webloc" : n }

    /// What creates the item as administrator. Folders: each missing one on the way ("a/b"). Files: copied next to
    /// where they go under a temporary name, then moved in without replacing (`mv -n`): an item that appeared there
    /// since stays. A skipped move's temporary copy stays until publication ownership has been checked.
    static func administratorCommands(_ kind: NewItemKind, at dst: URL, in folder: URL, linkTarget: String, contents: URL?) -> [[String]] {
        NewItemCreation.administratorCommands(kind, at: dst, in: folder, linkTarget: linkTarget, contents: contents)
    }

    /// What to say about a new item's name in a folder elsewhere: nothing, a note (the service keeps both), or an error.
    static func nameProblem(_ name: String, names: Set<String>, in folder: URL) -> (message: String, isError: Bool)? {
        let duplicates = CloudProviderDescriptor.descriptor(for: folder)?.allowsDuplicateNames ?? false
        if duplicates {
            return names.contains(name) ? ("“\(name)” is already in this folder. Both will be kept.", false) : nil
        }
        let taken = names.contains { $0.compare(name, options: [.caseInsensitive]) == .orderedSame }
        return taken ? ("An item named “\(name)” is already in this folder.", true) : nil
    }

    private func validate() {
        if let named {
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let problem = Self.nameProblem(name, names: named.names, in: folder)
            message.stringValue = problem?.message ?? ""
            message.textColor = problem?.isError == true ? Theme.negativeText : Theme.neutralText
            createButton?.isEnabled = !name.isEmpty && problem?.isError != true
            return
        }
        // The name it will have: "Link" is taken when "Link.webloc" is there.
        // This is advisory and deliberately performs no filesystem IO. The exclusive create is authoritative.
        let lexical = FileName.validate(finalName, for: kind == .folder ? .multiComponent : .local)
        let res: (message: String, isError: Bool)? =
            finalName.trimmingCharacters(in: .whitespaces).isEmpty
            ? ("", true)
            : lexical.map { ($0.message(for: finalName), $0.isError) }
                ?? (knownNames.contains(finalName) ? ("A file or folder with this name already exists.", true) : nil)
        message.stringValue = res?.message ?? ""
        message.textColor = (res?.isError ?? false) ? Theme.negativeText : Theme.neutralText
        // Links need a target: an empty one would make a dangling symlink or an empty .webloc.
        let missingTarget = (kind == .link || kind == .urlLink) && targetField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        createButton?.isEnabled = !(res?.isError ?? false) && !missingTarget
    }
}

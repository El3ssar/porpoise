import AppKit
import PorpoiseCore
import PorpoiseServices

/// Retain the pane and exact selection shown when the menu or Shortcut was invoked.
@MainActor struct CustomToolPane {
    private weak var browser: MainWindowController?
    private weak var pane: ViewContainer?
    private let folder: URL
    private let other: URL?
    private let selection: Set<URL>
    private let usesSelection: Bool
    private let usesOther: Bool

    init(_ browser: MainWindowController, tool: CustomTool) {
        self.browser = browser
        pane = browser.view
        folder = browser.view.url
        other = browser.tab.inactive?.url
        selection = browser.view.model.selection
        usesSelection = tool.selection != .folder
        usesOther = tool.arguments.contains("{otherFolder}")
    }

    func isCurrent() -> Bool {
        guard let browser, let pane, browser.tabs.indices.contains(browser.current),
            browser.view === pane, pane.url == folder,
            !usesSelection || pane.model.selection == selection,
            !usesOther || browser.tab.inactive?.url == other
        else { return false }
        return true
    }

    func matches(_ context: CustomToolContext) -> Bool {
        isCurrent() && context.folder == folder && (!usesOther || context.otherFolder == other)
            && (!usesSelection || (context.items.count == selection.count && Set(context.items.map(\.url)) == selection))
    }
}

extension MainWindowController {
    var customToolContext: CustomToolContext {
        CustomToolContext(folder: view.url, otherFolder: tab.inactive?.url, items: view.model.selectedItems)
    }
    func customToolMenu(_ placement: CustomTool.Placement) -> NSMenu {
        let menu = NSMenu(title: "Custom Tools")
        let tools = Settings.shared.customTools.filter { $0.placements.contains(placement) }
        guard !tools.isEmpty else { return menu }
        for tool in tools {
            let item = NSMenuItem(title: tool.name, action: #selector(runCustomTool(_:)), keyEquivalent: "")
            item.representedObject = tool; item.target = self
            let reason = customToolAvailability.reason(for: tool, in: self) { [weak self, weak item] in
                guard let self, let item else { return }
                item.toolTip = self.customToolAvailability.preparedReason(for: tool.id)
                item.isEnabled = item.toolTip == nil
            }
            item.isEnabled = reason == nil
            item.toolTip = reason
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        return menu
    }
    @objc func runCustomTool(_ sender: NSMenuItem) {
        guard let tool = sender.representedObject as? CustomTool,
            Settings.shared.customTools.first(where: { $0.id == tool.id }) == tool
        else { return }
        executeCustomTool(tool)
    }
    func executeCustomTool(_ tool: CustomTool) {
        // Snapshot value types now; selection extraction and matching run off-main before showing any sheet.
        let folder = view.url, other = tab.inactive?.url, rows = view.model.rows, selection = view.model.selection
        let pane = CustomToolPane(self, tool: tool)
        Task { @MainActor [weak self] in
            do {
                let (context, targets) = try await Task.detached(priority: .userInitiated) {
                    let items = rows.compactMap { selection.contains($0.item.url) ? $0.item : nil }
                    let context = CustomToolContext(folder: folder, otherFolder: other, items: items)
                    return (context, try CustomToolTargets.capture(tool: tool, context: context))
                }.value
                guard pane.matches(context) else { throw CustomToolTargets.stale }
                self?.presentCustomTool(tool, context: context, pane: pane, targets: targets)
            } catch { self?.reportError(error.localizedDescription) }
        }
    }
    private func presentCustomTool(_ tool: CustomTool, context: CustomToolContext, pane: CustomToolPane, targets: CustomToolTargets) {
        let run: (String?) -> Void = { [weak self] value in
            Task { @MainActor in
                do {
                    try await CustomToolRunner.shared.start(
                        id: tool.id, context: context, value: value, confirmedLargeSelection: true,
                        approvedTool: tool, approvedTargets: targets, stillCurrent: { pane.isCurrent() })
                    ActivityWindowController.shared.showTools()
                } catch { self?.reportError(error.localizedDescription) }
            }
        }
        let prompt = { [weak self] in
            guard !tool.prompt.isEmpty else { run(nil); return }
            let alert = NSAlert(); alert.messageText = tool.name; alert.informativeText = tool.prompt
            let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 360, height: 24))
            field.setAccessibilityLabel(tool.prompt); alert.accessoryView = field
            alert.addButton(withTitle: "Run"); alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            alert.runSheet(for: self?.window) { response in if response == .alertFirstButtonReturn { run(field.stringValue) } }
        }
        guard tool.selection != .folder && context.needsConfirmation else { prompt(); return }
        let alert = NSAlert(); alert.messageText = "Run “\(tool.name)” on \(context.items.count) items?"
        alert.informativeText = "The command will receive every selected path. Changes made by custom tools cannot be undone by Porpoise."
        alert.addButton(withTitle: "Continue"); alert.addButton(withTitle: "Cancel")
        alert.runSheet(for: window) { response in if response == .alertFirstButtonReturn { prompt() } }
    }
    @objc func showCustomTools(_ sender: Any?) { AppDelegate.shared.showSettings(page: "Keyboard", section: "Custom tools") }
    @objc func showToolbarCustomTools(_ sender: Any?) {
        let menu = customToolMenu(.toolbar)
        if menu.items.isEmpty {
            menu.addItem(NSMenuItem(title: "Configure Custom Tools…", action: #selector(showCustomTools(_:)), keyEquivalent: ""))
        }
        if let button = sender as? NSView { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button) }
    }
}

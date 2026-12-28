import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@MainActor private func commandControls(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(commandControls)
}

/// Exercise the actual command surfaces without displaying any windows or submitting a rename.
@MainActor func captureCommands(_ dark: Bool, _ wc: MainWindowController) async throws {
    try #require(Settings.isTesting)
    let images = wc.tab.primary.model.items.filter { $0.fileExtension == "png" }.sorted { $0.name < $1.name }
    let file = try #require(images.first { $0.name == "Fuji.png" })
    let properties = PropertiesWindow(urls: [file.url], items: [file])
    properties.trackFocus(over: wc.window)
    let inspector = try #require(properties.window)
    defer { inspector.close() }
    try #require(await eventually { !properties.localItems.isEmpty })
    try await Task.sleep(for: .milliseconds(150))
    try GlassCapture.save(inspector, scene: 30, dark: dark, over: wc.window)

    let rename = BatchRenameDialog(images.map(\.url), items: images) { _ in Issue.record("Capture must never execute a rename") }
    defer { rename.testFinish() }
    let sheet = try #require(rename.window)
    let editor = try #require(sheet.contentView)
    let popup = try #require(commandControls(editor).compactMap { $0 as? NSPopUpButton }.first { $0.item(withTitle: "Name template") != nil })
    popup.selectItem(withTitle: "Name template")
    try #require(popup.sendAction(popup.action, to: popup.target))
    let template = try #require(commandControls(editor).compactMap { $0 as? NSTextField }.first { $0.placeholderString == "Template" })
    template.stringValue = "Japan – {name}"
    template.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: template))
    try #require(await eventually { rename.testCanApply })
    #expect(rename.testPlan?.changes.count == 6)
    sheet.contentView?.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    try GlassCapture.save(sheet, scene: 31, dark: dark, over: wc.window, sheet: true)

    let previous = NSApp.mainMenu
    NSApp.mainMenu = AppDelegate.shared.buildMainMenu()
    defer { NSApp.mainMenu = previous; MenuCommandRegistry.shared.refresh(fillDynamic: false) }
    let palette = CommandPalette(owner: wc)
    let window = try #require(palette.window)
    defer { window.close() }
    let content = try #require(window.contentView)
    let field = try #require(commandControls(content).compactMap { $0 as? NSSearchField }.first)
    field.stringValue = "new"
    palette.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    let table = try #require(commandControls(content).compactMap { $0 as? NSTableView }.first)
    #expect(table.numberOfRows >= 6 && table.selectedRow == 0)
    try GlassCapture.save(window, scene: 32, dark: dark, over: wc.window)
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassCommandTests {
    @Test func commandLabelsStayCenteredInTallRows() {
        _ = NSApplication.shared
        for (height, inset) in [(CGFloat(40), CGFloat.zero), (CGFloat(52), Tokens.Space.m)] {
            let label = NSTextField(labelWithString: "Rename")
            let cell = CommandTextCell(label, trailingInset: inset)
            cell.frame = NSRect(x: 0, y: 0, width: 106, height: height)
            cell.layoutSubtreeIfNeeded()
            let aligned = label.alignmentRect(forFrame: label.frame)
            #expect(abs(aligned.midY - cell.bounds.midY) <= 0.5)
            #expect(aligned.height > 0 && aligned.height < height)
            #expect(abs(aligned.maxX - cell.bounds.maxX + inset) <= 0.5)
        }
    }

    @Test func ruleOrderingButtonsStayInSyncWithThePipeline() throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        let files = [try scratch.file("a.txt"), try scratch.file("b.txt")]
        let dialog = BatchRenameDialog(files) { _ in Issue.record("The preview should not write to the files") }
        defer { dialog.testFinish() }
        let root = try #require(dialog.window?.contentView)
        func buttons(_ name: String) -> [NSButton] {
            commandControls(root).compactMap { $0 as? NSButton }.filter { $0.accessibilityLabel() == name }
        }
        let up = "Move rule earlier", down = "Move rule later"
        #expect(buttons(up).map(\.isEnabled) == [false])
        #expect(buttons(down).map(\.isEnabled) == [false])
        let add = try #require(commandControls(root).compactMap { $0 as? NSButton }.first { $0.title == "Add Rule" })
        add.performClick(nil)
        #expect(buttons(up).map(\.isEnabled) == [false, true])
        #expect(buttons(down).map(\.isEnabled) == [true, false])
        let remove = try #require(buttons("Remove rule").first)
        remove.performClick(nil)
        #expect(buttons(up).map(\.isEnabled) == [false])
        #expect(buttons(down).map(\.isEnabled) == [false])
        #expect(scratch.listing("") == ["a.txt", "b.txt"])
    }
}

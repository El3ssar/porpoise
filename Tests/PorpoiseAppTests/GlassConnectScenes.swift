import AppKit
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

@MainActor func captureConnect(_ dark: Bool, _ wc: MainWindowController) async throws {
    try #require(Settings.isTesting)
    let key = "dropboxAppKey"
    let original = Settings.store.object(forKey: key)
    Settings.store.set("fixture", forKey: key)
    defer {
        if let original { Settings.store.set(original, forKey: key) } else { Settings.store.removeObject(forKey: key) }
    }
    let connect = ConnectSheet(open: { _ in Issue.record("Capturing a sheet must not connect") })
    defer { connect.close(nil) }
    connect.show(.pick)
    let panel = try #require(connect.window)
    try GlassCapture.save(panel, scene: 33, dark: dark, over: wc.window, sheet: true)

    // The path is for display only. Never submit the creation request.
    let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Pictures/Japan", isDirectory: true)
    let dialog = NewItemDialog(kind: .folder, folder: folder)
    let sheet = dialog.folderPanel()
    let content = try #require(sheet.contentView)
    let name = try #require(content.subviews.first { $0.identifier?.rawValue == "folder-name" } as? NSTextField)
    name.stringValue = "Prints for review"
    dialog.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: name))
    try GlassCapture.save(sheet, scene: 34, dark: dark, over: wc.window, sheet: true)

    connect.show(.server(.sftp))
    let form = try #require(connect.form)
    let fields = ["studio.example.com", "22", "studio", "/home/studio/prints", "Studio prints"]
    for (row, value) in fields.enumerated() {
        let field = try #require(form.view.cell(atColumnIndex: 1, rowIndex: row).contentView as? NSTextField)
        field.stringValue = value
    }
    try GlassCapture.save(panel, scene: 35, dark: dark, over: wc.window, sheet: true)
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassEntryTests {
    @Test func validatesFolderNamesWithoutSubmitting() throws {
        _ = NSApplication.shared
        let dialog = NewItemDialog(kind: .folder, folder: URL(fileURLWithPath: "/Pictures/Japan"))
        let panel = dialog.folderPanel()
        let content = try #require(panel.contentView)
        let field = try #require(content.subviews.first { $0.identifier?.rawValue == "folder-name" } as? NSTextField)
        let buttons = content.subviews.compactMap { $0 as? NSButton }
        let create = try #require(buttons.first { $0.title == "Create" })
        #expect(create.keyEquivalent == "\r")
        #expect(buttons.contains { $0.title == "Cancel" && $0.keyEquivalent == "\u{1b}" })
        #expect(panel.initialFirstResponder === field)
        #expect(content.bounds.size == CGSize(width: 452, height: 222))
        for (name, allowed) in [("", false), ("Prints for review", true), ("   ", false), ("Proofs/Final", true)] {
            field.stringValue = name
            dialog.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            #expect(create.isEnabled == allowed)
        }
    }

    @Test func switchingPagesKeepsAllServerFieldsVisible() throws {
        _ = NSApplication.shared
        let sheet = ConnectSheet(open: { _ in Issue.record("Unexpected connection") })
        defer { sheet.close(nil) }
        for kind in ConnectSheet.ServerKind.allCases where kind != .s3 {
            sheet.show(.server(kind))
            let content = try #require(sheet.window?.contentView)
            content.layoutSubtreeIfNeeded()
            let grid = try #require(sheet.form?.view)
            for i in 0..<grid.numberOfRows {
                let field = try #require(grid.cell(atColumnIndex: 1, rowIndex: i).contentView)
                #expect(!field.bounds.isEmpty)
                #expect(content.bounds.contains(field.convert(field.bounds, to: content)))
            }
            sheet.show(.pick)
        }
    }
}

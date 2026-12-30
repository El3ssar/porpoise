import AppKit
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

@MainActor @Suite(.serialized, .isolatedSettings) struct ConnectAttemptTests {
    private func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    private func start(_ sheet: ConnectSheet) throws {
        let content = try #require(sheet.window?.contentView)
        let tile = try #require(views(content).compactMap { $0 as? ConnectTile }.first { $0.identifier?.rawValue == "tile-googleDrive" })
        try #require(tile.accessibilityPerformPress())
    }

    private func button(_ sheet: ConnectSheet, _ suffix: String) throws -> NSButton {
        let content = try #require(sheet.window?.contentView)
        return try #require(views(content).compactMap { $0 as? NSButton }.first { $0.title.hasSuffix(suffix) })
    }

    @Test func cancelledAttemptCannotOpenBrowserOrDismissNextAttempt() throws {
        _ = NSApplication.shared
        var sendURL = [(URL) -> Void]()
        var complete = [(Result<CloudAccount, CloudConnectError>) -> Void]()
        var cancelled = [Int]()
        var opened = [URL]()
        let sheet = ConnectSheet(
            open: { _ in Issue.record("Unexpected navigation") },
            connect: { _, browser, done in
                let index = sendURL.count
                sendURL.append(browser)
                complete.append(done)
                return { cancelled.append(index) }
            },
            launchBrowser: { opened.append($0) })
        sheet.show(.pick)
        try start(sheet)
        try #require(sendURL.count == 1)
        let first = try #require(URL(string: "https://example.test/first"))
        let second = try #require(URL(string: "https://example.test/second"))
        sendURL[0](first)
        #expect(opened == [first])
        let cancel = try button(sheet, "Cancel")
        try #require(cancel.sendAction(cancel.action, to: cancel.target))
        #expect(cancelled == [0])
        try start(sheet)
        try #require(sendURL.count == 2)
        let again = try button(sheet, "Open Again")
        #expect(!again.isEnabled)
        sendURL[0](first)
        complete[0](.failure(.cancelled))
        #expect(opened == [first])
        #expect(!again.isEnabled)
        #expect(sheet.page == .waiting(.googleDrive))
        sendURL[1](second)
        try #require(again.isEnabled)
        try #require(again.sendAction(again.action, to: again.target))
        #expect(opened == [first, second, second])
        sheet.close(nil)
        #expect(cancelled == [0, 1])
        sendURL[1](second)
        complete[1](.failure(.failed("Late failure")))
        #expect(opened == [first, second, second])
        #expect(sheet.page == .waiting(.googleDrive))
    }

    @Test func synchronousCompletionLeavesNoCancellationHandler() throws {
        _ = NSApplication.shared
        let sheet = ConnectSheet(
            open: { _ in Issue.record("Unexpected navigation") },
            connect: { _, _, done in
                done(.failure(.failed("Unavailable")))
                return { Issue.record("Cancelled a completed attempt") }
            })
        sheet.show(.pick)
        try start(sheet)
        #expect(sheet.page == .failed(.googleDrive, "Unavailable"))
        sheet.close(nil)
    }
}

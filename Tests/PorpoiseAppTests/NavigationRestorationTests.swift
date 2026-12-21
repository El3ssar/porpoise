import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct NavigationRestorationTests {
    private final class Source: LocationContentSource {
        let location: URL
        let items: [FileItem]
        var held = false
        var deliveries: [() -> Void] = []
        var traits: LocationTraits { LocationTraits() }
        init(_ location: URL, count: Int) {
            self.location = location
            items = (0..<count).map { FileItem(url: location.appendingPathComponent("file-\($0).txt"), name: "file-\($0).txt", isDirectory: false) }
        }
        func load(_ folder: URL, expanded: Set<URL>, deliver: @escaping (LocationListing) -> Void) -> LocationLoad {
            let items = self.items
            let publish = {
                deliver(LocationListing(items: items, entryKeys: Dictionary(uniqueKeysWithValues: items.map { ($0.url, $0.url.path) })))
            }
            if held { deliveries.append(publish) } else { publish() }
            return LocationLoad()
        }
        func finish() {
            let ready = deliveries
            deliveries = []
            ready.forEach { $0() }
        }
    }

    private func pane(_ scratch: Scratch, count: Int = 100) async throws -> (ViewContainer, NSWindow, Source, Source) {
        _ = NSApplication.shared
        Settings.shared.folderSizeMode = .none
        Settings.shared.showGitStatus = false
        var style = ViewProperties()
        style.mode = .details
        style.previews = false
        ViewStyleStore().common = style
        let pane = ViewContainer(url: scratch.url)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        try #require(await eventually { !pane.model.isLoading })
        let a = Source(scratch.url.appendingPathComponent("A", isDirectory: true), count: count)
        let b = Source(scratch.url.appendingPathComponent("B", isDirectory: true), count: 2)
        pane.model.sourceFactory = { url, _ in url.path == a.location.path ? a : b }
        return (pane, window, a, b)
    }

    @Test(arguments: [ViewMode.icons, .compact])
    func changingModeWithoutSelectionKeepsTheVisibleFile(mode: ViewMode) async throws {
        let scratch = try Scratch("mode-continuity")
        let (pane, window, a, _) = try await pane(scratch, count: 400)
        defer { window.close() }
        pane.setURL(a.location)
        pane.layoutSubtreeIfNeeded()
        pane.list.scroll(CGPoint(x: 0, y: 6500))
        let visible = pane.list.visibleRect
        let first = try #require(pane.list.candidateIndexes(in: visible).first)
        try #require(first > 0 && pane.model.selection.isEmpty && pane.model.currentURL == nil)
        let file = pane.model.rows[first].item.url
        pane.setMode(mode)
        pane.layoutSubtreeIfNeeded()
        let index = try #require(pane.model.index(of: file))
        #expect(pane.list.frames[index].intersects(pane.list.visibleRect))
        #expect(pane.model.selection.isEmpty && pane.model.currentURL == nil)
    }

    @Test func repeatedVisitsRestoreTheirOwnSelectionAnchorAndScroll() async throws {
        let scratch = try Scratch("history-repeated")
        let (pane, window, a, b) = try await pane(scratch)
        defer { window.close() }
        pane.setURL(a.location)
        pane.layoutSubtreeIfNeeded()
        let first = a.items[21].url, second = a.items[22].url, later = a.items[51].url
        pane.model.selection = [first, second]
        pane.model.anchorURL = first
        pane.model.currentURL = second
        pane.list.scroll(CGPoint(x: 0, y: 450))
        let firstOrigin = pane.list.visibleRect.origin
        pane.setURL(b.location)
        pane.setURL(a.location)
        pane.model.selection = [later]
        pane.model.anchorURL = later
        pane.model.currentURL = later
        pane.list.scroll(CGPoint(x: 0, y: 950))
        let laterOrigin = pane.list.visibleRect.origin
        try #require(laterOrigin != firstOrigin)

        pane.goBack(2)
        #expect(pane.model.selection == [first, second])
        #expect(pane.model.anchorURL == first && pane.model.currentURL == second)
        #expect(pane.list.visibleRect.origin == firstOrigin)
        pane.goForward(2)
        #expect(pane.model.selection == [later])
        #expect(pane.model.currentURL == later && pane.model.anchorURL == later)
        #expect(pane.list.visibleRect.origin == laterOrigin)
    }

    @Test func delayedReturnDropsMissingSelectionsAndKeepsSurvivors() async throws {
        let scratch = try Scratch("history-selection")
        let (pane, window, a, b) = try await pane(scratch)
        defer { window.close() }
        pane.setURL(a.location)
        let kept = a.items[1].url, gone = a.items[8].url
        pane.model.selection = [kept, gone]
        pane.model.currentURL = gone
        pane.model.anchorURL = kept
        pane.setURL(b.location)
        let replacement = Source(a.location, count: 3)
        replacement.held = true
        pane.model.sourceFactory = { url, _ in url.path == a.location.path ? replacement : b }
        pane.goBack()
        pane.goForward()
        pane.goBack()
        replacement.finish()
        #expect(pane.model.selection == [kept])
        #expect(pane.model.anchorURL == kept)
        #expect(pane.model.currentURL != gone)
    }

    @Test func newInputWinsRestoration() async throws {
        let scratch = try Scratch("history-keys")
        let (pane, window, a, b) = try await pane(scratch)
        defer { window.close() }
        pane.setURL(b.location)
        pane.list.select(b.items[1].url)
        pane.setURL(a.location)
        b.held = true
        pane.goBack()
        try #require(pane.model.isLoading && !b.deliveries.isEmpty)
        pane.goForward()
        pane.layoutSubtreeIfNeeded()
        let rows = pane.model.rows
        try #require(rows.count == 100)
        pane.setMode(.icons)
        pane.layoutSubtreeIfNeeded()
        pane.setMode(.details)
        pane.layoutSubtreeIfNeeded()
        pane.list.select(rows[40].item.url)
        #if M3_ACCEPTANCE
        var notifications: [String] = []
        pane.list.postFocusForTesting = { element, notification in
            if notification == .focusedUIElementChanged { notifications.append(element.accessibilityIdentifier()) }
        }
        #endif
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125))
        pane.list.keyDown(with: event)
        let current = rows[41].item.url
        try #require(pane.model.currentURL == current)
        pane.list.scroll(CGPoint(x: 0, y: 760))
        let origin = pane.list.visibleRect.origin
        try #require(origin.y > 0)
        b.finish()
        #expect(pane.model.currentURL == current && pane.model.anchorURL == rows[40].item.url)
        #expect(pane.model.selection == [rows[40].item.url, current])
        #expect(pane.list.visibleRect.origin == origin && pane.url == a.location)
        #if M3_ACCEPTANCE
        #expect(notifications.last == current.absoluteString)
        #endif
        pane.goBack()
        b.finish()
        #expect(pane.model.currentURL == b.items[1].url)
    }

    @Test func quickBackForwardDoesNotOverwriteTheUnfinishedRestoration() async throws {
        let scratch = try Scratch("history-intent")
        let (pane, window, a, b) = try await pane(scratch)
        defer { window.close() }
        pane.setURL(a.location)
        pane.layoutSubtreeIfNeeded()
        let current = a.items[50].url
        pane.model.currentURL = current
        pane.list.scroll(CGPoint(x: 0, y: 600))
        let origin = pane.list.visibleRect.origin
        try #require(origin.y > 0)
        pane.setURL(b.location)
        a.held = true
        pane.goBack()
        #expect(pane.model.isLoading && pane.scrollOrigin == origin)
        pane.goForward()
        pane.goBack()
        #expect(pane.model.isLoading && pane.scrollOrigin == origin)
        a.finish()
        #expect(!pane.model.isLoading && pane.model.currentURL == current)
        #expect(pane.list.visibleRect.origin == origin)
        #expect(!window.isVisible && !window.isKeyWindow)
    }

    @Test(arguments: [false, true])
    func deferredColumnSelectionBelongsToItsOriginalVisit(changeVisit: Bool) async throws {
        let scratch = try Scratch("column-history-generation")
        let (pane, window, a, b) = try await pane(scratch)
        defer { window.close() }
        a.held = true
        b.held = true
        pane.setURL(a.location)
        let browser = ColumnBrowserView(container: pane)
        let old = a.items[0].url
        browser.apply(
            .init(root: a.location, focused: a.location, sizes: [], previewWidth: nil, selection: [old], current: old, anchor: old, origins: [:]))
        if changeVisit {
            pane.setURL(b.location)
            pane.setURL(a.location)
        }
        a.finish()
        #expect(!pane.model.isLoading)
        if changeVisit {
            #expect(pane.model.selection.isEmpty && pane.model.currentURL == nil && pane.model.anchorURL == nil)
        } else {
            #expect(pane.model.selection == [old] && pane.model.currentURL == old && pane.model.anchorURL == old)
        }
        #expect(!window.isVisible && !window.isKeyWindow)
    }
}

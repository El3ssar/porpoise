import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@MainActor @Suite(.serialized, .isolatedSettings) struct InteractionContinuityTests {
    private func key(_ code: UInt16, in list: ItemListView, text: String = "") throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        list.keyDown(with: event)
    }

    @Test func storageHasOneAccessibleActionOnlyWhenVisible() throws {
        _ = NSApplication.shared
        let previous = KeyboardAccess.isFull
        KeyboardAccess.isFull = { true }
        defer { KeyboardAccess.isFull = previous }
        let bar = StatusBarView(frame: CGRect(x: 0, y: 0, width: 900, height: StatusBarView.height))
        var clicks = 0
        bar.onDiskClick = { clicks += 1 }
        bar.freeSpaceText = "16 GB free"
        bar.layoutSubtreeIfNeeded()
        let button = try #require(bar.subviews.first { $0.accessibilityLabel() == "Open Storage" })
        #expect(button.accessibilityRole() == .button && button.canBecomeKeyView)
        #expect(button.accessibilityValue() as? String == "16 GB free")
        #expect(button.accessibilityPerformPress() && clicks == 1)
        button.keyDown(
            with: try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
        #expect(clicks == 2)
        bar.frame.size.width = 120
        bar.layoutSubtreeIfNeeded()
        #expect(button.isHidden && !button.canBecomeKeyView && !button.accessibilityPerformPress())
        bar.frame.size.width = 900
        bar.mode = .small
        bar.layoutSubtreeIfNeeded()
        #expect(button.isHidden && clicks == 2)
    }

    @Test func selectionObserversSeeTheNewFocusAndRangeAnchor() async throws {
        let scratch = try Scratch("selection-observers")
        for name in ["a", "b", "c"] { try scratch.file(name) }
        let model = try await DirectoryModel.loaded(scratch.url)
        let controller = ItemSelectionController(model: model)
        let urls = model.rows.map { $0.item.url }
        var state: (URL?, URL?)?
        model.onSelectionChanged = { [weak model] in state = (model?.currentURL, model?.anchorURL) }
        controller.select(urls[0])
        #expect(state?.0 == urls[0] && state?.1 == urls[0])
        controller.move(to: 2, extend: true)
        #expect(state?.0 == urls[2] && state?.1 == urls[0])
        controller.click(1, modifiers: .command)
        #expect(state?.0 == urls[1] && state?.1 == urls[1])
        controller.toggle(urls[2])
        #expect(state?.0 == urls[2] && state?.1 == urls[2])
        controller.contextClick(1)
        #expect(state?.0 == urls[1] && state?.1 == urls[2])
    }

    private final class Delegate: ItemListViewDelegate {
        var opened: [URL] = []
        func itemList(_ view: ItemListView, open items: [FileItem], inNewTab: Bool) { opened += items.map(\.url) }
        func itemList(_ view: ItemListView, menuFor item: FileItem?) -> NSMenu? {
            return NSMenu(title: item?.name ?? "")
        }
        func itemList(_ view: ItemListView, drop urls: [URL], onto folder: URL, operation: NSDragOperation, event: NSEvent?) {}
        func itemList(_ view: ItemListView, rename item: FileItem, to name: String) {}
        func itemListDidBecomeActive(_ view: ItemListView) {}
        func itemList(_ view: ItemListView, hovered item: FileItem?) {}
        func itemListBackgroundDoubleClicked(_ view: ItemListView) {}
        func itemList(_ view: ItemListView, middleClicked item: FileItem) {}
        func itemListQuickLook(_ view: ItemListView) {}
    }

    @Test func retainedAccessibilityRowsFollowFilesAndExpireWhenRemoved() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("retained-rows")
        for name in ["a", "b", "c"] { try scratch.file(name) }
        let model = try await DirectoryModel.loaded(scratch.url)
        model.props.mode = .details
        model.props.sortRole = .name
        model.props.sortOrder = .ascending
        let list = ItemListView(model: model)
        list.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        list.computeLayout()
        let children = try #require(list.accessibilityChildren() as? [ItemAccessibilityElement])
        let first = try #require(children.first)
        let url = model.rows[0].item.url
        model.props.sortOrder = .descending
        list.computeLayout()
        let recorder = Delegate()
        list.delegate = recorder
        try #require(model.rows[0].item.url != url && model.rows[2].item.url == url)
        #expect(first.accessibilityPerformPress())
        #expect(recorder.opened == [url])
        #expect(first.accessibilityLabel() == url.lastPathComponent)
        #expect(first.accessibilityFrameInParentSpace() == list.frames[2])
        first.setAccessibilitySelected(true)
        #expect(model.selection == [url])
        let winner = model.rows[0].item
        model.searchResults = [winner]
        list.computeLayout()
        #expect(first.accessibilityFrameInParentSpace() == .zero)
        #expect(!first.isAccessibilitySelected())
        #if M3_ACCEPTANCE
        var notifications: [String] = []
        list.postFocusForTesting = { element, notification in
            if notification == .focusedUIElementChanged { notifications.append(element.accessibilityIdentifier()) }
        }
        model.onSelectionChanged = { [weak list] in list?.accessibilitySelectionChanged() }
        #endif
        try key(125, in: list)
        let selected = try #require(list.accessibilitySelectedChildren() as? [ItemAccessibilityElement])
        try #require(selected.count == 1)
        #expect(selected[0].accessibilityRole() == .row && selected[0].accessibilityLabel() == winner.name)
        #if M3_ACCEPTANCE
        #expect(notifications.last == winner.url.absoluteString)
        #endif
        #expect(selected[0].accessibilityPerformPress())
        #expect(!first.accessibilityPerformPress())
        #expect(recorder.opened == [url, winner.url])
        first.setAccessibilitySelected(true)
        #expect(model.currentURL == winner.url && model.anchorURL == winner.url && model.selection == [winner.url])
    }

    @Test func typeAheadDoesNotCarryIntoAnotherFolder() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("prefix")
        let folder = try scratch.folder("folder")
        try scratch.file("folder/banana.txt")
        let pane = ViewContainer(url: scratch.url)
        pane.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        try #require(await eventually { !pane.model.isLoading })
        try key(3, in: pane.list, text: "f")
        pane.setURL(folder)
        try #require(await eventually { !pane.model.isLoading })
        #expect(pane.list.typeAhead.isEmpty)
        try key(11, in: pane.list, text: "b")
        #expect(pane.model.currentURL?.lastPathComponent == "banana.txt")
        try key(53, in: pane.list)
        #expect(pane.list.typeAhead.isEmpty)
    }

    @Test func iconPageKeysMoveByOneViewportWithOverlap() throws {
        _ = NSApplication.shared
        let scratch = try Scratch("pages")
        let model = DirectoryModel(location: scratch.url, prefetchFolders: false)
        model.props.mode = .icons
        model.searchResults = (0..<500).map { i in
            FileItem(url: scratch.path("item-\(i)"), name: "item-\(i)", isDirectory: false)
        }
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 800, height: 740))
        let list = ItemListView(model: model)
        scroll.documentView = list
        list.computeLayout()
        list.select(model.rows[0].item.url)
        let height = list.frames[0].height
        let page = max(1, Int(list.visibleHeight / height) - 1)
        try #require(page > 1)
        try key(121, in: list)
        #expect(model.currentURL == model.rows[page * list.columns].item.url)
        try key(116, in: list)
        #expect(model.currentURL == model.rows[0].item.url)
    }
}

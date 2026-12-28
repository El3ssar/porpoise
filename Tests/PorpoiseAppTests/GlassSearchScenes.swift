import AppKit
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor func captureSearch(_ dark: Bool, _ wc: MainWindowController) async throws {
    let pane = wc.view
    let bar = pane.searchBar
    let window = try #require(wc.window)
    try #require(Settings.isTesting)
    try #require(pane.url.pathComponents.suffix(3) == ["Home", "Pictures", "Japan"])
    try #require(pane.url.pathComponents.dropLast(3).last?.hasPrefix("porpoise-test-") == true)
    try #require(!bar.everywhere && !bar.contents)
    let previous = pane.configureSearchForTesting
    pane.configureSearchForTesting = {
        $0.usesIndex = false
        $0.folderTools = nil
    }
    defer {
        pane.closeSearch()
        pane.configureSearchForTesting = previous
    }
    pane.showSearch()
    bar.field.stringValue = ".png"
    bar.chooseKind(.png)
    try #require(await eventually { pane.model.isSearching && pane.model.rows.count == 6 && pane.statusBar.progress == nil })
    try #require(pane.model.rows.allSatisfy { $0.item.name.hasSuffix(".png") })
    let selected = try #require(pane.model.rows.first { $0.item.name == "Fuji.png" }?.item.url)
    pane.list.select(selected)
    window.makeFirstResponder(pane.list)
    try GlassCapture.save(window, scene: 4, dark: dark)

    bar.field.stringValue = "snowfall"
    bar.fire()
    try #require(await eventually { pane.model.isSearching && pane.model.rows.isEmpty && pane.listState.showsEmptySearch })
    try GlassCapture.save(window, scene: 38, dark: dark)
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassSearchTests {
    init() { NSApplication.shared.setActivationPolicy(.prohibited) }

    @Test func toolbarCentersNativeQueryPlaceholderAndEditorWithoutShrinkingTheClickTarget() throws {
        let scratch = try Scratch()
        let controller = MainWindowController(urls: [scratch.url])
        let window = try #require(controller.window)
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 1200, height: 750))
        controller.rebuildPanels()
        window.layoutIfNeeded()
        let pane = controller.view
        pane.showSearch()
        defer { pane.closeSearch() }
        let field = pane.searchBar.field
        for value in ["", ".png", "snowfall"] {
            window.makeFirstResponder(pane.list)
            field.stringValue = value
            controller.toolbar.needsLayout = true
            window.layoutIfNeeded()
            let host = try #require(field.superview)
            try #require(field.isDescendant(of: controller.toolbar))
            #expect(!field.isBezeled)
            #expect(field.frame.height == field.intrinsicContentSize.height)
            #expect(abs(field.frame.midY - host.bounds.midY) <= 0.5)
            for y in [host.bounds.minY + 2, host.bounds.maxY - 2] {
                #expect(field.hitTest(NSPoint(x: field.frame.midX, y: y)) === field)
            }
            try #require(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            #expect(abs(editor.convert(editor.bounds, to: host).midY - host.bounds.midY) <= 0.5)
        }
    }

    @Test func customizationReturnsFieldToPaneAndRestoresIt() throws {
        let scratch = try Scratch()
        let controller = MainWindowController(urls: [scratch.url])
        let window = try #require(controller.window)
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 1200, height: 750))
        controller.rebuildPanels()
        window.layoutIfNeeded()
        let pane = controller.view
        let bar = pane.searchBar
        pane.showSearch()
        defer { pane.closeSearch() }
        bar.field.stringValue = "snowfall"
        func refresh() {
            controller.toolbar.needsLayout = true
            controller.toolbar.layoutSubtreeIfNeeded()
            pane.layoutSubtreeIfNeeded()
        }
        refresh()
        #expect(bar.field.isDescendant(of: controller.toolbar))
        #expect(!bar.resultsHeader.isHidden)
        Settings.shared.toolbarCommands = [.back, .forward, .location, .search]
        refresh()
        #expect(bar.field.superview === bar)
        #expect(!bar.field.isHiddenOrHasHiddenAncestor)
        #expect(bar.resultsHeader.isHidden)
        #expect(bar.field.stringValue == "snowfall")
        Settings.shared.toolbarCommands = Settings.shared.defaultToolbarCommands
        refresh()
        #expect(bar.field.isDescendant(of: controller.toolbar))
        #expect(!bar.field.isHiddenOrHasHiddenAncestor)
        #expect(bar.field.stringValue == "snowfall")
    }

    @Test func explicitExtensionReplacesKindWithoutWidening() throws {
        let bar = SearchBar(frame: .zero)
        bar.chooseKind(.png)
        bar.field.stringValue = "ext:pdf"
        bar.fire()
        #expect(bar.kind == nil)
        #expect(bar.effectiveQuery == "ext:pdf")
        #expect(bar.optionsMenu().item(withTitle: "Kind") == nil)
        bar.field.stringValue = "path:ext:pdf"
        bar.chooseKind(.png)
        #expect(bar.kind == .png)
        #expect(bar.effectiveQuery == "ext:png path:ext:pdf")
    }

    @Test func savedQueriesKeepFilenameFiltersOutOfContentsAndCloud() throws {
        let bar = SearchBar(frame: .zero)
        bar.field.stringValue = "Fuji"
        bar.chooseKind(.png)
        #expect(bar.effectiveQuery == "ext:png Fuji")
        bar.toggleSavedQuery()
        #expect(bar.isSavedQuery)
        bar.contents = true
        #expect(bar.effectiveQuery == "Fuji")
        #expect(bar.optionsMenu().item(withTitle: "Saved Searches") == nil)
        bar.contents = false
        let saved = try #require(bar.optionsMenu().item(withTitle: "Saved Searches")?.submenu)
        #expect(saved.item(withTitle: "ext:png Fuji") != nil)
        bar.chooseKind(.png)
        bar.toggleSavedQuery()
        #expect(!bar.isSavedQuery)
        bar.cloudService = "Test"
        #expect(bar.effectiveQuery == "Fuji")
        #expect(bar.optionsMenu().item(withTitle: "Kind") == nil)
    }
}

#if PORPOISE_TEST_HOOKS
import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct ContentRoutingTests {
    init() { _ = NSApplication.shared }

    @Test(arguments: [false, true])
    func incrementalBodiesBypassMotionAndKeepSelection(reduced: Bool) async throws {
        let saved = Animator.reducesMotion
        Animator.reducesMotion = { reduced }
        defer { Animator.reducesMotion = saved }
        let s = try Scratch()
        try s.file("harbor.txt", "filename only")
        try s.file("harbor-body.txt", "before Harbor 7462 after")
        try s.file("body.rtf", #"{\rtf1\ansi Harbor \b 7462\b0\par}"#)
        let pane = ViewContainer(url: s.url)
        pane.frame = CGRect(x: 0, y: 0, width: 900, height: 480)
        try #require(await eventually { !pane.model.isLoading })
        var runs = [SearchRunner]()
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.folderTools = nil
            runs.append($0)
        }
        pane.showSearch()
        defer { pane.closeSearch() }
        let bar = pane.searchBar
        bar.contents = true
        bar.field.stringValue = "harbor"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        #expect(runs.isEmpty)
        let transitions = pane.list.transitions.log.count
        #expect(bar.control(bar.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try #require(runs.count == 1)
        try #require(await eventually { pane.statusBar.progress == nil && pane.model.rows.count == 2 })
        #expect(pane.model.groups.map(\.title) == ["Content matches"])
        #expect(pane.model.rows.allSatisfy { pane.model.searchSnippet(for: $0.item)?.contains("Harbor 7462") == true })
        let items = pane.model.rows.map(\.item)
        pane.model.selection = [items[0].url]
        pane.model.currentURL = items[0].url
        let extra = FileItem(url: s.path("extra"), name: "extra", isDirectory: false)
        let named = FileItem(url: s.path("harbor.txt"), name: "harbor.txt", isDirectory: false)
        runs[0].update(items + [extra, named], false)
        try #require(await eventually { pane.model.rows.count == 4 })
        #expect(pane.model.groups.map(\.title) == ["Name matches", "Content matches"])
        #expect(pane.model.groups.map(\.count) == [1, 3])
        #expect(pane.model.rows.first?.item.name == named.name)
        #expect(pane.model.rows.dropFirst().contains { $0.item.name == extra.name })
        #expect(pane.model.selection == [items[0].url])
        #expect(pane.list.transition == nil && pane.list.transitions.log.count == transitions)
        bar.field.stringValue = "Harbo[r] [0-9]{4}"
        bar.pattern = true
        #expect(runs.count == 2)
        runs[0].update([extra], true)
        try #require(await eventually { pane.statusBar.progress == nil && pane.model.rows.count == 2 })
        #expect(bar.field.stringValue == "Harbo[r] [0-9]{4}")
        #expect(pane.list.transition == nil)
        bar.field.stringValue = "["
        bar.fire()
        try #require(await eventually { pane.model.rows.isEmpty && pane.statusBar.progress == nil })
        #expect(pane.statusBar.displayText.contains("turn off Pattern"))
        bar.field.stringValue = "harbor"
        let starts = runs.count
        bar.contents = false
        #expect(bar.field.stringValue == "harbor")
        #expect(runs.count == starts + 1)
        try #require(
            await eventually {
                pane.statusBar.progress == nil && pane.model.rows.map(\.item.name).sorted() == ["harbor-body.txt", "harbor.txt"]
            })
        #expect(pane.model.groups.allSatisfy { $0.title != "Content matches" })
    }

    @Test func returnReusesActiveContentSearchAndRefreshesFinishedResults() async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        try s.file("body", "harbor")
        let pane = ViewContainer(url: s.url)
        try #require(await eventually { !pane.model.isLoading })
        var starts = 0
        pane.configureSearchForTesting = { runner in
            runner.usesIndex = false
            starts += 1
        }
        pane.showSearch()
        defer { pane.closeSearch() }
        let bar = pane.searchBar
        bar.contents = true
        bar.field.stringValue = "harbor"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        // Submit twice in the same main-actor turn so even a tiny file
        // cannot finish delivery between the two Return commands.
        #expect(bar.control(bar.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        let generation = pane.searchGeneration
        #expect(bar.control(bar.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(starts == 1 && pane.searchGeneration == generation)
        // The unfiltered folder also has one row. Wait for the sorted
        // content batch before selecting it and submitting Return again.
        try #require(
            await eventually {
                pane.model.isSearching && pane.statusBar.progress == nil && pane.model.rows.count == 1
            })
        let selected = try #require(pane.model.rows.first?.item.url)
        pane.model.selection = [selected]
        pane.model.currentURL = selected
        for edit in ["harbo", "harbor"] {
            bar.field.stringValue = edit
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
            #expect(pane.model.rows.map(\.item.url) == [selected])
            #expect(pane.model.selection == [selected])
            #expect(starts == 1)
        }
        // Submit before the main queue can process any live file event.
        try s.file("new", "harbor")
        #expect(bar.control(bar.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(starts == 2 && pane.searchGeneration != generation)
        #expect(pane.model.rows.isEmpty)
        try #require(await eventually { pane.statusBar.progress == nil && pane.model.rows.count == 2 })
        #expect(pane.model.selection == [selected])
        #expect(pane.model.currentURL == selected)
        bar.pattern = true
        #expect(starts == 3)
    }

    @Test func indexedPatternRefreshesAfterEditAndReportsTruncation() async throws {
        let s = try Scratch()
        let folder = try s.folder("docs")
        try s.file("docs/one", "marker 1")
        try s.file("docs/two", "marker 2")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [folder.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        let pane = ViewContainer(url: folder)
        try #require(await eventually { !pane.model.isLoading })
        var run: SearchRunner?
        pane.configureSearchForTesting = {
            $0.index = index; $0.resultLimit = 1; run = $0
        }
        pane.showSearch()
        defer { pane.closeSearch() }
        let bar = pane.searchBar
        bar.contents = true
        bar.pattern = true
        bar.field.stringValue = "marker [12]"
        bar.fire()
        try #require(await eventually { pane.statusBar.progress == nil && pane.model.rows.count == 1 })
        #expect(run?.usedIndex == true && run?.isTruncated == true)
        #expect(pane.statusBar.displayText.contains("Narrow"))
        try s.file("docs/one", "gone")
        try s.file("docs/two", "gone")
        try #require(await eventually { pane.statusBar.progress == nil && pane.model.rows.isEmpty && run?.isTruncated == false })
    }

    @Test func mountChangeRetiresPendingContentBatches() async throws {
        let s = try Scratch()
        let root = try s.folder("disk/docs")
        try s.file("disk/docs/original", "harbor")
        let center = NotificationCenter()
        let pane = ViewContainer(url: root, workspaceNotifications: center)
        try #require(await eventually { !pane.model.isLoading })
        var runs = [SearchRunner]()
        pane.configureSearchForTesting = { runner in
            runner.usesIndex = false
            runs.append(runner)
        }
        pane.showSearch()
        defer { pane.closeSearch() }
        pane.searchBar.contents = true
        pane.searchBar.field.stringValue = "harbor"
        pane.searchBar.fire()
        try #require(
            await eventually {
                pane.statusBar.progress == nil && pane.model.rows.map(\.item.name) == ["original"]
            })
        let old = try #require(runs.first)
        let stale = pane.model.rows.map(\.item)
        try s.file("disk/docs/original", "absent")
        try s.file("disk/docs/current", "harbor")
        center.post(
            name: NSWorkspace.didMountNotification, object: nil,
            userInfo: ["NSWorkspaceVolumeURLKey": s.path("disk")])
        try #require(runs.count == 2)
        old.update(stale, true)
        #expect(pane.model.rows.isEmpty)
        try #require(
            await eventually {
                pane.statusBar.progress == nil && pane.model.rows.map(\.item.name) == ["current"]
            })
        #expect(runs[1].skippedReasons.isEmpty)
    }

    @Test(arguments: [false, true])
    func separateSettingsControls(removable: Bool) async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let disk = try s.folder("disk")
        let folder = try s.folder("disk/chosen")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        if removable {
            index.fixtureFullDiskAccess = false
            index.discoverVolumes = { [LocalVolume(path: disk.path, id: "external", removable: true)] }
        }
        let hit = try s.file("disk/chosen/report.txt", "harbor")
        // Standalone indexes normalize enabled filename roots, while
        // volume discovery preserves the original picker spelling.
        let names = FilePath.canonical(try s.folder("names").path)
        config.enabled = true
        config.roots = [names]
        defer { index.configure(IndexConfiguration()) }
        index.configure(config)
        let form = FormBuilder()
        IndexSettingsPage.build(form, index: index) { accept in accept([folder]) }
        form.refresh()
        func buttons(_ view: NSView) -> [NSButton] {
            var result = view.subviews.flatMap { buttons($0) }
            if let button = view as? NSButton { result.append(button) }
            return result
        }
        let controls = buttons(form.view)
        let add = try #require(controls.first { $0.title == "Add Content Folder…" })
        #expect(index.configuration.contentRoots.isEmpty)
        _ = add.sendAction(try #require(add.action), to: add.target)
        let selected = removable ? FilePath.canonical(folder.path) : folder.path
        try #require(await eventually { !index.configuration.contentRoots.isEmpty })
        #expect(index.configuration.contentRoots == [selected])
        #expect(index.configuration.grants.count == (removable ? 1 : 0))
        if removable {
            #expect(index.configuration.grants.first?.contentOnly == true)
            #expect(index.configuration.locations[selected]?.id == "external")
        }
        #expect(index.configuration.roots == [names])
        #expect(index.configuration.allowedFolders.isEmpty)
        try await index.waitUntilReady()
        let plan = index.contentPlan(
            scope: FilePath.canonical(folder.path), query: "harbor", pattern: false,
            useIndex: true, cancelled: { false })
        #expect(plan.configuration.contentRoots == [FilePath.canonical(folder.path)])
        #expect(plan.candidates == [FilePath.canonical(hit.path)])
        var results: [URL]?
        let runner = SearchRunner(body: "harbor", scope: folder, pattern: false) { items, done in
            if done { results = items.map(\.url) }
        }
        runner.index = index
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { results != nil })
        #expect(results?.map(\.path) == [FilePath.canonical(hit.path)])
        #expect(runner.usedIndex)
        #expect(index.search("report", scope: folder) == nil)
        #expect(controls.contains { $0.title == "Allow Indexing…" })
        let menus = controls.compactMap { $0 as? NSPopUpButton }
        let remove = try #require(menus.first { $0.itemTitles.first == "Remove content folder…" })
        #expect(remove.itemTitles.last == selected)
        remove.selectItem(at: 1)
        let action = try #require(remove.action)
        _ = remove.sendAction(action, to: remove.target)
        #expect(index.configuration.contentRoots.isEmpty)
        #expect(index.configuration.grants.isEmpty)
        #expect(index.configuration.roots == [names])
    }
}
#endif

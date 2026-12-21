import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct InteractionFrameAcceptanceTests {
    @Test func staleAfterSortCannotApplyOverReplacement() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("sort-commit")
        let model = try await DirectoryModel.loaded(scratch.url)
        model.props.sortRole = .name
        let old = FileItem(url: scratch.path("old.txt"), name: "old.txt", isDirectory: false)
        let fresh = FileItem(url: scratch.path("new.txt"), name: "new.txt", isDirectory: false)
        var reached = false
        model.sortSearchResults([old]) { apply in
            model.searchResults = [fresh]
            model.selection = [fresh.url]
            model.currentURL = fresh.url
            model.anchorURL = fresh.url
            apply()
            reached = true
        }
        try #require(await eventually { reached })
        #expect(model.rows.map(\.item.url) == [fresh.url])
        #expect(model.selection == [fresh.url] && model.currentURL == fresh.url && model.anchorURL == fresh.url)
        model.sortSearchResults([old]) { apply in apply() }
        #expect(await eventually { model.rows.map(\.item.url) == [old.url] })
    }

    @Test func searchPaneControlsStayLegible() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous; Theme.lookChanged() }
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: look))
            NSApp.appearance = appearance
            Theme.lookChanged()
            let bar = SearchBar(frame: CGRect(x: 0, y: 0, width: 340, height: 40))
            bar.contents = true
            for width in [340, 1200, 340] {
                bar.frame.size.width = CGFloat(width)
                bar.layoutSubtreeIfNeeded()
                let controls = bar.subviews.filter { !$0.isHidden }
                let buttons = controls.compactMap { $0 as? FlatButton }
                let field = try #require(controls.compactMap { $0 as? NSSearchField }.first)
                #expect(buttons.count == (width == 340 ? 2 : 6))
                #expect(field.frame.width >= 150 && field.frame.height >= 20)
                #expect(try #require(field.font).pointSize >= 11)
                for (i, view) in controls.enumerated() {
                    #expect(bar.bounds.contains(view.frame))
                    #expect(!view.frame.isEmpty)
                    #expect(!controls.dropFirst(i + 1).contains { $0.frame.intersects(view.frame) })
                }
            }
        }
    }
}

extension InteractionFrameAcceptanceTests {
    @Test func replacedQueryDoesReceiveStaleDelivery() async throws {
        try await exerciseReplacement(duringSort: false)
    }

    @Test func paneTextGeometryAndContrast() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("pane-layout")
        try scratch.file("alpha.txt")
        try scratch.file("beta.txt")
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous; Theme.lookChanged() }
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: look))
            NSApp.appearance = appearance
            Theme.lookChanged()
            let pane = ViewContainer(url: scratch.url)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = pane
            defer { window.close() }
            try #require(await eventually { !pane.model.isLoading && pane.model.rows.count == 2 })
            pane.setMode(.details)
            for width in [340, 1100, 340] {
                window.setContentSize(NSSize(width: width, height: 480))
                pane.layoutSubtreeIfNeeded()
                let list = pane.list
                try #require(list.frames.count == 2 && pane.bounds.width == CGFloat(width))
                let name = list.nameTextRect(0)
                let size = ("alpha.txt" as NSString).size(withAttributes: [.font: list.font])
                #expect(list.frames[0].contains(name) && !name.intersects(list.nameTextRect(1)))
                #expect(name.height >= ceil(size.height) && name.width >= ceil(size.width))
                #expect(name.minX >= list.iconRect(0).maxX + 4)
                #expect(name.minX + size.width <= list.visibleRect.maxX)
                #expect(list.font.pointSize >= 11 && list.accessibilityRole() == .list)
                var contrast: CGFloat = 0
                appearance.performAsCurrentDrawingAppearance {
                    func luminance(_ color: NSColor) -> CGFloat {
                        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
                        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
                    }
                    guard let bg = Theme.viewBackground.usingColorSpace(.sRGB),
                        let fg = Theme.viewText.usingColorSpace(.sRGB),
                        let drawn = bg.blended(withFraction: fg.alphaComponent, of: fg.withAlphaComponent(1))?.usingColorSpace(.sRGB)
                    else { return }
                    let a = luminance(bg), b = luminance(drawn)
                    contrast = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                }
                #expect(contrast >= 4.5)
            }
        }
    }
}

@MainActor private func exerciseReplacement(duringSort: Bool, initialDone: Bool = true, cancelOnly: Bool = false) async throws {
    _ = NSApplication.shared
    let scratch = try Scratch("query-replacement")
    let pane = ViewContainer(url: scratch.url)
    pane.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
    defer { pane.closeSearch() }
    try #require(await eventually { !pane.model.isLoading })
    var runners: [SearchRunner] = []
    pane.configureSearchForTesting = {
        $0.usesIndex = false
        $0.usesSpotlight = false
        $0.folderTools = nil
        runners.append($0)
    }
    pane.showSearch()
    pane.searchBar(pane.searchBar, search: "old", everywhere: false, contents: false)
    try #require(await eventually { pane.model.isSearching && pane.statusBar.progress == nil })
    let original = try #require(runners.first)
    let old = FileItem(url: scratch.path("old.txt"), name: "old.txt", isDirectory: false)
    let fresh = FileItem(url: scratch.path("new.txt"), name: "new.txt", isDirectory: false)
    var staleReceived: [[URL]] = [], finality: [Bool] = []
    pane.receivedSearchForTesting = { runner, items, done in
        if runner === original { staleReceived.append(items.map(\.url)); finality.append(done) }
    }
    func replace() { pane.searchBar(pane.searchBar, search: "new", everywhere: false, contents: false) }
    #if M3_ACCEPTANCE
    let generation = pane.searchGeneration
    var started: [[URL]] = [], committed: [[URL]] = [], admitted: [[URL]] = []
    pane.willSortSearchForTesting = { items in admitted.append(items.map(\.url)) }
    defer { pane.willSortSearchForTesting = nil }
    pane.beforeSearchCommitForTesting = { items in
        started.append(items.map(\.url))
        if duringSort && items.map(\.url) == [old.url] {
            // retireSearch(keepingRows: true) calls private cancelSearch() without discardSearchRows().
            // This changes only generation, leaving the batch revision untouched.
            if cancelOnly { pane.retireSearch(keepingRows: true) } else { replace() }
        }
    }
    pane.didSearchCommitForTesting = { items in committed.append(items.map(\.url)) }
    defer { pane.beforeSearchCommitForTesting = nil; pane.didSearchCommitForTesting = nil }
    #endif
    if duringSort {
        original.update([old], initialDone)
        try #require(staleReceived == [[old.url]] && finality == [initialDone])
        #if M3_ACCEPTANCE
        if cancelOnly {
            try #require(await eventually { started == [[old.url]] })
            try #require(pane.searchGeneration == generation + 1 && runners.count == 1)
            #expect(committed.isEmpty && pane.model.rows.isEmpty && pane.statusBar.progress == nil)
            replace()
        }
        #endif
    } else {
        replace()
    }
    try #require(await eventually { runners.count == 2 && pane.model.isSearching && pane.statusBar.progress == nil })
    #if M3_ACCEPTANCE
    // Empty scratch search must complete too. Its empty batch is our positive control.
    try #require(await eventually { committed == [[]] })
    let expectedStart: [[URL]] = duringSort ? [[old.url], []] : [[]]
    try #require(admitted == expectedStart && started == expectedStart)
    #endif
    // The sort admission observer fires synchronously before any work is queued.
    // Once update returns, no late sort is possible unless admission was observed.
    let winners =
        [fresh]
        + (1...120).map { i in
            FileItem(url: scratch.path("new-\(i)"), name: "new-\(i)", isDirectory: false)
        }
    let urls = winners.map(\.url)
    runners[1].update(winners, true)
    try #require(await eventually { pane.model.rows.count == winners.count })
    pane.layoutSubtreeIfNeeded()
    let anchor = pane.model.rows[40].item.url
    let current = pane.model.rows[41].item.url
    pane.list.select(anchor)
    pane.list.keyDown(
        with: try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.shift],
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)))
    pane.list.scroll(CGPoint(x: 0, y: pane.list.frames[41].minY - 50))
    try #require(pane.list.frames[41].intersects(pane.list.visibleRect))
    try #require(pane.list.visibleRect.origin.y > 0 && pane.model.anchorURL == anchor && pane.model.currentURL == current)
    pane.setMode(.icons)
    pane.layoutSubtreeIfNeeded()
    let origin = pane.list.visibleRect.origin
    try #require(pane.list.mode == .icons && origin.y > 0)
    try #require(pane.model.anchorURL == anchor && pane.model.currentURL == current)
    let index = try #require(pane.model.index(of: current))
    try #require(pane.list.frames[index].intersects(pane.list.visibleRect))
    try #require(pane.statusBar.progress == nil)
    let ordered = pane.model.rows.map(\.item.url)
    for (stale, done) in [([old], false), ([old], true), ([], true)] {
        finality.removeAll()
        staleReceived.removeAll()
        original.update(stale, done)
        try #require(staleReceived == [stale.map(\.url)] && finality == [done])
        #expect(pane.statusBar.progress == nil)
        #expect(pane.list.frames[index].intersects(pane.list.visibleRect))
        #if M3_ACCEPTANCE
        #expect(admitted == expectedStart + [urls])
        #expect(started == admitted)
        #expect(committed == [[], urls])
        #endif
        #expect(pane.model.rows.map(\.item.url) == ordered && pane.model.searchMatches?.text == "new")
        #expect(pane.model.currentURL == current && pane.model.anchorURL == anchor && pane.model.selection == [anchor, current])
        #expect(pane.list.visibleRect.origin == origin)
    }
}

#if M3_ACCEPTANCE
@MainActor @Suite(.serialized, .isolatedSettings) struct InteractionSortDeliveryTests {
    @Test func invalidatingSameRunnerInsideSortDelivery() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("same-generation")
        let pane = ViewContainer(url: scratch.url)
        pane.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        defer { pane.closeSearch() }
        try #require(await eventually { !pane.model.isLoading })
        var runners: [SearchRunner] = []
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.usesSpotlight = false
            $0.folderTools = nil
            runners.append($0)
        }
        pane.showSearch()
        pane.searchBar(pane.searchBar, search: "sample", everywhere: false, contents: false)
        try #require(await eventually { pane.model.isSearching && pane.statusBar.progress == nil })
        let original = try #require(runners.first)
        let invalidate = try #require(original.onResultsInvalidated)
        let old = FileItem(url: scratch.path("sampleOld"), name: "sampleOld", isDirectory: false)
        let fresh = FileItem(url: scratch.path("sampleNew"), name: "sampleNew", isDirectory: false)
        var started: [[URL]] = [], committed: [[URL]] = []
        pane.beforeSearchCommitForTesting = { items in
            started.append(items.map(\.url))
            if items.map(\.url) == [old.url] { invalidate() }
        }
        pane.didSearchCommitForTesting = { items in committed.append(items.map(\.url)) }
        defer { pane.beforeSearchCommitForTesting = nil; pane.didSearchCommitForTesting = nil }
        original.update([old], true)
        try #require(await eventually { started == [[old.url]] })
        #expect(committed.isEmpty && pane.model.rows.isEmpty && pane.model.searchMatches == nil)
        original.update([fresh], true)
        try #require(await eventually { pane.model.rows.map(\.item.url) == [fresh.url] })
        #expect(runners.count == 1 && started == [[old.url], [fresh.url]] && committed == [[fresh.url]])
    }

    @Test func cancellingOnlyGenerationInsideSortDelivery() async throws {
        for done in [false, true] {
            try await exerciseReplacement(duringSort: true, initialDone: done, cancelOnly: true)
        }
    }

    @Test func replacingIncrementalQueryInsideSortDelivery() async throws {
        try await exerciseReplacement(duringSort: true, initialDone: false)
    }

    @Test func replacingQueryInsideSortDelivery() async throws {
        try await exerciseReplacement(duringSort: true)
    }
}
#endif

extension InteractionFrameAcceptanceTests {
    @Test func listGlideIsInterruptedAndReduced() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("glide")
        for name in ["alpha", "beta", "gamma"] { try scratch.file(name) }
        let model = try await DirectoryModel.loaded(scratch.url)
        model.props.mode = .details
        model.props.sortRole = .name
        model.props.sortOrder = .ascending
        let list = ItemListView(model: model)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        list.computeLayout()
        let saved = Animator.reducesMotion
        defer { list.stopTransitions(); Animator.reducesMotion = saved; window.close() }
        Animator.reducesMotion = { false }
        let items = model.rows.map(\.item)
        list.transitions.change(.filter, duration: 20) {
            model.searchResults = Array(items.dropFirst())
            list.computeLayout()
        }
        try #require(list.transitionAnimator.isRunning && list.transition?.leaving.count == 1)
        try #require(await eventually { (list.transition?.progress ?? 0) > 0 })
        let beta = list.key(ofRow: 0), gamma = list.key(ofRow: 1)
        let retained = list.shownFrame(0), departing = list.shownFrame(1)
        try #require(retained != list.frames[0])
        list.transitions.change(.search, duration: 20) {
            model.searchResults = Array(items.prefix(2))
            list.computeLayout()
        }
        let replacement = try #require(list.transition)
        #expect(replacement.progress == 0 && replacement.from == [beta: retained] && replacement.from[gamma] == nil)
        #expect(replacement.leaving.map(\.rect) == [departing])
        #expect(list.shownFrame(1) == retained)
        try #require(list.transitions.log.suffix(2) == [.filter, .search] && list.transitionAnimator.isRunning)
        try #require(await eventually { (list.transition?.progress ?? 0) > 0 })
        Animator.reducesMotion = { true }
        try #require(await eventually(1) { !list.transitionAnimator.isRunning })
        #expect(list.transition == nil && list.transitionHidden.isEmpty)
        #expect(model.rows.map(\.item.url) == items.prefix(2).map(\.url))
        try #require(list.frames.count == 2)
        #expect(list.shownFrame(0) == list.frames[0] && list.shownFrame(1) == list.frames[1])
        list.transitions.navigate()
        #expect(list.transition == nil && list.transitionHidden.isEmpty)
    }

    @Test func actualCompactPrimaryAndSecondaryInk() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("row-ink")
        try scratch.file("example.txt", "a sample")
        try scratch.file(String(repeating: "wide", count: 40) + ".txt", "another sample")
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous; Theme.lookChanged() }
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: look))
            NSApp.appearance = appearance
            Theme.lookChanged()
            let model = try await DirectoryModel.loaded(scratch.url)
            model.props.mode = .compact
            model.props.sortRole = .name
            model.props.sortOrder = .ascending
            model.props.setRoles([.size], for: .compact)
            let list = ItemListView(model: model)
            list.appearance = appearance
            for width in [340, 1100] {
                list.frame = CGRect(x: 0, y: 0, width: width, height: 300)
                list.computeLayout()
                try #require(list.frames.count == 2)
                for i in [0, 1] {
                    let rect = list.nameTextRect(i)
                    let h = list.lineHeight
                    let crop = CGRect(x: rect.minX, y: rect.midY - h, width: min(CGFloat(width) - rect.minX, rect.width), height: 2 * h).integral
                    try #require(crop.width >= 70 && rect.height >= h * 2)
                    let image = try #require(list.bitmapImageRepForCachingDisplay(in: crop))
                    appearance.performAsCurrentDrawingAppearance { list.cacheDisplay(in: crop, to: image) }
                    func luminance(_ color: NSColor) -> CGFloat {
                        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
                        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
                    }
                    let bg = try #require(image.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
                    let base = luminance(bg)
                    func inkBounds(_ range: Range<Int>) -> (contrast: CGFloat, box: CGRect, count: Int) {
                        var box = CGRect.null, count = 0
                        var best: CGFloat = 1
                        for y in range {
                            for x in 0..<image.pixelsWide {
                                guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                                let ink = luminance(pixel)
                                let ratio = (max(ink, base) + 0.05) / (min(ink, base) + 0.05)
                                best = max(best, ratio)
                                if ratio > 1.5 {
                                    box = box.union(CGRect(x: x, y: y, width: 1, height: 1))
                                    count += 1
                                }
                            }
                        }
                        return (best, box, count)
                    }
                    let primary = inkBounds(0..<(image.pixelsHigh / 2))
                    let secondary = inkBounds((image.pixelsHigh / 2)..<image.pixelsHigh)
                    let scale = CGFloat(image.pixelsWide) / crop.width
                    let item = model.rows[i].item
                    let sizeLabel = model.text(for: .size, of: item)
                    for (line, text) in [(primary, item.name), (secondary, sizeLabel)] {
                        let glyphWidth = (text as NSString).size(withAttributes: [.font: list.font]).width
                        let expected = min(glyphWidth, crop.width) * scale
                        try #require(expected > 12 * scale && !line.box.isNull)
                        #expect(line.box.width >= expected * 0.75 && line.box.width <= expected + 3 * scale)
                        #expect(line.box.height >= list.font.pointSize * 0.5 * scale)
                        #expect(line.box.minX < 4 * scale && line.box.minY > 0 && line.box.maxY < CGFloat(image.pixelsHigh))
                        #expect(CGFloat(line.count) > expected * scale)
                    }
                    #expect(primary.box.maxY < secondary.box.minY)
                    #expect(primary.contrast >= 4.5 && primary.contrast > secondary.contrast && secondary.contrast >= 2)
                }
            }
        }
    }
}

extension InteractionFrameAcceptanceTests {
    @Test func refreshedContentHonorsNewKeyboardInput() async throws {
        for intervene in [false, true] {
            _ = NSApplication.shared
            let scratch = try Scratch("refresh-keyboard")
            let pane = ViewContainer(url: scratch.url)
            pane.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
            defer { pane.closeSearch() }
            try #require(await eventually { !pane.model.isLoading })
            var runners: [SearchRunner] = []
            pane.configureSearchForTesting = {
                $0.usesIndex = false
                $0.usesSpotlight = false
                $0.folderTools = nil
                runners.append($0)
            }
            pane.showSearch()
            pane.searchBar(pane.searchBar, search: "needle", everywhere: false, contents: true)
            try #require(await eventually { pane.model.isSearching && pane.statusBar.progress == nil })
            let runner = try #require(runners.first)
            let invalidate = try #require(runner.onResultsInvalidated)
            let original = FileItem(url: scratch.path("needle-z"), name: "needle-z", isDirectory: false)
            let partial = (0..<120).map { i in
                FileItem(url: scratch.path("needle-a-\(i)"), name: "needle-a-\(i)", isDirectory: false)
            }
            runner.update([original], true)
            try #require(await eventually { pane.model.rows.map(\.item.url) == [original.url] })
            pane.list.select(original.url)
            try #require(pane.model.currentURL == original.url && pane.model.selection == [original.url])
            invalidate()
            try #require(pane.model.rows.isEmpty)
            runner.update(partial, false)
            try #require(await eventually { pane.model.rows.count == partial.count })
            pane.layoutSubtreeIfNeeded()
            try #require(pane.model.index(of: original.url) == nil && pane.model.props.mode == .details)
            let anchor = pane.model.rows[40].item.url
            let current = pane.model.rows[41].item.url
            if intervene {
                pane.list.select(anchor)
                pane.list.keyDown(
                    with: try #require(
                        NSEvent.keyEvent(
                            with: .keyDown, location: .zero, modifierFlags: [.shift],
                            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                            keyCode: 125)))
                pane.list.scroll(CGPoint(x: 0, y: pane.list.frames[41].minY - 50))
                try #require(pane.model.currentURL == current && pane.model.anchorURL == anchor)
                try #require(pane.model.selection == [anchor, current] && pane.list.visibleRect.minY > 0)
            }
            let origin = pane.list.visibleRect.origin
            runner.update(partial + [original], true)
            try #require(await eventually { pane.model.rows.count == partial.count + 1 })
            try #require(runners.count == 1 && pane.model.index(of: original.url) != nil)
            if intervene {
                #expect(pane.model.currentURL == current && pane.model.anchorURL == anchor)
                #expect(pane.model.selection == [anchor, current])
                #expect(pane.list.visibleRect.origin == origin)
            } else {
                #expect(pane.model.currentURL == original.url && pane.model.selection == [original.url])
            }
        }
    }
}

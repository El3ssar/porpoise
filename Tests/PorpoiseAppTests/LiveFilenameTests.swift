import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct LiveFilenameTests {
    init() { _ = NSApplication.shared }

    private var fd: String { TestPaths.repo.appendingPathComponent("build/search-tools/fd").path }

    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test(arguments: [false, true])
    func fieldEditsReturnCompositionAndClearRetireOldResults(useFD: Bool) async throws {
        let scratch = try Scratch()
        try scratch.file("alpha.txt")
        try scratch.file("beta.txt")
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 480), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = ViewContainer(url: scratch.url)
        window.contentView = pane
        defer {
            pane.closeSearch()
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !pane.model.isLoading })
        var runs = [SearchRunner]()
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.folderTools = useFD ? .init(fd: self.fd) : nil
            runs.append($0)
        }
        pane.showSearch()
        let field = pane.searchBar.field
        field.selectText(nil)
        let editor = try #require(field.currentEditor() as? NSTextView)
        func replace(_ text: String) {
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        replace("a")
        replace("al")
        replace("alpha")
        await nextTurn()
        try #require(runs.count == 1)
        try #require(await eventually { pane.model.isSearching && pane.model.rows.map(\.item.name) == ["alpha.txt"] })
        #expect(window.firstResponder === editor)
        #expect(pane.list.transition == nil)
        let old = try #require(pane.model.rows.first?.item)
        editor.selectAll(nil)
        editor.setMarkedText("べ", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        try #require(editor.hasMarkedText())
        pane.searchBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        await nextTurn()
        #expect(runs.count == 1)
        #expect(pane.model.rows.isEmpty)
        editor.insertText("beta", replacementRange: editor.markedRange())
        let submit = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36))
        editor.interpretKeyEvents([submit])
        try #require(runs.count == 2)
        runs[0].update([old], true)
        try #require(await eventually { pane.model.rows.map(\.item.name) == ["beta.txt"] && pane.statusBar.progress == nil })
        #expect(runs.count == 2)
        #expect(runs[1].snippetsMarkContentMatches == useFD)
        try scratch.file("beta-new.txt")
        let refreshed: Set<String> = ["beta.txt", "beta-new.txt"]
        field.selectText(nil)
        let activeEditor = try #require(field.currentEditor() as? NSTextView)
        activeEditor.interpretKeyEvents([submit])
        try #require(runs.count == 3)
        try #require(
            await eventually {
                pane.statusBar.progress == nil && Set(pane.model.rows.map(\.item.name)) == refreshed
            })
        runs[2].update([old], false)  // queue a sort just before clearing
        pane.searchBar.clear()
        runs[2].update([old], true)
        await nextTurn()
        #expect(!pane.model.isSearching && pane.model.searchMatches == nil)
        #expect(pane.statusBar.progress == nil)
        #expect(pane.model.rows.contains { $0.item.name == "alpha.txt" })
    }

    @Test(arguments: [false, true])
    func completedSearchSurvivesTabDetachment(useFD: Bool) async throws {
        let scratch = try Scratch()
        for i in 100..<200 { try scratch.file("hit-\(i)") }
        var style = ViewProperties()
        style.mode = .compact
        ViewStyleStore().common = style
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = try #require(window.contentView)
        let pane = ViewContainer(url: scratch.url)
        pane.frame = host.bounds
        host.addSubview(pane)
        defer {
            pane.closeSearch()
            window.close()
        }
        try #require(await eventually { !pane.model.isLoading })
        var starts = 0
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.folderTools = useFD ? .init(fd: self.fd) : nil
            starts += 1
        }
        pane.showSearch()
        pane.searchBar.field.stringValue = "hit"
        pane.searchBar.fire()
        try #require(
            await eventually {
                pane.model.isSearching && pane.statusBar.progress == nil && pane.model.rows.count == 100
            })
        pane.layoutSubtreeIfNeeded()
        let rows = pane.model.rows.map(\.item.url)
        let chosen = rows[40]
        pane.model.selection = [chosen]
        pane.model.currentURL = chosen
        pane.list.scroll(CGPoint(x: 0, y: pane.list.frames[40].minY))
        let origin = pane.list.visibleRect.origin
        try #require(origin.y > 0)

        pane.removeFromSuperview()
        #expect(pane.model.rows.map(\.item.url) == rows)
        host.addSubview(pane)
        window.makeFirstResponder(pane.list)
        await nextTurn()
        pane.layoutSubtreeIfNeeded()
        #expect(starts == 1)
        #expect(pane.model.rows.map(\.item.url) == rows)
        #expect(pane.model.selection == [chosen] && pane.model.currentURL == chosen)
        #expect(pane.list.visibleRect.origin == origin)
        #expect(pane.statusBar.progress == nil)
    }

    @Test func volumeNotificationsReplaceOnlyIntersectingSearches() async throws {
        let scratch = try Scratch()
        let root = try scratch.folder("root")
        try scratch.file("root/hit")
        let center = NotificationCenter()
        let pane = ViewContainer(url: root, workspaceNotifications: center)
        try #require(await eventually { !pane.model.isLoading })
        var runs = [SearchRunner]()
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.folderTools = nil
            runs.append($0)
        }
        pane.showSearch()
        defer { pane.closeSearch() }
        pane.searchBar.field.stringValue = "hit"
        pane.searchBar.fire()
        let other = try scratch.folder("other")
        let stale = FileItem(url: scratch.path("root/hit-old"), name: "hit-old", isDirectory: false)
        for event in [NSWorkspace.didUnmountNotification, NSWorkspace.didMountNotification, NSWorkspace.didRenameVolumeNotification] {
            try #require(await eventually { pane.model.isSearching && pane.model.rows.map(\.item.name) == ["hit"] })
            let count = runs.count
            let previous = try #require(runs.last)
            center.post(name: event, object: nil, userInfo: ["NSWorkspaceVolumeURLKey": other])
            #expect(runs.count == count)
            center.post(name: event, object: nil, userInfo: ["NSWorkspaceVolumeURLKey": scratch.url])
            try #require(runs.count == count + 1)
            previous.update([stale], true)
            #expect(pane.model.rows.isEmpty && pane.statusBar.progress != nil)
        }
        try #require(await eventually { pane.model.rows.map(\.item.name) == ["hit"] })
    }

    @Test(arguments: [false, true])
    func delayedModesKeepUpdatingUntilReplacement(cloud: Bool) async throws {
        let scratch = try Scratch()
        let pane = ViewContainer(url: scratch.url)
        try #require(await eventually { !pane.model.isLoading })
        var runs = [SearchRunner]()
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.folderTools = nil
            runs.append($0)
        }
        // Hold the service request locally and deliver a page during the debounce.
        pane.startCloudSearchForTesting = { _ in }
        pane.showSearch()
        defer { pane.closeSearch() }
        let bar = pane.searchBar
        if cloud { bar.cloudService = "Test" } else { bar.contents = true }
        bar.field.stringValue = "first"
        bar.fire()
        if !cloud {
            try #require(await eventually { pane.model.isSearching && pane.statusBar.progress == nil })
        }
        let deliver: ([FileItem], Bool) -> Void
        if cloud {
            deliver = try #require(pane.cloudSearch?.onResults)
        } else {
            deliver = try #require(runs.first).update
        }
        let hit = FileItem(url: scratch.path("first.txt"), name: "first.txt", isDirectory: false)
        deliver([hit], false)
        let generation = pane.searchGeneration
        bar.field.stringValue = "second"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        await nextTurn()
        #expect(pane.searchGeneration == generation && pane.statusBar.progress == 0.5)
        deliver([hit], true)
        #expect(pane.statusBar.progress == nil)
        try #require(await eventually { pane.cloudSearch?.text == "second" || runs.count == 2 })
        let progress = pane.statusBar.progress
        deliver([hit], false)
        #expect(pane.statusBar.progress == progress)
    }

    @Test func homeRefreshKeepsSelectionAndRowsUntilUncoveredWalkFinishes() async throws {
        let scratch = try Scratch()
        let home = URL(fileURLWithPath: FilePath.canonical(try scratch.folder("home").path), isDirectory: true)
        try scratch.file("home/hit-indexed")
        let old = try scratch.file("home/Downloads/hit-old")
        let index = SearchIndex(directory: scratch.path("store"), defaults: MemoryDefaults())
        index.fixtureHome = home.path
        index.fixtureFullDiskAccess = false
        index.discoverVolumes = { [LocalVolume(path: home.path, id: "home")] }
        index.start()
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()

        let pane = ViewContainer(url: home)
        defer { pane.closeSearch() }
        try #require(await eventually { !pane.model.isLoading })
        var run: SearchRunner?
        pane.configureSearchForTesting = {
            $0.index = index
            run = $0
        }
        pane.showSearch()
        pane.searchBar(pane.searchBar, search: "hit", everywhere: false, contents: false)
        try #require(
            await eventually {
                pane.statusBar.progress == nil && pane.model.rows.map(\.item.name).sorted() == ["hit-indexed", "hit-old"]
            })
        let runner = try #require(run)
        try #require(runner.usedIndex)
        let rows = pane.model.rows.map(\.item.url)
        let chosen = try #require(rows.first { $0.lastPathComponent == "hit-indexed" })
        pane.model.selection = [chosen]
        pane.model.currentURL = chosen

        // Pause the replacement after the indexed half is ready.
        let entered = DispatchSemaphore(value: 0)
        // Keep every captured callback parked until the assertions finish.
        // A slow main queue must never release the replacement by itself.
        let release = DispatchGroup()
        release.enter()
        var released = false
        defer {
            runner.beforeFolderLoad = nil
            if !released { release.leave() }
        }
        runner.beforeFolderLoad = {
            entered.signal()
            if release.wait(timeout: .now() + eventualTimeout) == .timedOut {
                Issue.record("Replacement walk timed out waiting for the row and selection checks")
            }
        }
        try FileManager.default.moveItem(at: old, to: scratch.path("home/Downloads/hit-new"))
        NotificationCenter.default.post(name: SearchIndex.changed, object: index)
        try #require(await eventually { entered.wait(timeout: .now()) == .success })
        await nextTurn()
        #expect(pane.model.rows.map(\.item.url) == rows)
        #expect(pane.model.selection == [chosen] && pane.model.currentURL == chosen)
        #expect(pane.statusBar.progress == nil)
        runner.beforeFolderLoad = nil
        released = true
        release.leave()
        try #require(
            await eventually {
                pane.statusBar.progress == nil && pane.model.rows.map(\.item.name).sorted() == ["hit-indexed", "hit-new"]
            })
        #expect(pane.model.selection == [chosen] && pane.model.currentURL == chosen)
    }

    @Test func indexNotificationsDuringMetadataLoadsCannotStarveDelivery() async throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("root")
        let root = URL(fileURLWithPath: try #require(FilePath.existing(folder.path)), isDirectory: true)
        try scratch.file("root/hit-a")
        try scratch.file("root/hit-b")
        let index = SearchIndex(directory: scratch.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [root.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        try #require(index.hasReadySnapshot(for: root))

        var batches = [Int](), final: Set<String>?
        let runner = SearchRunner(text: "hit", scope: root, contents: false) { items, done in
            batches.append(items.count)
            if done { final = Set(items.map(\.name)) }
        }
        runner.index = index
        // Hold each read until a burst of changes arrives. Leave the follow-up
        // refresh blocked until the first snapshot has been fully delivered.
        let gate = DispatchSemaphore(value: 0)
        var reads = 0
        runner.beforeIndexedLoad = {
            DispatchQueue.main.async {
                reads += 1
                if reads <= 2 {
                    for _ in 0..<4 { NotificationCenter.default.post(name: SearchIndex.changed, object: index) }
                    gate.signal()
                }
            }
            _ = gate.wait(timeout: .now() + 10)
        }
        runner.start()
        defer { runner.stop(); gate.signal() }
        try #require(await eventually { reads >= 3 })
        #expect(batches == [1, 2])
        #expect(final == Set(["hit-a", "hit-b"]))
    }

    @Test func unreadableSubdirectoryKeepsRealFDResults() async throws {
        let scratch = try Scratch()
        let locked = try scratch.folder("locked")
        try scratch.file("locked/hit-hidden")
        try scratch.file("hit-visible")
        let fm = FileManager.default
        try #require(fm.isExecutableFile(atPath: fd))
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        var final: [String]?, resets = 0
        let runner = SearchRunner(text: "hit", scope: scratch.url, contents: false) { items, done in
            if done { final = items.map(\.name) }
        }
        runner.usesIndex = false
        runner.folderTools = .init(fd: fd)
        runner.onResultsInvalidated = { resets += 1 }
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { final != nil })
        #expect(final == ["hit-visible"])
        #expect(resets == 0 && runner.snippetsMarkContentMatches)
    }

    @Test func splitUTF8RecordSurvivesFirstBatchPublication() async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        try s.file("root/hit-first")
        try s.file("root/hit-é")
        let tool = try s.file(
            "split",
            """
            #!/bin/sh
            for root do :; done
            printf '%s\\0%s\\303' "$root/hit-first" "$root/hit-"
            count=0
            until test -f "$root/../release"; do
                count=$((count+1))
                test "$count" -lt 500 || exit 1
                /bin/sleep 0.01
            done
            printf '\\251\\0'
            """)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        var batches = [[String]](), finished = false
        let runner = SearchRunner(text: "hit", scope: root, contents: false) { items, done in
            batches.append(items.map(\.name))
            finished = done
        }
        runner.usesIndex = false
        runner.folderTools = .init(fd: tool.path)
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { !batches.isEmpty })
        #expect(batches == [["hit-first"]] && !finished)
        try s.file("release")
        try #require(await eventually { finished })
        #expect(runner.snippetsMarkContentMatches && batches.last == ["hit-first", "hit-é"])
    }

    @Test func nonzeroToolExitReplacesPartialOutputWithCappedWalk() async throws {
        let scratch = try Scratch()
        let root = try scratch.folder("root")
        for i in 0...3 { try scratch.file("root/hit-\(i)") }
        let tool = try scratch.file(
            "failure",
            """
            #!/bin/sh
            for root do :; done
            printf '%s\\0' "$root/hit-0"
            echo 'permission denied' >&2
            exit 1
            """)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        var events = [String]()
        let runner = SearchRunner(text: "hit", scope: root, contents: false) { items, done in
            events.append(done ? "final \(items.count)" : "batch \(items.count)")
        }
        runner.usesIndex = false
        runner.resultLimit = 3
        runner.folderTools = .init(fd: tool.path)
        runner.onResultsInvalidated = { events.append("reset") }
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { events.last?.hasPrefix("final") == true })
        #expect(Array(events.prefix(3)) == ["batch 1", "reset", "batch 1"])
        #expect(events.last == "final 3" && runner.isTruncated)
        #expect(!runner.snippetsMarkContentMatches)
    }

    @Test func filenameEditHandsOffOnceAndQueuesLateResultsInOrder() async {
        var received = [Int]()
        let early = SearchRunner.EditDelivery()
        early.launched = true
        early.submit { received.append(1) }
        early.submit { received.append(2) }
        early.finish(by: .now())
        #expect(received == [1])
        let late = SearchRunner.EditDelivery()
        late.launched = true
        late.finish(by: .now())
        late.submit { received.append(3) }
        await nextTurn()
        #expect(received == [1, 2, 3])
    }

    @Test func nativeEditDeliversPreviewThenCompletionAcrossDeadline() async {
        var received = [String]()
        let fast = SearchRunner.EditDelivery()
        fast.launched = true
        fast.submit(more: true) { received.append("preview") }
        fast.submit { received.append("complete") }
        fast.finish(by: .now())
        #expect(received == ["preview", "complete"])

        let slow = SearchRunner.EditDelivery()
        slow.launched = true
        slow.submit(more: true) { received.append("slow preview") }
        slow.finish(by: .now() - .seconds(1))
        slow.submit { received.append("slow complete") }
        #expect(received.last == "slow preview")
        await nextTurn()
        #expect(received == ["preview", "complete", "slow preview", "slow complete"])
    }

    @Test func completionDuringPreviewUsesSameEditWindow() async {
        let delivery = SearchRunner.EditDelivery()
        delivery.launched = true
        var received = [String]()
        delivery.submit(more: true) {
            received.append("index miss")
            delivery.submit(more: true) {
                received.append("preview")
                delivery.submit { received.append("complete") }
            }
        }
        delivery.finish(by: .now())
        #expect(received == ["index miss", "preview", "complete"])
        await nextTurn()
        #expect(received == ["index miss", "preview", "complete"])
    }

    @Test func editMetadataRechecksChangesReplacementAndRemoval() throws {
        let scratch = try Scratch()
        let file = try scratch.file("row.txt", "a")
        let session = SearchRunner.FolderSession()
        #expect(session.displayItem(file.path)?.size == 1)
        #expect(session.displayItem(file.path)?.size == 1)
        try Data("changed".utf8).write(to: file)
        #expect(session.displayItem(file.path)?.size == 7)
        try Data("replacement".utf8).write(to: file, options: .atomic)
        #expect(session.displayItem(file.path)?.size == 11)
        try FileManager.default.removeItem(at: file)
        #expect(session.displayItem(file.path) == nil)
        try scratch.symlink("row.txt", to: scratch.file("target", "link").path)
        #expect(session.displayItem(file.path)?.isSymlink == true)
        try scratch.file("target", "new")
        #expect(session.displayItem(file.path)?.size == 3)
    }

    @Test func coldReadersFinishOwnedDescendantsWhenListingsWiden() async throws {
        let scratch = try Scratch()
        var expected = [String]()
        // More branches than readers. Each wide listing leaves a private
        // subtree to drain even after another worker has reduced fan-out.
        for i in 0..<18 {
            let branch = "branch-\(i)"
            for j in 0..<130 { try scratch.file("\(branch)/record-\(j)") }
            let name = "target-\(i).txt"
            try scratch.file("\(branch)/nested/deeper/\(name)")
            expected.append(name)
        }
        var final: [String]?
        let session = SearchRunner.FolderSession()
        let runner = session.withSearch {
            SearchRunner(text: "target", scope: scratch.url, contents: false) { items, done in
                if done { final = items.map(\.name).sorted() }
            }
        }
        runner.usesIndex = false
        runner.folderTools = .native
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { final != nil })
        #expect(final == expected.sorted())
        #expect(!runner.isTruncated)
    }

    @Test func nativeLeafHintsRecheckChangedDirectoriesAndFoldUnicode() async throws {
        let scratch = try Scratch()
        let root = try scratch.folder("røot")
        try scratch.file("røot/leaf/plain.txt")
        try scratch.file("røot/other/Résumé.txt")
        // Force multiple directory reads, including a match and a child directory
        // beyond the first buffer. A partial leaf mask would hide later hits.
        let padding = String(repeating: "q", count: 160)
        for i in 0..<420 { try scratch.file("røot/wide/\(padding)-\(i)") }
        try scratch.file("røot/wide/zzz-last.txt")
        // Exercise descriptor-relative opens under a multibyte scope,
        // with more independent branches than parallel readers.
        let siblings = (0..<24).map { "sibling-\($0).txt" }
        for (i, name) in siblings.enumerated() {
            try scratch.file("røot/branch \(i)/深/\(name)")
        }
        // One root branch stays on one reader. Exercise both a full batch
        // of leaf hints and the partial batch published when that reader exits.
        for i in 0..<37 {
            try scratch.file("røot/deep/group-\(i)/plain-\(i).txt")
        }
        let session = SearchRunner.FolderSession()
        func names(_ query: String) async throws -> Set<String> {
            var final: Set<String>?
            let runner = session.withSearch {
                SearchRunner(text: query, scope: root, contents: false) { items, done in
                    if done { final = Set(items.map(\.name)) }
                }
            }
            runner.usesIndex = false
            runner.folderTools = .init(fd: fd, nativeNames: true)
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { final != nil })
            #expect(runner.snippetsMarkContentMatches && !runner.usedIndex)
            return try #require(final)
        }
        // A path-only traversal can establish that "leaf" has no children
        // without examining any filenames. Removing the path must rescan it.
        #expect(try await names("path:other/ file:") == ["Résumé.txt"])
        // Before the slash is typed, a component can come from either
        // the parent or the basename, even with cached negative hints.
        #expect(try await names("path:group-36 file:") == ["plain-36.txt"])
        #expect(try await names("path:plain-36 file:") == ["plain-36.txt"])
        // A write can change the metadata predicate without changing the
        // parent listing or the path used by the session's display cache.
        #expect(try await names("plain-36 size:>2") == [])
        try Data("grown".utf8).write(to: scratch.path("røot/deep/group-36/plain-36.txt"))
        #expect(try await names("plain-36 size:>2") == ["plain-36.txt"])
        #expect(try await names("path:resume file:") == ["Résumé.txt"])
        #expect(try await names("sibling-") == Set(siblings))
        let plain = Set((0..<37).map { "plain-\($0).txt" })
        #expect(try await names("plain") == plain.union(["plain.txt"]))
        #expect(try await names("zebra") == [])
        #expect(try await names("zebras") == [])
        #expect(try await names("resume") == ["Résumé.txt"])
        // Populate a negative hint from the entire multi-buffer leaf before
        // asking for a byte present only in the final name. Then turn that
        // leaf into a branch and traverse it under an ancestor constraint.
        #expect(try await names("absent") == [])
        #expect(try await names("last") == ["zzz-last.txt"])
        try scratch.file("røot/wide/zzz-child/nested.txt")
        #expect(try await names("path:zzz-child/ file:") == ["nested.txt"])
        try scratch.file("røot/deep/group-36/fresh-hit.txt")
        #expect(try await names("fresh-hit") == ["fresh-hit.txt"])
        try scratch.file("røot/leaf/Zebra.txt")
        #expect(try await names("zebra") == ["Zebra.txt"])
        try scratch.file("røot/leaf/new/zebra-two.txt")
        #expect(try await names("path:new/ file:") == ["zebra-two.txt"])
    }

    @Test func realBackendsAgreeOnFoldedNamesPathsFiltersAndLimits() async throws {
        let s = try Scratch()
        // Scratch can spell the temporary directory as /var. Snapshot coverage uses
        // the realpath spelling (/private/var), as do paths returned by the index.
        let folder = try s.folder("root")
        let root = URL(fileURLWithPath: try #require(FilePath.existing(folder.path)), isDirectory: true)
        let excluded = root.appendingPathComponent("private", isDirectory: true)
        try s.file("root/Résumé/Café.TXT", "abcd")
        try s.file("root/.hidden/Cafe\u{301}.txt", "xyz")
        try s.file("root/other/cafe.pdf", "abcde")
        try s.file("root/Résumé/cafe.txt.bak", "abcde")
        try s.file("root/private/secret.txt")
        try s.file("root/other/resume-draft.txt")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [root.path]
        config.exclusions = [excluded.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        try #require(index.hasReadySnapshot(for: root))
        try #require(FileManager.default.isExecutableFile(atPath: fd))
        // A trailing slash must exclude the folder itself and similarly
        // named files even when the candidate search fills the limit.
        let limitedPath = try #require(index.search("path:resume/", scope: root, limit: 1))
        #expect(limitedPath.paths.count == 1)
        #expect(limitedPath.paths.first?.hasPrefix(root.path + "/Résumé/") == true)
        for backend in ["indexed", "native", "fd", "walk", "failed"] {
            let tools: FolderSearch.Tools? =
                backend == "walk" ? nil : .init(fd: backend == "failed" ? s.path("missing").path : fd, nativeNames: backend == "native")
            for (query, expected) in [
                ("cafe ext:txt file: size:>2", ["Résumé/Café.TXT", ".hidden/Café.txt"]),
                ("path:resume/ file:", ["Résumé/Café.TXT", "Résumé/cafe.txt.bak"]),
                ("path:resume/ ext:txt", ["Résumé/Café.TXT"]),
                ("path:.hidden regex:^caf file:", [".hidden/Café.txt"]),
                ("path:resume folder:", ["Résumé"]),
            ] {
                var final: [FileItem]?
                var deliveries = [Bool]()
                let runner = SearchRunner(text: query, scope: root, contents: false) { items, done in
                    deliveries.append(done)
                    if done { final = items }
                }
                runner.index = index
                runner.usesIndex = backend == "indexed"
                runner.folderTools = tools
                runner.start()
                defer { runner.stop() }
                try #require(await eventually { final != nil })
                #expect(runner.usedIndex == (backend == "indexed"))
                #expect(runner.snippetsMarkContentMatches == ["indexed", "native", "fd"].contains(backend))
                let paths = Set((final ?? []).map { String(FilePath.entry($0.url.path).dropFirst(root.path.count + 1)) })
                #expect(paths == Set(expected), "\(backend) \(query)")
                #expect(!runner.isTruncated && runner.queryError == nil)
                if expected.count > 1 {
                    #expect(deliveries.first == false && deliveries.last == true)
                    #expect(deliveries.dropLast().allSatisfy { !$0 })
                }
            }
            var count: Int?
            let limited = SearchRunner(text: "cafe", scope: root, contents: false) { items, done in if done { count = items.count } }
            limited.index = index
            limited.usesIndex = backend == "indexed"
            limited.folderTools = tools
            limited.resultLimit = 1
            limited.start()
            defer { limited.stop() }
            try #require(await eventually { count != nil })
            #expect(count == 1 && limited.isTruncated)
        }
        // The uncovered parent uses the original temporary URL. Both fallback
        // implementations must honor exclusions even through that alias.
        for (scope, tool) in [(root, nil), (s.url, fd), (s.url, nil), (excluded, nil)] as [(URL, String?)] {
            var names: [String]?
            let runner = SearchRunner(text: "secret", scope: scope, contents: false) { items, done in
                if done { names = items.map(\.name) }
            }
            runner.index = index
            runner.folderTools = tool.map { .init(fd: $0) }
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { names != nil })
            #expect(names == (scope == excluded ? ["secret.txt"] : []))
        }
    }

    @Test(arguments: [false, true])
    func disabledIndexStillExcludesDescendantsUnlessSearchedDirectly(useFD: Bool) async throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("root")
        let root = URL(fileURLWithPath: try #require(FilePath.existing(folder.path)), isDirectory: true)
        try scratch.file("root/private/hit-secret")
        try scratch.file("root/other/private/hit-public")
        try scratch.file("root/data[1]/hit-literal")
        try scratch.file("root/data1/hit-visible")
        let excluded = root.appendingPathComponent("private", isDirectory: true)
        let index = SearchIndex(directory: scratch.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = false
        config.exclusions = [excluded.path, root.appendingPathComponent("data[1]").path]
        index.configure(config)
        for scope in [root, excluded] {
            var names: [String]?
            let runner = SearchRunner(text: "hit", scope: scope, contents: false) { items, done in
                if done { names = items.map(\.name).sorted() }
            }
            runner.index = index
            runner.folderTools = useFD ? .init(fd: fd) : nil
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { names != nil })
            #expect(runner.snippetsMarkContentMatches == useFD)
            #expect(names == (scope == excluded ? ["hit-secret"] : ["hit-public", "hit-visible"]))
        }
    }

    @Test func cancelledPipeCannotFinishAfterTheFolderIsReplaced() async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        try s.file("root/hit-old")
        try s.file("root/hit-late")
        let tool = try s.file(
            "delayed",
            """
            #!/bin/sh
            for root do :; done
            cd "${0%/*}" || exit 1
            trap '' TERM
            printf '%s\\0' "$root/hit-old"
            count=0
            while [ ! -f release ] && [ "$count" -lt 500 ]; do
                /bin/sleep 0.01
                count=$((count+1))
            done
            printf '%s\\0' "$root/hit-late"
            : > delivered
            """)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var events = [[String]](), completed = 0, resets = 0
        let runner = SearchRunner(text: "hit", scope: root, contents: false) { items, done in
            events.append(items.map(\.name))
            if done { completed += 1 }
        }
        runner.index = index
        runner.folderTools = .init(fd: tool.path)
        runner.onResultsInvalidated = { resets += 1 }
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { !events.isEmpty })
        #expect(events == [["hit-old"]] && completed == 0)
        // Simulate a different volume at the same path using two ordinary scratch directories.
        try FileManager.default.moveItem(at: root, to: s.path("previous"))
        try s.file("root/hit-new")
        runner.folderTools = nil
        NotificationCenter.default.post(name: SearchIndex.changed, object: index)
        try #require(await eventually { completed == 1 })
        #expect(resets == 1)
        runner.stop()
        try s.file("release")
        try #require(await eventually { FileManager.default.fileExists(atPath: s.path("delivered").path) })
        await nextTurn()
        #expect(completed == 1 && events.dropFirst().allSatisfy { $0 == ["hit-new"] })
    }

    @Test(arguments: [false, true])
    func growingRowsPreserveSettingsSelectionAndScroll(reduced: Bool) async throws {
        let savedMotion = Animator.reducesMotion
        Animator.reducesMotion = { reduced }
        defer { Animator.reducesMotion = savedMotion }
        let s = try Scratch()
        var style = ViewProperties()
        style.mode = .compact
        style.sortRole = .name
        style.sortOrder = .ascending
        style.showHidden = false
        ViewStyleStore().common = style
        let saved = Settings.store.data(forKey: "viewProps")
        let pane = ViewContainer(url: s.url)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !pane.model.isLoading })
        var run: SearchRunner?
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.folderTools = nil
            run = $0
        }
        pane.showSearch()
        pane.searchBar(pane.searchBar, search: "hit", everywhere: false, contents: false)
        try #require(await eventually { pane.model.isSearching && pane.statusBar.progress == nil })
        let runner = try #require(run)
        let rows = (100..<200).map { FileItem(url: s.path("hit-\($0)"), name: "hit-\($0)", isDirectory: false) }
        let hidden = FileItem(url: s.path(".hit"), name: ".hit", isDirectory: false, isHidden: true)
        runner.update(rows + [hidden], false)
        try #require(await eventually { pane.model.rows.count == 100 })
        pane.layoutSubtreeIfNeeded()
        let chosen = rows[40].url
        pane.model.selection = [chosen]
        pane.model.currentURL = chosen
        pane.list.scroll(CGPoint(x: 0, y: pane.list.frames[40].minY))
        let offset = pane.list.frames[40].minY - pane.list.visibleRect.minY
        runner.update(rows + [hidden, FileItem(url: s.path("hit-000"), name: "hit-000", isDirectory: false)], true)
        try #require(await eventually { pane.model.rows.count == 101 })
        #expect(pane.model.selection == [chosen] && pane.model.currentURL == chosen)
        #expect(abs(pane.list.frames[41].minY - pane.list.visibleRect.minY - offset) < 1)
        #expect(pane.list.transition == nil)
        let transitions = pane.list.transitions.log.count
        pane.closeSearch()
        #expect(pane.list.transitions.log.count == transitions + (reduced ? 0 : 1))
        if reduced { #expect(pane.list.transition == nil) } else { #expect(pane.list.transitions.log.last == .search) }
        #expect(pane.model.props == style)
        #expect(Settings.store.data(forKey: "viewProps") == saved)
    }
}

#if PORPOISE_TEST_HOOKS && M6_SPEED && !DEBUG
import AppKit
import Darwin
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

private typealias Row = [String: Any]
private typealias Samples = [String: [String: [Row]]]

private struct BenchmarkError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func verify(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw BenchmarkError(message()) }
}

private struct TimerMS {
    let start = DispatchTime.now().uptimeNanoseconds
    var ms: Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
}

private func resources() throws -> rusage_info_v6 {
    var info = rusage_info_v6()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
        }
    }
    try verify(result == 0 && info.ri_lifetime_max_phys_footprint > 0, "Missing Darwin process counters")
    return info
}

@MainActor private func waitFor(_ stage: String, _ ready: () -> Bool) async throws {
    let timer = TimerMS()
    while !ready() {
        try verify(timer.ms < 60_000, "Timeout at \(stage), index \(SearchIndex.shared.status.message)")
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}

private func relative(_ path: String, root: URL) throws -> String {
    let prefix = root.path + "/"
    try verify(path.hasPrefix(prefix), "Outside benchmark scope")
    return String(path.dropFirst(prefix.count)).precomposedStringWithCanonicalMapping
}

private enum Query: String, CaseIterable {
    case literal, pattern
    var text: String { self == .literal ? "quartz" : "qua[r]tz" }
}

private struct Workspace {
    let root, directory, output: URL
    let suite: String
    let defaults: UserDefaults

    init() throws {
        let env = ProcessInfo.processInfo.environment, fm = FileManager.default
        guard let out = env["M6_OUTPUT"], let tree = env["M6_TREE"],
            let store = TestEnvironment.testIndexDirectory.value(),
            let suite = TestEnvironment.defaultsSuite.value(),
            suite.range(of: #"^app\.porpoise\.tests\.[a-f0-9]{32}$"#, options: .regularExpression) != nil,
            TestEnvironment.bridge.value() == "contents-" + String(suite.suffix(32)),
            let defaults = UserDefaults(suiteName: suite), Settings.isTesting,
            let temp = FilePath.existing(fm.temporaryDirectory.path),
            let parent = FilePath.existing(URL(fileURLWithPath: out).deletingLastPathComponent().path),
            parent.hasPrefix(temp + "/porpoise-contents-"),
            FilePath.existing(tree) == parent + "/tree", FilePath.existing(store) == parent + "/index",
            URL(fileURLWithPath: out).lastPathComponent == "measurements.json", !fm.fileExists(atPath: out),
            try fm.contentsOfDirectory(atPath: store).isEmpty,
            env["M6_TRIALS"] == "20"
        else { throw BenchmarkError("Expected isolated M6 runner") }
        self.suite = suite
        self.defaults = defaults
        root = URL(fileURLWithPath: parent + "/tree", isDirectory: true)
        directory = URL(fileURLWithPath: parent + "/index", isDirectory: true)
        output = URL(fileURLWithPath: out)
    }

}

// Same display-link sampling boundary as the historical typing series. Rasterize the
// actual name cell twice to distinguish text from a blank or departing background.
@MainActor private final class FrameProbe: NSObject {
    let pane: ViewContainer
    let query: Query
    var timer = TimerMS()
    var runner: SearchRunner?
    var dispatch, first, complete, visible, settled: Double?
    var initialRevision: UInt64 = 0
    var finalRevision: UInt64 = 0
    var finalURLs = Set<URL>()

    init(_ pane: ViewContainer, _ query: Query) {
        self.pane = pane
        self.query = query
    }

    @objc func tick(_ link: CADisplayLink) {
        let model = pane.model, list = pane.list
        guard first != nil, settled == nil, model.rowsRevision > initialRevision,
            model.searchMatches?.text == query.text, !model.rows.isEmpty
        else { return }
        pane.layoutSubtreeIfNeeded()
        let final =
            complete != nil && model.rowsRevision > finalRevision && model.rows.count == finalURLs.count
            && model.searchResults?.count == finalURLs.count && Set(model.rows.map(\.item.url)) == finalURLs && list.transition == nil
            && !list.needsLayout
        if visible != nil && !final { return }
        for row in model.rows.indices {
            if drewName(list, row) {
                if visible == nil { visible = timer.ms }
                if !final { return }
            } else if final {
                return
            }
        }
        if final && list.transition == nil && !list.needsLayout { settled = timer.ms }
    }

    func drewName(_ list: ItemListView, _ row: Int) -> Bool {
        guard row < list.frames.count, !list.hiddenItems.contains(row) else { return false }
        let frame = list.frames[row], shown = list.shownFrame(row)
        let rect = list.nameTextRect(row).offsetBy(dx: shown.minX - frame.minX, dy: shown.minY - frame.minY)
            .intersection(list.visibleRect).integral
        guard !rect.isEmpty, let normal = list.bitmapImageRepForCachingDisplay(in: rect),
            let blank = list.bitmapImageRepForCachingDisplay(in: rect)
        else { return false }
        list.cacheDisplay(in: rect, to: normal)
        list.hiddenItems.insert(row)
        defer { list.hiddenItems.remove(row) }
        list.cacheDisplay(in: rect, to: blank)
        guard let a = normal.bitmapData, let b = blank.bitmapData, normal.bytesPerRow == blank.bytesPerRow else { return false }
        var changes = 0
        for y in 0..<normal.pixelsHigh {
            let start = y * normal.bytesPerRow
            for i in start..<(start + normal.pixelsWide * normal.bitsPerPixel / 8) where abs(Int(a[i]) - Int(b[i])) > 5 {
                changes += 1
                if changes > 24 { return true }
            }
        }
        return false
    }

    func enter(_ text: String, paced: Bool, requireDispatch: Bool = true) async throws {
        let field = pane.searchBar.field
        if !paced { field.stringValue = text }
        field.selectText(nil)
        guard let editor = field.currentEditor() as? NSTextView, let window = field.window else {
            throw BenchmarkError("Missing field editor")
        }
        editor.selectAll(nil)
        let keys: [Character: UInt16] = [
            "q": 12, "u": 32, "a": 0, "r": 15, "t": 17, "z": 6,
            "[": 33, "]": 30, "\r": 36,
        ]
        let sequence = paced ? text : "\r"
        for (i, character) in sequence.enumerated() {
            if i > 0 { try await Task.sleep(nanoseconds: 80_000_000) }
            guard let code = keys[character],
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code)
            else { throw BenchmarkError("Cannot type \(character)") }
            if i == sequence.count - 1 {
                try verify(runner == nil, "Premature search")
                timer = TimerMS()
            }
            editor.interpretKeyEvents([event])
        }
        try verify(field.stringValue == text && (paced || !requireDispatch || dispatch != nil), "Field submission failed")
    }

    func measure(indexed: Bool, root: URL, paced: Bool, index: SearchIndex = .shared) async throws -> Row {
        guard let screen = NSScreen.main else { throw BenchmarkError("Display required") }
        var launches = [String]()
        var invalid = false
        var received = [URL: String]()
        pane.configureSearchForTesting = { [self] search in
            search.index = index
            search.usesIndex = indexed
            search.usesSpotlight = false
            launches.append(search.matches.text)
            if search.matches.text == query.text {
                runner = search
                dispatch = timer.ms
                if !search.handles(
                    text: query.text, scope: pane.url, contents: true, everywhere: false,
                    pattern: query == .pattern)
                {
                    invalid = true
                }
            }
        }
        pane.receivedSearchForTesting = { [self] search, items, done in
            let elapsed = timer.ms
            guard search === runner else { invalid = true; return }
            if !items.isEmpty && first == nil {
                first = elapsed
                initialRevision = pane.model.rowsRevision
            }
            if done {
                complete = elapsed
                finalRevision = pane.model.rowsRevision
                finalURLs = Set(items.map(\.url))
            }
            for item in items {
                guard let line = search.snippets[item.url], line.lowercased().contains(Query.literal.text),
                    received[item.url] == nil || received[item.url] == line
                else { invalid = true; return }
                received[item.url] = line
            }
        }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        defer {
            link.invalidate()
            pane.configureSearchForTesting = nil
            pane.receivedSearchForTesting = nil
        }
        try await enter(query.text, paced: paced)
        try await waitFor("\(query) rendered, indexed \(indexed)") { self.settled != nil || invalid }
        guard !invalid, launches == [query.text], let runner, let dispatch, let first, let complete, let visible, let settled,
            runner.usedIndex == indexed, runner.queryError == nil, !runner.isTruncated,
            runner.snippetsMarkContentMatches, runner.matches.contents, first >= dispatch,
            first <= complete, first <= visible, max(complete, visible) <= settled,
            [dispatch, first, complete, visible, settled].allSatisfy({ $0.isFinite && $0 > 0 }),
            !runner.handles(
                text: query.text, scope: pane.url, contents: true, everywhere: false,
                pattern: query == .pattern),
            pane.searchBar.pattern == (query == .pattern), !paced || dispatch >= SearchBar.debounceSeconds * 1_000 - 1,
            indexed || runner.scannedDirectly
        else { throw BenchmarkError("Wrong backend or publication for \(query), \(launches)") }
        let urls = pane.model.rows.map(\.item.url).sorted { $0.path < $1.path }
        let paths = try urls.map { try relative($0.path, root: root) }
        let snippets = urls.compactMap { pane.model.searchMatches?.snippets[$0] }
        try verify(
            finalURLs == Set(urls) && received.count == urls.count && pane.model.searchResults?.map(\.url).sorted(by: { $0.path < $1.path }) == urls
                && snippets.count == urls.count && snippets == urls.compactMap { received[$0] }, "Incorrect rows or context \(paths)")
        return [
            "paths": paths, "snippets": snippets, "dispatch": dispatch, "first": first, "complete": complete,
            "visible": visible, "settled": settled, "checked": runner.checkedFiles, "usedIndex": runner.usedIndex,
            "direct": runner.scannedDirectly,
        ]
    }
}

@MainActor private extension Workspace {
    func withPane<T>(query: Query, folder: URL? = nil, _ body: @MainActor (ViewContainer) async throws -> T) async throws -> T {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 980, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = ViewContainer(url: folder ?? root)
        window.contentView = pane
        defer {
            pane.closeSearch()
            window.contentView = nil
            window.close()
        }
        try await waitFor("directory listing") { !pane.model.isLoading }
        pane.model.props.showHidden = true
        pane.showSearch()
        pane.searchBar.contents = true
        pane.searchBar.pattern = query == .pattern
        pane.layoutSubtreeIfNeeded()
        return try await body(pane)
    }

    func load(rebuild: Bool) async throws -> Double {
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [root.path]
        config.contentRoots = [root.path]
        config.exclusions = []
        let index = SearchIndex.shared
        let start = TimerMS()
        // configure resets in-memory roots and reads the manifest. Disabling
        // content between trials would delete its persisted postings.
        index.configure(config, rebuild: rebuild)
        try await waitFor("index ready") { index.hasReadySnapshot(for: root) && !index.status.building }
        _ = index.queuedPaths
        try verify(rebuild || index.status.restoredRoots == [root.path], "Snapshot was not restored")
        return start.ms
    }

    // Keep the protected text corpus intact. Exercise the same Return
    // and display probes on a separate tree with mixed file types.
    func mixedSamples() async throws -> [Row] {
        let scratch = try Scratch("MixedContents")
        defer { withExtendedLifetime(scratch) {} }
        let folder = URL(fileURLWithPath: FilePath.canonical(try scratch.folder("tree").path), isDirectory: true)
        try scratch.file("tree/body.txt", "quartz")
        try scratch.file("tree/sample.rtf", #"{\rtf1\ansi quartz}"#)
        try scratch.file("tree/binary", "quartz\0")
        try scratch.file("tree/Hidden.app/contents", "quartz")
        for i in 0..<128 { try scratch.file("tree/miss-\(i).txt", "ordinary") }
        let index = SearchIndex(directory: scratch.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [folder.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await waitFor("mixed index") { !index.status.building && index.status.updated != nil }
        var rows = [Row]()
        for indexed in [false, true] {
            try await withPane(query: .literal, folder: folder) { pane in
                for state in ["cold", "warm"] {
                    let probe = FrameProbe(pane, .literal)
                    var row = try await probe.measure(indexed: indexed, root: folder, paced: false, index: index)
                    try verify(
                        row["paths"] as? [String] == ["body.txt", "sample.rtf"] && probe.runner?.skippedReasons["Package"] == 1
                            && probe.runner?.skippedReasons["Binary or invalid UTF-8 data"] == 1,
                        "Mixed folder results")
                    row["state"] = state
                    rows.append(row)
                }
            }
        }
        return rows
    }

    func series(paced: Bool) async throws -> Samples {
        var samples = Samples()
        for trial in 0..<20 {
            let queries: [Query] = trial.isMultiple(of: 2) ? [.literal, .pattern] : [.pattern, .literal]
            for query in queries {
                for indexed in [trial.isMultiple(of: 2), !trial.isMultiple(of: 2)] {
                    let route = indexed ? "indexed" : "direct"
                    let loadMS = try await load(rebuild: false)
                    try await withPane(query: query) { pane in
                        var previous: SearchRunner?
                        for state in ["cold", "warm"] {
                            let probe = FrameProbe(pane, query)
                            var row = try await probe.measure(indexed: indexed, root: root, paced: paced)
                            try verify(previous !== probe.runner, "Repeat reused its runner")
                            previous = probe.runner
                            if state == "cold" {
                                row["loadMs"] = loadMS
                                row["restored"] = SearchIndex.shared.status.restoredRoots == [root.path]
                            }
                            samples[query.rawValue + "/" + state, default: [:]][route, default: []].append(row)
                        }
                    }
                }
            }
        }
        let label = paced ? "typed 80ms last key including debounce" : "Return"
        for key in samples.keys.sorted() {
            for (route, rows) in samples[key] ?? [:] {
                var summary = "M6 \(label) \(key) \(route) median/p95 ms"
                for field in ["loadMs", "dispatch", "first", "complete", "visible", "settled"] {
                    let values = rows.compactMap { $0[field] as? Double }.sorted()
                    if values.isEmpty { continue }
                    try verify(values.count == 20, "Missing timing")
                    summary += " \(field) " + String(format: "%.3f/%.3f", values[9], values[18])
                }
                print(summary)
            }
        }
        return samples
    }

    // Hold a real verified result just before queueing it. Replace the
    // search, release the result and fence the old worker and main queue.
    func race(indexed: Bool, truth: [String: String]) async throws -> (Int, Double) {
        try await withPane(query: .literal) { pane in
            let ready = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            var firstRunner: SearchRunner?
            var stale = 0, finished = false, drained = false
            var cancelMS = 0.0
            pane.configureSearchForTesting = { runner in
                runner.usesIndex = indexed
                runner.usesSpotlight = false
                if firstRunner == nil {
                    firstRunner = runner
                    runner.beforeBodyDelivery = {
                        ready.signal()
                        _ = release.wait(timeout: .now() + 10)
                    }
                }
            }
            defer {
                release.signal()
                pane.configureSearchForTesting = nil
                pane.receivedSearchForTesting = nil
            }
            pane.receivedSearchForTesting = { runner, items, done in
                if runner === firstRunner {
                    stale += items.count
                } else if items.contains(where: { item in
                    guard let path = try? relative(item.url.path, root: root), let line = truth[path] else { return true }
                    return runner.snippets[item.url] != line
                }) {
                    stale += 1
                } else if done {
                    finished = true
                }
            }
            let probe = FrameProbe(pane, .literal)
            try await probe.enter("ordinary", paced: false, requireDispatch: false)
            try await waitFor("verified old hit") { ready.wait(timeout: .now()) == .success }
            guard let old = firstRunner else { throw BenchmarkError("Missing old runner") }
            let timer = TimerMS()
            try await probe.enter(Query.literal.text, paced: false, requireDispatch: false)
            release.signal()
            old.afterSearchWork {
                cancelMS = timer.ms
                drained = true
            }
            try await waitFor("replacement and cancellation") {
                drained && finished && pane.model.searchMatches?.text == Query.literal.text
                    && pane.model.rows.map(\.item.url.path).sorted() == truth.keys.sorted().map { root.appendingPathComponent($0).path }
            }
            try verify(old.queuedBodyHits > 0, "Old hits never reached the cancellation guard")
            return (stale, cancelMS)
        }
    }

    func rename(truth: [String: String]) async throws -> Double {
        let expected = truth.keys.sorted()
        return try await withPane(query: .literal) { pane in
            let probe = FrameProbe(pane, .literal)
            _ = try await probe.measure(indexed: true, root: root, paced: false)
            let old = root.appendingPathComponent(expected[0])
            let new = root.appendingPathComponent("moved.txt")
            let paths = ([new.path] + expected.dropFirst().map { root.appendingPathComponent($0).path }).sorted()
            guard let runner = probe.runner else { throw BenchmarkError("Missing live runner") }
            var eventReceived = false
            runner.onBodyEventsForTesting = { changes in
                if changes.contains(old.path) || changes.contains(new.path) { eventReceived = true }
            }
            defer { runner.onBodyEventsForTesting = nil }
            let revision = pane.model.rowsRevision
            let timer = TimerMS()
            try FileManager.default.moveItem(at: old, to: new)
            try await waitFor("FSEvents rename") {
                guard eventReceived, pane.model.rowsRevision > revision, pane.model.rows.map(\.item.url.path).sorted() == paths,
                    pane.model.searchResults?.map(\.url.path).sorted() == paths,
                    pane.model.searchMatches?.snippets[new] == truth[expected[0]]
                else { return false }
                pane.layoutSubtreeIfNeeded()
                return pane.list.transition == nil && !pane.list.needsLayout && pane.model.rows.indices.allSatisfy { probe.drewName(pane.list, $0) }
            }
            return timer.ms
        }
    }
}

@MainActor struct ContentComparisonTests {
    // Exercise the real Everywhere runner against isolated roots, never the
    // login user's home. These diagnostics are separate from the rg trials.
    private func measureEverywhere(_ root: URL, indexed: Bool, mixed: Bool = false, large: Bool = false) async throws -> Row {
        var hits: [String]?
        let runner = SearchRunner(body: Query.literal.text, scope: root, pattern: false, everywhere: true) { items, done in
            if done { hits = items.map(\.name) }
        }
        runner.usesIndex = indexed
        let initial = try resources()
        let timer = TimerMS()
        runner.start()
        defer { runner.stop() }
        try await waitFor("Everywhere completion") { hits != nil }
        let elapsed = timer.ms
        let final = try resources()
        let budget = ContentSearch.ReadBudget()
        try verify(runner.usedIndex == indexed, "Unexpected Everywhere route")
        if large {
            try verify(
                runner.isTruncated && runner.visitedEntries == ContentSearch.everywhereEntryLimit && runner.checkedFiles == 0
                    && hits?.isEmpty == true, "Everywhere traversal limit")
        } else if mixed {
            try verify(
                runner.isTruncated && runner.checkedFiles == budget.documents + 1 && hits?.count == budget.documents
                    && runner.skippedReasons["Package"] == 1 && runner.skippedReasons["Binary or invalid UTF-8 data"] == 1, "Mixed Everywhere scan")
        } else if indexed {
            try verify(!runner.isTruncated && hits?.sorted() == [".hidden.txt", "body.txt"], "Indexed Everywhere recall")
        } else {
            try verify(runner.isTruncated && runner.checkedFiles == budget.files, "Everywhere read limit")
        }
        let row: Row = [
            "ms": elapsed, "energyNJ": final.ri_energy_nj - initial.ri_energy_nj,
            "checked": runner.checkedFiles, "partial": runner.isTruncated, "skips": runner.skippedReasons,
            "indexed": indexed, "mixed": mixed, "large": large, "visited": runner.visitedEntries,
        ]
        print("M6 Everywhere single pass including watcher setup, process energy delta", row)
        return row
    }

    @Test func compareContents() async throws {
        let work = try Workspace()
        _ = NSApplication.shared
        let fm = FileManager.default
        let support = Settings.supportFolder.deletingLastPathComponent()
        let ownsSupport =
            support.lastPathComponent == "porpoise-test-" + work.suite.replacingOccurrences(of: ".", with: "-")
            && !fm.fileExists(atPath: support.path)
        defer {
            SearchIndex.shared.configure(IndexConfiguration())
            _ = SearchIndex.shared.queuedPaths
            work.defaults.removePersistentDomain(forName: work.suite)
            if ownsSupport { try? fm.removeItem(at: support) }
        }
        let info = ProcessInfo.processInfo
        print(
            "M6 release \(info.operatingSystemVersionString), CPUs \(info.activeProcessorCount), memory \(info.physicalMemory) bytes, low power \(info.isLowPowerModeEnabled), thermal \(info.thermalState.rawValue)"
        )
        print(
            "M6 20 fresh panes with snapshot reopened before timing, immediate repeats through Return or retyping in the same pane, OS caches retained. ASCII case-insensitive quartz literal and qua[r]tz regex, bodies only. Historical mixed M1 is incomparable."
        )
        print(
            "M6 warm Return clears prior rows on submission. The display probe waits for a new rows revision. Return during a live patch joins the active search."
        )
        print("M6 typed80ms, mixedFolder and everywhere are diagnostic only. The verifier does not validate those rows.")
        print(
            "M6 Everywhere limits unindexed traversal to \(ContentSearch.everywhereEntryLimit) entries and direct reads to 4096 files, 128 MiB and 32 documents. Indexed folders and their access paths remain traversable. Posting hits are verified outside the direct read limits."
        )
        print(
            "M6 protected rg launch to first NUL and exit vs Return to first verified and done callbacks including main loop delay. Display-link bitmap sampling includes layout and drawing, excludes scanout. Verifier reports all median losses."
        )
        print(
            "M6 warm indexed Return p95 visible <=150 ms, settled <=350 ms. Peak <=1 GiB, rename <=5 s, cancel <=500 ms. Text excludes documents, binary data, links, packages and cloud placeholders."
        )
        // More entries than the walk permits. Each is too large to admit,
        // so neither file count nor bytes can terminate this traversal.
        let large = try Scratch("EverywhereTraversal")
        let oversized = try large.file("large", size: Int(ContentSearch.ReadBudget().bytes) + 1)
        for i in 0..<(ContentSearch.everywhereEntryLimit + 256) {
            try fm.linkItem(at: oversized, to: large.path("entry-\(i)"))
        }
        let initial = try resources()
        let build = try await work.load(rebuild: true)
        let files = try fm.contentsOfDirectory(at: work.directory, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = try files.filter { $0.pathExtension == "idx" }.reduce(0) {
            $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        try verify(bytes > 0, "Missing snapshot")
        let samples = try await work.series(paced: false)
        let typed = try await work.series(paced: true)
        // Derive independent body-only truth after both series so no
        // reference scan primes a cold trial. Count hard links by path.
        let truth = try await Task.detached { [root = work.root] in
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            else { throw BenchmarkError("Missing tree") }
            var count = 0, lines = [String: String]()
            while let file = entries.nextObject() as? URL {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
                count += 1
                let body = try String(contentsOf: file, encoding: .utf8)
                if let line = body.split(whereSeparator: { $0.isNewline }).first(where: { $0.lowercased().contains(Query.literal.text) }) {
                    lines[try relative(file.path, root: root)] = String(line)
                }
            }
            return (count: count, lines: lines)
        }.value
        let paths = truth.lines.keys.sorted()
        let snippets = paths.compactMap { truth.lines[$0] }
        try verify(!paths.isEmpty, "Missing body truth")
        for series in [samples, typed] {
            try verify(Set(series.keys) == ["literal/cold", "literal/warm", "pattern/cold", "pattern/warm"], "Missing query or state")
            for (key, routes) in series {
                try verify(Set(routes.keys) == ["direct", "indexed"], "Missing route for \(key)")
                for (route, rows) in routes {
                    try verify(rows.count == 20, "Incomplete trials for \(key) \(route)")
                    for row in rows {
                        guard row["paths"] as? [String] == paths, row["snippets"] as? [String] == snippets,
                            let checked = row["checked"] as? Int,
                            route == "indexed" ? checked < truth.count : checked == truth.count
                        else { throw BenchmarkError("Incorrect body rows or route for \(key) \(route)") }
                    }
                }
            }
        }
        let mixedFolder = try await work.mixedSamples()
        let everywhereDirect = try await measureEverywhere(work.root, indexed: false)
        let everywhereIndexed = try await measureEverywhere(work.root, indexed: true)
        let mixed = try Scratch()
        try mixed.file("binary", "quartz\0")
        try mixed.file("Hidden.app/contents", "quartz")
        for i in 0...ContentSearch.ReadBudget().documents {
            try mixed.file("sample-\(i).rtf", #"{\rtf1\ansi quartz}"#)
        }
        let everywhereMixed = try await measureEverywhere(mixed.url, indexed: false, mixed: true)
        let everywhereLarge = try await measureEverywhere(large.url, indexed: false, large: true)
        withExtendedLifetime((mixed, large)) {}
        var stale = 0, races = 0, cancel = 0.0
        for i in 0..<20 {
            let result = try await work.race(indexed: i.isMultiple(of: 2), truth: truth.lines)
            stale += result.0
            races += 1
            cancel = max(cancel, result.1)
        }
        let rename = try await work.rename(truth: truth.lines)
        let document = work.output.deletingLastPathComponent().appendingPathComponent("sample.rtf")
        try Data(#"{\rtf1\ansi Document sample}"#.utf8).write(to: document, options: .withoutOverwriting)
        let extraction = try await Task.detached {
            let timer = TimerMS()
            let result = ContentScanner.scan(document, query: "sample", regex: false, cancelled: { false })
            let elapsed = timer.ms
            try verify(result.snippet?.contains("sample") == true, "RTF extraction failed")
            return elapsed
        }.value
        let final = try resources()
        try verify(final.ri_energy_nj > initial.ri_energy_nj, "Missing energy counter")
        print(
            "M6 separate generated RTF extraction including file open and matching \(extraction) ms. Process lifetime peak physical footprint and energy delta from build through document extraction exclude child processes."
        )
        let cold = samples.filter { $0.key.hasSuffix("/cold") }.values.flatMap { $0["indexed"] ?? [] }
        let direct = samples.values.flatMap { $0["direct"] ?? [] }
        let restored = !cold.isEmpty && cold.allSatisfy { $0["restored"] as? Bool == true && $0["usedIndex"] as? Bool == true }
        let bypassed = !direct.isEmpty && direct.allSatisfy { $0["direct"] as? Bool == true && $0["usedIndex"] as? Bool == false }
        let report: Row = [
            "mixedFolder": mixedFolder,
            "everywhere": [everywhereDirect, everywhereIndexed, everywhereMixed, everywhereLarge],
            "samples": samples, "typed80ms": typed, "buildMs": build, "indexBytes": bytes, "snapshotLoaded": restored,
            "directBypassedIndex": bypassed,
            "peakBytes": final.ri_lifetime_max_phys_footprint, "energyNJ": final.ri_energy_nj - initial.ri_energy_nj,
            "races": races, "stale": stale, "cancelMs": cancel, "renameVisibleMs": rename, "rtfMs": extraction,
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: work.output, options: .withoutOverwriting)
    }
}
#endif

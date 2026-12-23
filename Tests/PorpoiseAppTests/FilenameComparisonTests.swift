#if PORPOISE_TEST_HOOKS && M5_INDEX_POLICY && !DEBUG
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
    case name, path, m1
    var text: String { self == .path ? "path:m5scope/ file:" : "needle" }
    func command(fd: String, root: URL) throws -> [String] {
        let search = FolderSearch(
            spec: try SearchSpec(text), scope: root, limit: 5000,
            tools: .init(fd: fd)
        ) { _, _, _ in }
        return search.command
    }
}

private let truth = [
    "name": [".hidden/needle.txt", "a/Needle.txt", "b/needle.txt"],
    "path": ["x/m5scope/one.txt", "y/m5scope/two.txt"],
]

private struct Workspace {
    let root, original, directory, output: URL
    let fd, suite: String
    let defaults: UserDefaults

    init() throws {
        let env = ProcessInfo.processInfo.environment, fm = FileManager.default
        guard let out = env["M5_OUTPUT"], let tree = env["M5_ORIGINAL"],
            let store = TestEnvironment.testIndexDirectory.value(),
            let suite = TestEnvironment.defaultsSuite.value(),
            suite.range(of: #"^app\.porpoise\.tests\.[a-f0-9]{32}$"#, options: .regularExpression) != nil,
            TestEnvironment.bridge.value() == "names-" + String(suite.suffix(32)),
            let defaults = UserDefaults(suiteName: suite), Settings.isTesting,
            let temp = FilePath.existing(fm.temporaryDirectory.path),
            let parent = FilePath.existing(URL(fileURLWithPath: out).deletingLastPathComponent().path),
            parent.hasPrefix(temp + "/porpoise-names-"),
            FilePath.existing(tree) == parent + "/original", FilePath.existing(store) == parent + "/index",
            URL(fileURLWithPath: out).lastPathComponent == "measurements.json", !fm.fileExists(atPath: out),
            try fm.contentsOfDirectory(atPath: store).isEmpty,
            let fd = env["PATH"]?.split(separator: ":").map({ String($0) + "/fd" }).first(where: fm.isExecutableFile(atPath:))
        else { throw BenchmarkError("Expected isolated M5 runner and PATH fd") }
        self.fd = fd
        self.suite = suite
        self.defaults = defaults
        root = URL(fileURLWithPath: parent + "/large", isDirectory: true)
        original = URL(fileURLWithPath: parent + "/original", isDirectory: true)
        directory = URL(fileURLWithPath: parent + "/index", isDirectory: true)
        output = URL(fileURLWithPath: out)
    }

    func generate() throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        for folder in [".hidden", "a", "b", "x", "y", "x/m5scope", "y/m5scope"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: false)
        }
        let targets = truth.values.flatMap { $0 }
        for file in targets { try Data().write(to: root.appendingPathComponent(file)) }
        var count = targets.count + 7
        for batch in 0..<200 {
            let folder = root.appendingPathComponent("batch\(batch)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let prefix = folder.path + "/record-"
            count += 1
            for i in 0..<500 {
                let handle = open(prefix + "\(i).txt", O_WRONLY | O_CREAT | O_EXCL, 0o600)
                try verify(handle >= 0 && close(handle) == 0, "Scratch creation failed \(errno)")
                count += 1
            }
        }
        return count
    }
}

private func synthetic() throws -> Int {
    var table = NameIndex()
    let root = table.append(name: "/synthetic", directory: true)
    table.reserveCapacity(entries: 1_002_000, foldedBytes: 16_000_000, nameBytes: 16_000_000, namedEntries: 1_002_000)
    let build = TimerMS()
    for i in 0..<1000 {
        let parent = table.append(name: i == 999 ? "m5scope" : "group\(i)", parent: root, directory: true)
        autoreleasepool {
            for j in 0..<1000 {
                table.append(name: j == 999 ? "Needle.txt" : "record-\(j).txt", parent: parent)
            }
        }
    }
    let elapsed = build.ms
    for query in [Query.name, .path] {
        let spec = try IndexQuery(query.text)
        let timer = TimerMS()
        let hits = table.search(spec)
        let ms = timer.ms
        try verify(
            hits.count == 1000
                && hits.allSatisfy {
                    query == .name ? table.path($0).hasSuffix("/Needle.txt") : table.path($0).contains("/m5scope/")
                }, "Synthetic \(query) recall")
        print("M5 synthetic \(table.count - 1) build \(elapsed) ms, \(query) search \(ms) ms, \(hits.count) hits")
    }
    return table.count - 1
}

private func version(_ tool: String) throws -> String {
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: tool)
    task.arguments = ["--version"]
    task.standardOutput = pipe
    try task.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    try verify(task.terminationStatus == 0 && !data.isEmpty, "Version failed for \(tool)")
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\n", with: " ")
}

// Read as bytes arrive. A line reader or waitUntilExit polling would distort short trials.
private func standalone(_ fd: String, query: Query, root: URL) throws -> Row {
    let task = Process(), pipe = Pipe(), exit = DispatchSemaphore(value: 0)
    task.executableURL = URL(fileURLWithPath: fd)
    task.arguments = Array(try query.command(fd: fd, root: root).dropFirst())
    let spec = try SearchSpec(query.text)
    task.standardOutput = pipe
    task.standardInput = FileHandle.nullDevice
    task.terminationHandler = { _ in exit.signal() }
    var bytes = Data(), arrivals = [(end: Int, ms: Double)]()
    let timer = TimerMS()
    try task.run()
    while true {
        let chunk = pipe.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        arrivals.append((bytes.count + chunk.count, timer.ms))
        bytes.append(chunk)
    }
    exit.wait()
    let complete = timer.ms
    guard task.terminationStatus == 0, bytes.last == 0 else { throw BenchmarkError("Incomplete fd stream") }
    // Discovery also admits Unicode candidates and directories. Attribute the first
    // matching record to its terminating NUL's read, excluding post-run validation.
    var first: Double?
    var paths = [String]()
    for record in [UInt8](bytes).split(separator: 0) {
        let path = String(decoding: record, as: UTF8.self)
        let name = try relative(path, root: root)
        guard let item = FileItem.load(URL(fileURLWithPath: path)) else {
            throw BenchmarkError("Missing fd candidate \(name)")
        }
        guard spec.nameMatches(item.name), spec.metadataMatches(item) else { continue }
        if first == nil { first = arrivals.first { $0.end > record.endIndex }?.ms }
        paths.append(name)
    }
    guard let first else { throw BenchmarkError("Missing matching fd output") }
    paths.sort()
    return ["paths": paths, "count": paths.count, "first": first, "complete": complete]
}

// Same display-link sampling boundary as the historical typing series. Rasterize the
// actual name cell twice to distinguish text from a blank or departing background.
@MainActor private final class FrameProbe: NSObject {
    let pane: ViewContainer
    let query: Query
    var timer = TimerMS()
    var typingStart = TimerMS()
    var runner: SearchRunner?
    var dispatch, first, complete, visible, settled: Double?
    var initialRevision: UInt64 = 0
    var finalRevision: UInt64 = 0

    init(_ pane: ViewContainer, _ query: Query) {
        self.pane = pane
        self.query = query
    }

    // Each accepted callback sets progress synchronously after queuing its sort.
    // StatusBarView writes toolTip on every update, including repeated values.
    func callback() {
        guard dispatch != nil, complete == nil else { return }
        let progress = pane.statusBar.progress
        guard progress == 0.5 || progress == nil else { return }
        let elapsed = timer.ms
        if first == nil {
            first = elapsed
            initialRevision = pane.model.rowsRevision
        }
        if progress == nil {
            complete = elapsed
            finalRevision = pane.model.rowsRevision
        }
    }

    @objc func tick(_ link: CADisplayLink) {
        let model = pane.model, list = pane.list
        guard first != nil, settled == nil, model.rowsRevision > initialRevision,
            model.searchMatches?.text == query.text, !model.rows.isEmpty
        else { return }
        pane.layoutSubtreeIfNeeded()
        let final =
            complete != nil && model.rowsRevision > finalRevision && model.rows.count == model.searchResults?.count && list.transition == nil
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

    func typeQuery(paced: Bool = false, textOverride: String? = nil) async throws {
        let field = pane.searchBar.field
        field.selectText(nil)
        guard let editor = field.currentEditor() as? NSTextView, let window = field.window else {
            throw BenchmarkError("Missing field editor")
        }
        editor.selectAll(nil)
        let keys: [Character: UInt16] = [
            "n": 45, "e": 14, "d": 2, "l": 37, "p": 35, "a": 0, "t": 17,
            "h": 4, ":": 41, "m": 46, "5": 23, "s": 1, "c": 8, "o": 31, "/": 44, " ": 49, "f": 3, "i": 34,
        ]
        let text = textOverride ?? query.text
        for (i, character) in text.enumerated() {
            if paced && i > 0 { try await Task.sleep(nanoseconds: 80_000_000) }
            guard let code = keys[character],
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: character == ":" ? [.shift] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code)
            else { throw BenchmarkError("Cannot type \(character)") }
            if i == 0 { typingStart = TimerMS() }
            if i == text.count - 1 { timer = TimerMS() }
            editor.interpretKeyEvents([event])
        }
        try verify(field.stringValue == text, "Unexpected field text \(field.stringValue)")
    }

    func measure(indexed: Bool, fd: String, root: URL, paced: Bool) async throws -> Row {
        guard let screen = NSScreen.main else { throw BenchmarkError("Display required") }
        var launches = [String]()
        pane.configureSearchForTesting = { [self] search in
            search.usesIndex = indexed
            search.usesSpotlight = false
            search.folderTools = .init(fd: fd, nativeNames: true)
            launches.append(search.matches.text)
            // Prefix runners do real work, but only the final runner starts the timing series.
            guard search.matches.text == query.text else { return }
            runner = search
            dispatch = timer.ms
        }
        let observation = pane.statusBar.observe(\.toolTip, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.callback() }
        }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        defer {
            link.invalidate()
            observation.invalidate()
            pane.configureSearchForTesting = nil
        }
        try await typeQuery(paced: paced)
        try await waitFor("\(query) rendered, indexed \(indexed)") { self.settled != nil }
        let expected = paced ? (1...query.text.count).map { String(query.text.prefix($0)) } : [query.text]
        try verify(launches == expected, "Unexpected query launches \(launches), expected \(expected)")
        guard let runner, let dispatch, let first, let complete, let visible, let settled,
            runner.usedIndex == indexed, runner.queryError == nil, !runner.isTruncated,
            runner.snippetsMarkContentMatches, !runner.matches.contents, first >= dispatch
        else { throw BenchmarkError("Wrong backend or incomplete publication for \(query)") }
        let paths = try pane.model.rows.map { try relative($0.item.url.path, root: root) }.sorted()
        let results = try (pane.model.searchResults ?? []).map { try relative($0.url.path, root: root) }.sorted()
        try verify(paths == results, "Rendered rows differ from final results")
        let typing = Double(timer.start - typingStart.start) / 1e6
        return [
            "paths": paths, "count": paths.count, "launches": launches.count, "dispatch": dispatch, "first": first, "complete": complete,
            "typingMs": typing, "firstKeyToSettledMs": typing + settled,
            "engineFirst": first - dispatch, "engineComplete": complete - dispatch, "visible": visible, "settled": settled,
        ]
    }
}

@MainActor private extension Workspace {
    func withPane<T>(root: URL, _ body: @MainActor (ViewContainer) async throws -> T) async throws -> T {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 980, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = ViewContainer(url: root)
        window.contentView = pane
        defer {
            pane.closeSearch()
            window.contentView = nil
            window.close()
        }
        try await waitFor("directory listing") { !pane.model.isLoading }
        pane.model.props.showHidden = true
        pane.showSearch()
        pane.searchBar.contents = false
        pane.layoutSubtreeIfNeeded()
        return try await body(pane)
    }

    func pair(_ query: Query, root: URL, indexed: Bool, paced: Bool, probeStale: Bool, expected: [String]) async throws -> (rows: [Row], stale: Int) {
        try await withPane(root: root) { pane in
            let cold = FrameProbe(pane, query), warm = FrameProbe(pane, query)
            let a = try await cold.measure(indexed: indexed, fd: fd, root: root, paced: paced)
            let b = try await warm.measure(indexed: indexed, fd: fd, root: root, paced: paced)
            try verify(cold.runner !== warm.runner, "Warm query did not start a new search")
            var stale = probeStale ? try await raceReplacement(pane, query: query, root: root, indexed: indexed, expected: expected) : 0
            if probeStale && !indexed {
                stale += try await raceReplacement(pane, query: query, root: root, indexed: false, expected: expected, native: true)
            }
            return ([a, b], stale)
        }
    }

    // Outside timed trials, pause both queries after discovery. Release the
    // cancelled search while its replacement still has results pending.
    func raceReplacement(_ pane: ViewContainer, query: Query, root: URL, indexed: Bool, expected: [String], native: Bool = false) async throws -> Int
    {
        let scratch = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer {
            pane.configureSearchForTesting = nil
            try? fm.removeItem(at: scratch)
        }
        let old = FrameProbe(pane, query == .name ? .path : .name), current = FrameProbe(pane, query)
        let oldHit = query == .m1 ? "noise.txt" : (query == .name ? "one.txt" : "Needle.txt")
        func hold(_ probe: FrameProbe, _ label: String, text: String? = nil) async throws {
            let gate = scratch.appendingPathComponent(label)
            try fm.createDirectory(at: gate, withIntermediateDirectories: false)
            let script = gate.appendingPathComponent("hold")
            if !indexed && !native {
                let body = """
                    #!/bin/sh
                    set -eu
                    cd "${0%/*}"
                    fd "$@" > batch
                    test -s batch
                    trap '' TERM
                    : > ready
                    n=0
                    until test -f release; do
                        n=$((n+1))
                        test "$n" -lt 3000 || exit 1
                        /bin/sleep 0.01
                    done
                    /bin/cat batch
                    : > delivered
                    """
                try body.write(to: script, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            }
            pane.configureSearchForTesting = { runner in
                runner.usesSpotlight = false
                runner.usesIndex = indexed
                runner.folderTools = .init(fd: indexed || native ? self.fd : script.path, nativeNames: native)
                if indexed || native {
                    let pause: @Sendable () -> Void = {
                        let release = gate.appendingPathComponent("release").path
                        if FileManager.default.fileExists(atPath: release) { return }
                        try? Data().write(to: gate.appendingPathComponent("ready"))
                        let timeout = TimerMS()
                        while !FileManager.default.fileExists(atPath: release) {
                            if timeout.ms >= 30_000 {
                                try? Data().write(to: gate.appendingPathComponent("expired"))
                                return
                            }
                            Thread.sleep(forTimeInterval: 0.001)
                        }
                    }
                    if native { runner.beforeFolderLoad = pause } else { runner.beforeIndexedLoad = pause }
                }
                probe.runner = runner
                probe.dispatch = probe.timer.ms
            }
            try await probe.typeQuery(textOverride: text)
        }
        try await hold(old, "old", text: query == .m1 ? "noise" : nil)
        try await waitFor("old discovery") { fm.fileExists(atPath: scratch.path + "/old/ready") }
        guard let retired = old.runner, pane.statusBar.progress == 0.1 else {
            throw BenchmarkError("Old search did not pause before publication")
        }
        weak var reader = Mirror(reflecting: retired).descendant("folderSearch") as? FolderSearch
        let queue = Mirror(reflecting: retired).descendant("loadQueue") as? DispatchQueue
        if indexed {
            guard let queue else { throw BenchmarkError("Missing indexed worker") }
            // The main-queue marker follows any publication enqueued by the metadata work.
            queue.async {
                DispatchQueue.main.async { try? Data().write(to: scratch.appendingPathComponent("old/delivered")) }
            }
        } else if native {
            try verify(reader != nil, "Missing held native folder worker")
        } else {
            let batch = try Data(contentsOf: scratch.appendingPathComponent("old/batch"))
            try verify(
                reader != nil && batch.contains(0) && batch.range(of: Data(oldHit.utf8)) != nil,
                "Missing held fd match")
        }
        let observation = pane.statusBar.observe(\.toolTip, options: [.new]) { _, _ in
            MainActor.assumeIsolated { current.callback() }
        }
        defer { observation.invalidate() }
        try await hold(current, "new")
        try await waitFor("replacement discovery") { fm.fileExists(atPath: scratch.path + "/new/ready") }
        try verify(
            current.runner != nil && current.runner !== retired && Mirror(reflecting: retired).descendant("stopped") as? Bool == true,
            "Replacement did not cancel old search")
        try Data().write(to: scratch.appendingPathComponent("old/release"))
        try await waitFor("cancelled worker and pipe drain") {
            reader == nil && (native || fm.fileExists(atPath: scratch.path + "/old/delivered"))
        }
        let stale = current.first != nil || pane.statusBar.progress != 0.1 || pane.model.searchMatches != nil || !pane.model.rows.isEmpty
        try Data().write(to: scratch.appendingPathComponent("new/release"))
        try await waitFor("replacement rows") {
            current.complete != nil && pane.model.searchMatches?.text == query.text && pane.model.rowsRevision > current.finalRevision
                && pane.list.transition == nil
        }
        let paths = try pane.model.rows.map { try relative($0.item.url.path, root: root) }.sorted()
        try verify(
            !fm.fileExists(atPath: scratch.path + "/old/expired") && !fm.fileExists(atPath: scratch.path + "/new/expired"), "Search hold expired")
        try verify(
            current.runner?.usedIndex == indexed && current.runner?.snippetsMarkContentMatches == true && paths == expected,
            "Wrong replacement backend or rows")
        return stale ? 1 : 0
    }

    func cap(indexed: Bool, native: Bool = false) async throws -> Bool {
        var final: [FileItem]?
        let runner = SearchRunner(text: "record-", scope: root, contents: false) { items, done in
            if done { final = items }
        }
        runner.usesIndex = indexed
        runner.usesSpotlight = false
        runner.folderTools = .init(fd: fd, nativeNames: native)
        runner.start()
        defer { runner.stop() }
        try await waitFor("5000 cap") { final != nil }
        guard let final, final.count == 5000, Set(final.map(\.url)).count == 5000,
            final.allSatisfy({ $0.name.hasPrefix("record-") }), runner.usedIndex == indexed,
            runner.snippetsMarkContentMatches, runner.isTruncated
        else { throw BenchmarkError("Missing truncation, indexed \(indexed)") }
        return runner.isTruncated
    }

    // Keep the original query running. Only the live watcher and SearchRunner
    // can publish the replacement. Check the actual rows after transitions end.
    func visibleRename() async throws -> Double {
        try await withPane(root: root) { pane in
            let probe = FrameProbe(pane, .name)
            let before = try await probe.measure(indexed: true, fd: fd, root: root, paced: false)
            guard let paths = truth["name"], before["paths"] as? [String] == paths else {
                throw BenchmarkError("Unexpected rows before rename")
            }
            let old = "a/Needle.txt", new = "a/needle-renamed.txt"
            let expected = paths.map { root.appendingPathComponent($0 == old ? new : $0).path }.sorted()
            let revision = pane.model.rowsRevision
            let timer = TimerMS()
            try FileManager.default.moveItem(at: root.appendingPathComponent(old), to: root.appendingPathComponent(new))
            try await waitFor("live rename rendered") {
                guard pane.model.rowsRevision > revision, pane.model.searchMatches?.text == Query.name.text,
                    pane.model.rows.map({ $0.item.url.path }).sorted() == expected,
                    pane.model.searchResults?.map({ $0.url.path }).sorted() == expected
                else { return false }
                pane.layoutSubtreeIfNeeded()
                return pane.list.transition == nil && !pane.list.needsLayout && pane.model.rows.indices.allSatisfy { probe.drewName(pane.list, $0) }
            }
            try verify(probe.runner?.usedIndex == true, "Rename required fallback")
            return timer.ms
        }
    }

    func refresh() async throws -> Double {
        let index = SearchIndex.shared
        let old = root.appendingPathComponent("batch0/record-0.txt")
        let new = root.appendingPathComponent("batch0/renamed.txt")
        let folder = old.deletingLastPathComponent()
        try verify(index.search("record-0.txt", scope: folder)?.paths == [old.path], "Missing pre-rename hit")
        let timer = TimerMS()
        try FileManager.default.moveItem(at: old, to: new)
        try await waitFor("rename refresh") {
            index.search("renamed.txt", scope: folder)?.paths == [new.path] && index.search("record-0.txt", scope: folder)?.paths == []
        }
        return timer.ms
    }
}

// Historical protected audit at 5cedd9a4ed, 20 trials, milliseconds.
// Each pair is median/p95. Columns are first and complete for each route.
// These values describe the previous implementation only and never enter compare().
// series workload     fd first      fd complete    folder first   folder complete  indexed first  indexed complete
// paced  m1/cold      6.456/10.039  11.764/15.690  17.495/21.023  22.251/25.203    8.865/11.571   8.905/11.619
// paced  m1/warm      6.239/8.734   11.653/13.853  20.126/21.873  23.896/26.887    8.606/12.978   8.648/13.032
// paced  name/cold   16.378/30.606  63.464/83.163  23.347/42.941  68.359/77.544    5.936/10.047   5.961/10.091
// paced  name/warm   13.582/25.259  61.292/72.348  24.068/38.600  66.910/78.970    9.351/11.199   9.396/11.249
// paced  path/cold    8.319/20.453  63.100/77.967  10.557/18.481  63.703/72.537   15.706/16.688  16.752/18.210
// paced  path/warm    6.489/21.882  59.396/70.037  10.396/18.320  63.167/71.447   15.866/17.819  17.145/18.586
// burst  m1/cold      6.456/10.039  11.764/15.690  15.583/20.433  21.844/26.652   10.042/11.530  10.065/11.557
// burst  m1/warm      6.239/8.734   11.653/13.853   9.975/13.921  15.390/18.821    3.483/4.726    3.499/4.747
// burst  name/cold   16.378/30.606  63.464/83.163  25.757/50.447  73.917/91.621   10.956/14.991  10.977/15.016
// burst  name/warm   13.582/25.259  61.292/72.348  20.504/37.644  65.940/75.791    4.041/7.652    4.117/7.689
// burst  path/cold    8.319/20.453  63.100/77.967  18.604/34.947  69.252/79.238   15.292/18.927  15.519/18.961
// burst  path/warm    6.489/21.882  59.396/70.037  14.443/27.318  62.527/72.464    9.578/10.505  10.300/11.766
private func compare(_ samples: Samples, series: String, summary: inout [String]) throws -> [String] {
    var losses = [String]()
    let source = TestPaths.repo.appendingPathComponent("Benchmarks/Search/baseline.json")
    let data = try JSONSerialization.jsonObject(with: Data(contentsOf: source)) as? Row
    guard let history = data?["stats"] as? [String: [String: [Double]]] else {
        throw BenchmarkError("Missing historical statistics")
    }
    func ranks(_ rows: [Row], _ metric: String) throws -> [Double] {
        let series = rows.compactMap { $0[metric] as? Double }.sorted()
        try verify(series.count == 20, "Incomplete \(metric)")
        return [series[9], series[18]]
    }
    func format(_ values: [Double]) -> String {
        values.map { String(format: "%.3f", $0) }.joined(separator: "/")
    }
    func outcome(_ current: [Double], _ reference: [Double]) -> String {
        zip(current, reference).map { $0 < $1 ? "WIN" : ($0 > $1 ? "LOSS" : "TIE") }.joined(separator: "/")
    }
    print("M5 \(series) median/p95 ms, nearest ranks 10/19. App from last key, engine from dispatch, fd from launch to NUL/exit.")
    print("M5 CLI and UI have different work and timing boundaries. Bitmap draws exclude physical scanout.")
    print("M5 M1 comparison uses saved typing and CLI ranks on the original fixture only. M1 indexed content too.")
    for key in samples.keys.sorted() {
        guard let group = samples[key], let cli = group["fd"], let state = key.split(separator: "/").last else {
            throw BenchmarkError("Incomplete group \(key)")
        }
        var row = "M5 \(series) \(key)"
        for backend in ["fd", "folder", "indexed"] {
            guard let rows = group[backend] else { throw BenchmarkError("Missing \(backend)") }
            row += " \(backend)"
            var missed = [String: [String]]()
            let mode = backend == "fd" ? "cli" : "type"
            if backend != "fd" {
                let typing = try ranks(rows, "typingMs")
                let total = try ranks(rows, "firstKeyToSettledMs")
                print("M5 \(series) \(key) \(backend) first to last key \(format(typing)) ms, first key to settled \(format(total)) ms")
            }
            if backend == "indexed" && state == "cold" {
                let loads = try ranks(rows, "loadMs")
                print("M5 \(series) \(key) snapshot load \(format(loads)) ms before typing")
            }
            let metrics = ["first", "complete"] + (backend == "fd" ? [] : ["dispatch", "engineFirst", "engineComplete", "visible", "settled"])
            for metric in metrics {
                let current = try ranks(rows, metric)
                row += " " + format(current)
                let label = "\(series) \(key) \(backend) \(metric)"
                var line = "M5 \(label) \(format(current))"
                func compareMedian(_ reference: [Double], against name: String) {
                    if current[0] >= reference[0] {
                        missed[name, default: []].append(metric)
                        losses.append("\(label) \(format(current)) vs \(name) \(format(reference))")
                    }
                }
                if backend != "fd", ["first", "complete", "engineFirst", "engineComplete"].contains(metric) {
                    let field = metric.lowercased().hasSuffix("first") ? "first" : "complete"
                    let ref = try ranks(cli, field)
                    compareMedian(ref, against: "fd")
                    line += " vs fd \(format(ref)) \(outcome(current, ref))"
                    if key.hasPrefix("m1/"), let saved = history["fd/needle/\(state)/cli"]?[field],
                        saved.count == 2, saved[0] < ref[0]
                    {
                        compareMedian(saved, against: "historical M1 fd")
                        line += " vs faster M1 fd \(format(saved)) \(outcome(current, saved))"
                    }
                }
                if key.hasPrefix("m1/") {
                    let name = ["visible": "renderFirst", "settled": "renderComplete"][metric] ?? metric
                    guard let prior = history["\(backend)/needle/\(state)/\(mode)"]?[name], prior.count == 2 else {
                        throw BenchmarkError("Missing M1 \(backend) \(state) \(name)")
                    }
                    if backend != "fd" { compareMedian(prior, against: "historical M1") }
                    line += " vs historical M1 \(format(prior)) \(outcome(current, prior))"
                }
                print(line)
            }
            // Keep each loss next to its workload even in a tail-only check log.
            for name in missed.keys.sorted() {
                row += " [OPEN LOSS vs \(name) \(missed[name, default: []].joined(separator: ","))]"
            }
        }
        summary.append(row)
    }
    return losses
}

@MainActor struct FilenameComparisonTests {
    private var index: SearchIndex { SearchIndex.shared }

    private func unload() {
        index.configure(IndexConfiguration())
        _ = index.queuedPaths
    }

    private func load(_ root: URL, rebuild: Bool) async throws -> Double {
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [root.path]
        config.exclusions = []
        config.content = false
        let start = TimerMS()
        index.configure(config, rebuild: rebuild)
        try await waitFor("index readiness") { index.hasReadySnapshot(for: root) && !index.status.building }
        _ = index.queuedPaths
        return start.ms
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["M5_OUTPUT"] != nil))
    func compareFilenames() async throws {
        let work = try Workspace()
        _ = NSApplication.shared
        let fm = FileManager.default
        let support = Settings.supportFolder.deletingLastPathComponent()
        let ownsSupport =
            support.lastPathComponent == "porpoise-test-" + work.suite.replacingOccurrences(of: ".", with: "-")
            && !fm.fileExists(atPath: support.path)
        defer {
            unload()
            work.defaults.removePersistentDomain(forName: work.suite)
            if ownsSupport { try? fm.removeItem(at: support) }
        }
        let info = ProcessInfo.processInfo
        let fdVersion = try version(work.fd)
        let swift = try version("/usr/bin/swift")
        let environment: Row = [
            "os": info.operatingSystemVersionString, "processors": info.activeProcessorCount,
            "memoryBytes": info.physicalMemory, "lowPower": info.isLowPowerModeEnabled,
            "thermal": info.thermalState.rawValue, "swift": swift, "fd": work.fd,
        ]
        print("M5 release \(fdVersion) \(environment)")
        print("M5 cold fresh pane and reloaded snapshot, warm repeat, new fd processes, OS caches retained")
        print("M5 indexed edits revalidate recent regular-file metadata within a pane. Fresh panes start empty.")
        print("M5 native folder searches start with empty leaf hints per pane. Later prefixes and repeats can skip verified unchanged APFS leaves.")
        for query in Query.allCases {
            let command = try query.command(fd: work.fd, root: query == .m1 ? work.original : work.root)
            print("M5 \(query) typing '\(query.text)' vs native FolderSearch and standalone \(command.joined(separator: " "))")
        }
        print("M5 fd first is the first matching NUL read after checking discovery candidates offline. Historical M1 fd used default buffering.")
        let initial = try resources()
        let syntheticCount = try synthetic()
        let entries = try work.generate()
        let subfolders = try fm.contentsOfDirectory(atPath: work.original.path).filter { $0.hasPrefix("sub ") }
        guard subfolders.count == 1, let sub = subfolders.first else { throw BenchmarkError("Missing original fixture") }
        let m1Truth = [".needle.txt", "NEEDLE-é.txt", sub + "/needle.txt"].sorted()
        var samples = Samples(), burst = Samples(), costs = Row(), stale = 0, races = 0
        for original in [false, true] {
            let root = original ? work.original : work.root
            let count = original ? 10_110 : entries
            let build = try await load(root, rebuild: true)
            try verify(index.status.count == count + 1, "Index contains \(index.status.count) including root, expected \(count + 1)")
            let files = try fm.contentsOfDirectory(at: work.directory, includingPropertiesForKeys: [.fileSizeKey])
            let bytes = try files.filter { $0.pathExtension == "idx" }.reduce(0) {
                $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            try verify(bytes > 0, "Missing persisted snapshot")
            print("M5 \(count) entries, build through persistence \(build) ms, \(bytes) encoded index bytes")
            if !original {
                costs["buildMs"] = build
                costs["indexBytes"] = bytes
            }
            unload()
            for trial in 0..<20 {
                let queries: [Query] = original ? [.m1] : (trial.isMultiple(of: 2) ? [.name, .path] : [.path, .name])
                for query in queries {
                    let expected = original ? m1Truth : (truth[query.rawValue] ?? [])
                    let backends = ["fd", "folder", "indexed", "burst-folder", "burst-indexed"]
                    for offset in backends.indices {
                        let route = backends[(trial + offset) % backends.count]
                        let paced = !route.hasPrefix("burst-")
                        let backend = paced ? route : String(route.dropFirst(6))
                        let rows: [Row]
                        if backend == "fd" {
                            let fd = work.fd
                            rows = try await Task.detached {
                                try (0..<2).map { _ in try standalone(fd, query: query, root: root) }
                            }.value
                        } else {
                            let indexed = backend == "indexed"
                            var loadMs: Double?
                            if indexed {
                                loadMs = try await load(root, rebuild: false)
                                let status = index.status
                                try verify(
                                    status.restoredRoots == [root.path] && status.count == count + 1,
                                    "Cold \(query) trial \(trial) restored \(status.restoredRoots), \(status.count) entries, expected \(root.path) with \(count + 1)"
                                )
                            }
                            try verify(index.hasReadySnapshot(for: root) == indexed, "Unexpected index coverage")
                            let probeStale = paced && trial.isMultiple(of: 5)
                            var pair = try await work.pair(
                                query, root: root, indexed: indexed, paced: paced,
                                probeStale: probeStale, expected: expected)
                            if probeStale { races += indexed ? 1 : 2 }
                            stale += pair.stale
                            if let loadMs {
                                pair.rows[0]["loadMs"] = loadMs
                                unload()
                            }
                            rows = pair.rows
                        }
                        for (state, row) in zip(["cold", "warm"], rows) {
                            try verify(row["paths"] as? [String] == expected, "Recall failure \(query) \(backend) \(state) \(row)")
                            let key = "\(query.rawValue)/\(state)"
                            if paced { samples[key, default: [:]][backend, default: []].append(row) }
                            // The same standalone launches control both input patterns.
                            if !paced || backend == "fd" { burst[key, default: [:]][backend, default: []].append(row) }
                        }
                    }
                }
            }
            // Keep the entire timed matrix on the unmodified snapshot.
            if !original {
                _ = try await load(root, rebuild: false)
                let indexed = try await work.cap(indexed: true)
                let folder = try await work.cap(indexed: false)
                let native = try await work.cap(indexed: false, native: true)
                costs["truncationDetected"] = indexed && folder && native
                let refresh = try await work.refresh()
                let rendered = try await work.visibleRename()
                costs["renameRenderedMs"] = rendered
                costs["remountRenderedMs"] = NSNull()
                print(
                    "M5 live rename through FSEvents, SearchRunner and settled bitmap rows \(rendered) ms. Physical scanout and remount-to-rows latency unmeasured."
                )
                costs["refreshMs"] = refresh
                costs["refreshScope"] = "SearchIndex only, excludes SearchRunner and UI"
                print(
                    "M5 indexed, native and fd runners reported truncation at 5000. SearchIndex rename to new hit and old miss \(refresh) ms, excludes SearchRunner and UI"
                )
                unload()
            }
        }
        let final = try resources()
        try verify(final.ri_energy_nj > initial.ri_energy_nj, "Process energy unavailable")
        let energy = final.ri_energy_nj - initial.ri_energy_nj
        print(
            "M5 test process lifetime peak physical footprint \(final.ri_lifetime_max_phys_footprint) bytes, energy \(energy) nJ including generation, excluding children"
        )
        print("M5 \(stale) stale publications in \(races) replacement races across both routes and all workloads")
        var summary = [String]()
        var losses = try compare(samples, series: "paced 80ms", summary: &summary)
        losses += try compare(burst, series: "burst best case", summary: &summary)
        // The coordinator removes the isolated JSON file after verification.
        // Keep the entire measured matrix together in the captured check log.
        print(
            "M5 median/p95 ms per backend in order first, complete, dispatch, engineFirst, engineComplete, visible, settled (fd first and complete only)"
        )
        for row in summary { print(row) }
        if !losses.isEmpty {
            // Keep every failing metric in the coordinator's truncated log,
            // including paced and M1 rows at the start of the matrix.
            for loss in losses { print("M5 OPEN LOSS (median did not beat baseline) \(loss)") }
            print("M5 speed leadership not demonstrated. \(losses.count) open median comparisons failed.")
        }
        let report: Row = [
            "entries": entries, "syntheticEntries": syntheticCount, "fdVersion": fdVersion, "environment": environment,
            "peakBytes": final.ri_lifetime_max_phys_footprint, "energyNJ": energy, "stale": stale, "races": races,
            "expected": truth, "samples": samples, "pacedGapMs": 80, "burstBestCase": burst, "openMedianLosses": losses,
            "summary": summary, "speedLeadershipDemonstrated": losses.isEmpty,
        ]
        try JSONSerialization.data(withJSONObject: report.merging(costs) { _, value in value }, options: [.sortedKeys])
            .write(to: work.output, options: .withoutOverwriting)
        try verify(losses.isEmpty, "M5 speed leadership failed with \(losses.count) open median comparisons")
    }
}
#endif

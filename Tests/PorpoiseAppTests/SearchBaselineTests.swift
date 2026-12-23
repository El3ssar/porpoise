#if PORPOISE_TEST_HOOKS && !DEBUG
import AppKit
import Darwin
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

private typealias Record = [String: Any]

private struct MeasurementError: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

private func check(_ condition: Bool, _ reason: String) throws {
    if !condition { throw MeasurementError(reason) }
}

private struct Origin {
    let start = DispatchTime.now().uptimeNanoseconds
    var ms: Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
}

private struct Resources {
    let footprint, energy: UInt64

    init() throws {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        try check(result == 0 && info.ri_phys_footprint > 0, "Missing process resource counters (errno \(errno))")
        footprint = info.ri_phys_footprint
        energy = info.ri_energy_nj
    }

    func energySince(_ start: Resources) -> Record {
        guard energy > start.energy else {
            return ["unavailable": "proc_pid_rusage v6 ri_energy_nj did not advance (\(start.energy) to \(energy))"]
        }
        return [
            "joules": Double(energy - start.energy) / 1e9,
            "method": "proc_pid_rusage v6 ri_energy_nj delta for the test process from traversal through UI trials, excluding child processes",
        ]
    }
}

@MainActor private func until(_ stage: String, _ ready: () -> Bool) async throws {
    let origin = Origin()
    while !ready() {
        try check(origin.ms < 15_000, "Timeout waiting for " + stage)
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}

private func relative(_ path: String, to root: URL) throws -> String {
    let prefix = root.path + "/"
    try check(path.hasPrefix(prefix), "Path outside fixture")
    return String(path.dropFirst(prefix.count)).precomposedStringWithCanonicalMapping
}

private struct Harness {
    let root, directory, snapshot, output: URL
    let suite, fd: String
    let defaults: UserDefaults
    let trials: Int

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let suite = TestEnvironment.defaultsSuite.value(),
            suite.range(of: #"^app\.porpoise\.m1\.[a-f0-9]{24}$"#, options: .regularExpression) != nil,
            let bridge = TestEnvironment.bridge.value(), bridge.range(of: #"^m1-[a-f0-9]{16}$"#, options: .regularExpression) != nil,
            let index = TestEnvironment.testIndexDirectory.value(), let fixture = env["M1_ROOT"],
            let out = env["M1_OUT"], let file = env["M1_SNAPSHOT"],
            let count = Int(env["M1_TRIALS"] ?? ""), count > 0,
            let defaults = UserDefaults(suiteName: suite), defaults.persistentDomain(forName: suite)?.isEmpty != false
        else { throw MeasurementError("Missing or non-private harness settings") }
        self.suite = suite
        self.defaults = defaults
        trials = count
        root = URL(fileURLWithPath: fixture, isDirectory: true)
        directory = URL(fileURLWithPath: index, isDirectory: true)
        snapshot = URL(fileURLWithPath: file)
        output = URL(fileURLWithPath: out)
        let fm = FileManager.default
        guard let executable = env["PATH"]?.split(separator: ":").map({ String($0) + "/fd" }).first(where: fm.isExecutableFile(atPath:))
        else { throw MeasurementError("Missing PATH fd") }
        fd = executable
        let parent = root.deletingLastPathComponent()
        // Match pathlib.resolve() and SearchIndex's realpath spelling. Foundation's
        // resolvingSymlinksInPath() can drop /private from the temporary directory.
        guard let temporary = FilePath.existing(fm.temporaryDirectory.path),
            parent.path.hasPrefix(temporary + "/"), FilePath.existing(parent.path) == parent.path
        else { throw MeasurementError("Expected disposable workspace") }
        try check(
            root.lastPathComponent == "fixture" && FilePath.existing(root.path) == fixture
                && directory.path == parent.appendingPathComponent("index").path && FilePath.existing(directory.path) == index
                && snapshot.path == directory.appendingPathComponent("snapshot.idx").path
                && output.path == parent.appendingPathComponent("porpoise.json").path && !fm.fileExists(atPath: out),
            "Unexpected harness layout")
        try check(try fm.contentsOfDirectory(atPath: index).isEmpty, "Index directory must start empty")
        let attributes = try fm.attributesOfItem(atPath: index)
        try check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 && Settings.isTesting, "Unsafe index or defaults")
    }

    func configuration(_ folder: URL, content: Bool = false) -> IndexConfiguration {
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [folder.path]
        config.exclusions = []
        config.content = content
        return config
    }

    @MainActor func command(_ arguments: [String]) async throws -> String {
        let task = Process(), pipe = Pipe()
        task.currentDirectoryURL = TestPaths.repo
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = arguments
        task.standardOutput = pipe
        try task.run()
        defer { if task.isRunning { task.terminate() } }
        try await until(arguments[0]) { !task.isRunning }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        guard task.terminationStatus == 0, let line = String(decoding: bytes, as: UTF8.self).split(separator: "\n").first else {
            throw MeasurementError("Failed to collect " + arguments[0])
        }
        return String(line)
    }
}

// Use the same phases as IndexCrawler.crawl so manifest decoding and table construction
// are outside the measured physical walk. Walk.run publishes the whole listing at once.
private func traverse(_ root: URL) throws -> (tree: [String: String], elapsed: Double, construction: Double) {
    let start = Origin()
    var info = stat()
    try check(lstat(root.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR, "Invalid tree root")
    let listing = IndexCrawler.Listing(path: root.path)
    let walk = IndexCrawler.Walk(device: info.st_dev, content: false, cancelled: { false }, skip: { _ in false })
    walk.run(listing)
    let elapsed = start.ms
    try check(walk.unreadable.isEmpty, "Incomplete traversal")
    let build = Origin()
    var table = NameIndex()
    let parent = table.append(name: root.path, directory: true, modified: Double(info.st_mtimespec.tv_sec))
    let size = listing.treeSize()
    table.reserveCapacity(entries: size.entries, foldedBytes: size.foldedBytes, nameBytes: size.nameBytes, namedEntries: size.namedEntries)
    IndexCrawler.add(listing, under: parent, to: &table)
    let construction = build.ms
    var tree: [String: String] = [:]
    for id in 1..<table.count {
        let path = try relative(table.path(id), to: root)
        try check(tree[path] == nil, "Duplicate entry")
        tree[path] = table.isSymlink(id) ? "symlink" : table.isDirectory(id) ? "dir" : "file"
    }
    return (tree, elapsed, construction)
}

@MainActor private extension Harness {
    func scratch(_ folder: URL, _ storage: URL) async throws -> SearchIndex {
        let index = SearchIndex(directory: storage, defaults: defaults)
        index.configure(configuration(folder), rebuild: true)
        try await until("scratch build") { index.hasReadySnapshot(for: folder) }
        _ = index.queuedPaths  // drain persistence on the service's serial queue
        return index
    }

    func cap(_ workspace: URL) async throws -> Record {
        let folder = workspace.appendingPathComponent("cap")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for id in 0...5000 { try Data().write(to: folder.appendingPathComponent("hit-\(id).txt")) }
        let index = try await scratch(folder, workspace.appendingPathComponent("cap-index"))
        defer { index.configure(IndexConfiguration()) }
        guard let limited = index.search("hit-", scope: folder), let full = index.search("hit-", scope: folder, limit: 6000) else {
            throw MeasurementError("Cap probe fell back")
        }
        let total = Set(full.paths), hits = Set(limited.paths)
        try check(total.count == 5001 && hits.count == 5000 && hits.isSubset(of: total) && limited.paths.count == hits.count, "Unexpected cap")
        return ["total": total.count, "returned": hits.count, "truncated": hits.count < total.count]
    }

    func refresh(_ workspace: URL, trial: Int) async throws -> [Record] {
        let folder = workspace.appendingPathComponent("changes-\(trial)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("seed"))
        let index = try await scratch(folder, workspace.appendingPathComponent("index-\(trial)"))
        defer { index.configure(IndexConfiguration()) }
        var rows: [Record] = []
        for state in ["cold", "warm"] {
            let name = "added-\(state)-\(trial).txt"
            let target = folder.appendingPathComponent(name)
            let start = Origin()
            try Data().write(to: target)
            var found: [String] = []
            try await until("FSEvents refresh") {
                found = index.search(name, scope: folder)?.paths ?? []
                return found == [target.path]
            }
            let elapsed = start.ms
            rows.append([
                "tool": "refresh", "backend": "SearchIndex", "query": "addition", "input": "api", "origin": "call",
                "state": state, "trial": trial, "first": elapsed, "complete": elapsed,
                "paths": try found.map { try relative($0, to: folder) },
            ])
        }
        return rows
    }
}

@MainActor private final class DisplayProbe: NSObject {
    var sample: () -> Void = {}
    @objc func tick(_ link: CADisplayLink) { sample() }

    // Render only the view's name cell, never screen contents. Compare with a second
    // drawing omitting that row so backgrounds and departing pictures cannot count.
    static func drewName(_ list: ItemListView, row: Int) -> Bool {
        guard row < list.frames.count, !list.hiddenItems.contains(row) else { return false }
        let target = list.frames[row], shown = list.shownFrame(row)
        let rect = list.nameTextRect(row).offsetBy(dx: shown.minX - target.minX, dy: shown.minY - target.minY)
            .intersection(list.visibleRect).integral
        guard !rect.isEmpty, let normal = list.bitmapImageRepForCachingDisplay(in: rect),
            let omitted = list.bitmapImageRepForCachingDisplay(in: rect)
        else { return false }
        list.cacheDisplay(in: rect, to: normal)
        list.hiddenItems.insert(row)
        defer { list.hiddenItems.remove(row) }
        list.cacheDisplay(in: rect, to: omitted)
        guard let a = normal.bitmapData, let b = omitted.bitmapData, normal.bytesPerRow == omitted.bytesPerRow else { return false }
        let width = normal.pixelsWide * normal.bitsPerPixel / 8
        var changed = 0
        for y in 0..<normal.pixelsHigh {
            let start = y * normal.bytesPerRow
            for i in start..<(start + width) where abs(Int(a[i]) - Int(b[i])) > 5 {
                changed += 1
                if changed > 24 { return true }
            }
        }
        return false
    }
}

// Only the replacement probe interposes on fd. Preserve the actual discovery
// arguments and NUL stream. Keep the old pipe open across stop(), then write
// into the blocked FolderSearch reader after the new process starts.
private struct Replacement {
    let folder: URL
    var earlier: String { folder.appendingPathComponent("earlier").path }
    var later: String { folder.appendingPathComponent("later").path }
    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
    }

    init(directory: URL) throws {
        folder = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let header = """
                #!/bin/sh
                set -eu
                cd "${0%/*}"
                await_file() {
                    count=0
                    while [ ! -f "$1" ]; do
                        [ -d "$PWD" ] && [ "$count" -lt 1500 ] || exit 1
                        count=$((count+1))
                        /bin/sleep 0.01
                    done
                }

                """
            let scripts = [
                earlier: """
                fd "$@" > batch
                trap '' TERM
                : > ready
                await_file started
                /bin/cat batch
                : > delivered
                """,
                later: """
                : > started
                await_file drained
                exec fd "$@"
                """,
            ]
            for (path, body) in scripts {
                try (header + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func heldPaths(root: URL) throws -> [String] {
        let bytes = try Data(contentsOf: folder.appendingPathComponent("batch"))
        let spec = try SearchSpec("noise", contents: false)
        return try [UInt8](bytes).split(separator: 0).compactMap {
            let path = String(decoding: $0, as: UTF8.self)
            guard spec.nameMatches((path as NSString).lastPathComponent) else { return nil }
            return try relative(path, to: root)
        }
    }
}

@MainActor private final class Publication {
    var runner: SearchRunner?
    var origin = Origin()
    var dispatch: Double?
    var first, complete, renderFirst, renderComplete: Double?
    var beforeFirst: UInt64 = 0
    var beforeFinal: UInt64 = 0
    var staleVisible = false

    func inspectReplacement(_ pane: ViewContainer) {
        if pane.model.searchMatches?.text == "noise"
            || pane.statusBar.displayText.hasPrefix(FileFormat.itemCount(1) + " found.")
            || (pane.model.isSearching && pane.model.rows.contains { $0.item.name == "noise.txt" })
        {
            staleVisible = true
        }
    }

    // SearchRunner.update is immutable. ViewContainer synchronously sets progress
    // after queuing the sort in each accepted callback. StatusBarView.update writes
    // toolTip on every such assignment, including when the displayed text is unchanged.
    func callback(_ pane: ViewContainer) {
        guard dispatch != nil, complete == nil else { return }
        let time = origin.ms
        let progress = pane.statusBar.progress
        guard progress == 0.5 || progress == nil else { return }
        if first == nil {
            first = time
            beforeFirst = pane.model.rowsRevision
        }
        if progress == nil {
            complete = time
            beforeFinal = pane.model.rowsRevision
        }
    }

    func draw(_ pane: ViewContainer, query: String) {
        let model = pane.model
        guard first != nil, model.rowsRevision > beforeFirst, model.searchMatches?.text == query,
            !model.rows.isEmpty, renderComplete == nil
        else { return }
        let sorted = complete != nil && model.rowsRevision > beforeFinal && model.rows.count == model.searchResults?.count
        if renderFirst != nil && (!sorted || pane.list.transition != nil) { return }
        pane.layoutSubtreeIfNeeded()
        let final = sorted && pane.list.transition == nil
        for i in model.rows.indices {
            if DisplayProbe.drewName(pane.list, row: i) {
                if renderFirst == nil { renderFirst = origin.ms }
                if !final { return }
            } else if final {
                return
            }
        }
        if final { renderComplete = origin.ms }
    }
}

@MainActor private extension Harness {
    // Deliver key events directly to the AppKit field editor. No key window,
    // event posting, application activation or system-wide input is needed.
    func enter(_ query: String, submit: Bool, pane: ViewContainer, publication: Publication) throws {
        let field = pane.searchBar.field
        field.selectText(nil)
        guard let editor = field.currentEditor() as? NSTextView, let window = field.window else {
            throw MeasurementError("Missing search field editor")
        }
        editor.selectAll(nil)
        let keys: [Character: UInt16] = [
            "n": 45, "e": 14, "d": 2, "l": 37, "q": 12, "u": 32, "a": 0,
            "r": 15, "t": 17, "z": 6, "o": 31, "i": 34, "s": 1, "\r": 36,
        ]
        let sequence = query + (submit ? "\r" : "")
        for (i, character) in sequence.enumerated() {
            guard let code = keys[character],
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code)
            else { throw MeasurementError("Cannot create field event") }
            if i == sequence.count - 1 { publication.origin = Origin() }
            editor.interpretKeyEvents([event])
        }
        try check(field.stringValue == query && (!submit || publication.dispatch != nil), "Field submission failed")
    }

    func measure(_ pane: ViewContainer, tool: String, query: String, mode: String, state: String, trial: Int) async throws -> Record {
        let indexed = tool == "indexed"
        try check(SearchIndex.shared.hasReadySnapshot(for: root) == indexed, "Wrong debounce coverage")
        let current = Publication()
        let old = Publication()
        let replacement = tool == "replace" ? try Replacement(directory: directory) : nil
        defer { if let replacement { try? FileManager.default.removeItem(at: replacement.folder) } }
        var active = replacement == nil ? current : old
        pane.configureSearchForTesting = { runner in
            runner.index = SearchIndex.shared
            runner.usesIndex = indexed
            runner.usesSpotlight = false
            if let replacement {
                runner.folderTools = .init(fd: active === old ? replacement.earlier : replacement.later)
            } else {
                runner.folderTools = .init(fd: fd)
            }
            active.runner = runner
            active.dispatch = active.origin.ms
        }
        let observation = pane.statusBar.observe(\.toolTip, options: [.new]) { [weak pane] _, _ in
            MainActor.assumeIsolated {
                if let pane {
                    current.callback(pane)
                    if replacement != nil { current.inspectReplacement(pane) }
                }
            }
        }
        defer {
            observation.invalidate()
            pane.configureSearchForTesting = nil
        }
        var stale: [String] = []
        var drainedMs: Double?
        weak var reader: FolderSearch?
        if let replacement {
            try enter("noise", submit: true, pane: pane, publication: old)
            guard let abandoned = old.runner else { throw MeasurementError("Missing earlier runner") }
            reader = Mirror(reflecting: abandoned).descendant("folderSearch") as? FolderSearch
            try await until("held fd batch") { replacement.exists("ready") }
            stale = try replacement.heldPaths(root: root)
            try check(
                stale == ["noise.txt"] && reader != nil && pane.statusBar.progress == 0.1
                    && !replacement.exists("delivered"), "Earlier search was not pending")
            active = current
        }
        guard let screen = NSScreen.main else { throw MeasurementError("Missing display") }
        let probe = DisplayProbe()
        probe.sample = {
            if replacement != nil { current.inspectReplacement(pane) }
            current.draw(pane, query: query)
        }
        let link = screen.displayLink(target: probe, selector: #selector(DisplayProbe.tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        try enter(query, submit: mode == "return", pane: pane, publication: current)
        if let replacement {
            // FolderSearch.read and its main-queue finish closure both retain
            // the reader. Its release proves the cancelled pipe was drained.
            try await until("late fd delivery and reader completion") {
                current.dispatch != nil && reader == nil && replacement.exists("delivered")
            }
            drainedMs = current.origin.ms
            guard let abandoned = old.runner else { throw MeasurementError("Missing stopped runner") }
            try check(
                Mirror(reflecting: abandoned).descendant("stopped") as? Bool == true
                    && !current.staleVisible && current.first == nil && pane.statusBar.progress == 0.1,
                "Late batch published before replacement results")
            try Data().write(to: replacement.folder.appendingPathComponent("drained"))
        }
        try await until("\(tool) \(query) \(mode) rendered results") { current.renderComplete != nil }
        guard let runner = current.runner, let dispatch = current.dispatch, let first = current.first,
            let complete = current.complete, let renderFirst = current.renderFirst, let renderComplete = current.renderComplete,
            let usedIndex = Mirror(reflecting: runner).descendant("usedIndex") as? Bool
        else {
            throw MeasurementError("Incomplete runner observations")
        }
        try check(usedIndex == indexed && runner.snippetsMarkContentMatches && runner.queryError == nil, "Unexpected search fallback")
        let paths = try pane.model.rows.map { try relative($0.item.url.path, to: root) }.sorted()
        let results = try (pane.model.searchResults ?? []).map { try relative($0.url.path, to: root) }.sorted()
        try check(paths == results && pane.model.searchMatches?.contents == (query == "quartz"), "Hidden or missing results")
        if replacement != nil {
            current.inspectReplacement(pane)
            try check(
                !current.staleVisible && pane.model.searchMatches?.text == query && pane.statusBar.progress == nil
                    && pane.statusBar.displayText.hasPrefix(FileFormat.itemCount(paths.count) + " found."),
                "Late query changed the rows or status")
        }
        var row: Record = [
            "tool": tool, "query": query, "state": state, "trial": trial, "input": mode,
            "backend": usedIndex ? "SearchIndex" : "FolderSearch", "origin": mode == "type" ? "keystroke" : "submit",
            "dispatch": dispatch, "first": first, "complete": complete, "renderFirst": renderFirst,
            "renderComplete": renderComplete, "paths": paths,
        ]
        if let drainedMs {
            try check(dispatch <= drainedMs && drainedMs <= first, "Invalid replacement order")
            row["rejectedPaths"] = stale
            row["lateBatchDrainedMs"] = drainedMs
        }
        return row
    }

    func pair(tool: String, query: String, mode: String, trial: Int) async throws -> [Record] {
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
        try await until("fixture listing") { !pane.model.isLoading }
        pane.model.props.showHidden = true
        pane.showSearch()
        pane.searchBar.contents = query == "quartz"
        pane.layoutSubtreeIfNeeded()
        var rows: [Record] = []
        for state in ["cold", "warm"] {
            let before = try Resources()
            var row = try await measure(pane, tool: tool, query: query, mode: mode, state: state, trial: trial)
            row["footprintBytes"] = [before.footprint, try Resources().footprint]
            rows.append(row)
        }
        return rows
    }
}

@MainActor struct SearchBaselineTests {
    private struct Manifest: Decodable {
        struct Root: Decodable { let path, base: String }
        let roots: [Root]
        let updated: Date
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["M1_ROOT"] != nil))
    func applicationSearch() async throws {
        let harness = try Harness()
        let fm = FileManager.default
        let support = Settings.supportFolder.deletingLastPathComponent()
        let ownsSupport =
            support.lastPathComponent == "porpoise-test-" + harness.suite.replacingOccurrences(of: ".", with: "-")
            && !fm.fileExists(atPath: support.path)
        let scratch = harness.directory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suite)
            try? fm.removeItem(at: scratch)
            if ownsSupport { try? fm.removeItem(at: support) }
        }
        let revision = try await harness.command(["git", "rev-parse", "HEAD:Sources"])
        var versions: [String: String] = [:]
        for tool in ["fd", "rg", "dfdu"] { versions[tool] = try await harness.command([tool, "--version"]) }
        _ = NSApplication.shared
        let index = SearchIndex.shared
        try check(index.configuration.roots.isEmpty && !index.configuration.enabled, "Index already configured")
        defer {
            index.configure(IndexConfiguration())
            _ = index.queuedPaths
        }
        var rows: [Record] = []
        let initial = try Resources()
        var tree: [String: String] = [:]
        for trial in 0..<harness.trials {
            for state in ["cold", "warm"] {
                let observation = try traverse(harness.root)
                if tree.isEmpty { tree = observation.tree }
                try check(tree == observation.tree, "Fixture changed")
                rows.append([
                    "tool": "crawl", "backend": "IndexCrawler", "input": "api", "query": "tree", "origin": "call",
                    "trial": trial, "state": state, "entries": observation.tree.count,
                    "first": observation.elapsed, "complete": observation.elapsed, "constructionMs": observation.construction,
                ])
            }
            rows += try await harness.refresh(scratch, trial: trial)
        }
        let cap = try await harness.cap(scratch)
        let config = harness.configuration(harness.root, content: true)
        let beforeBuild = try Resources()
        let start = Origin()
        index.configure(config, rebuild: true)
        try await until("content index build") { index.hasReadySnapshot(for: harness.root) }
        _ = index.queuedPaths
        let buildMs = start.ms
        let afterBuild = try Resources()
        let manifestURL = harness.directory.appendingPathComponent("manifest.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.roots.count == 1, let root = manifest.roots.first, root.path == harness.root.path,
            !root.base.contains("/"), root.base.hasSuffix(".idx"), index.status.count == tree.count + 1
        else { throw MeasurementError("Incomplete fixture snapshot") }
        let base = harness.directory.appendingPathComponent(root.base)
        // A later save sweeps unreferenced .idx files in the service directory.
        // Preserve the original build in scratch until the shared watcher stops.
        let captured = scratch.appendingPathComponent("built.idx")
        try fm.copyItem(at: base, to: captured)
        let bytes = try captured.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let bytes, bytes > 0 else { throw MeasurementError("Empty index") }
        var loads: [Double] = []
        var loadFootprints: [[UInt64]] = []
        for trial in 0..<harness.trials {
            let queries = trial.isMultiple(of: 2) ? ["needle", "quartz"] : ["quartz", "needle"]
            let tools = trial.isMultiple(of: 2) ? ["indexed", "folder"] : ["folder", "indexed"]
            for tool in tools {
                if tool == "folder" { index.configure(IndexConfiguration()) }
                for query in queries {
                    let modes = trial.isMultiple(of: 2) ? ["type", "return"] : ["return", "type"]
                    for mode in modes {
                        if tool == "indexed" {
                            // Sample from an unloaded baseline even for consecutive indexed pairs.
                            index.configure(IndexConfiguration())
                            _ = index.queuedPaths
                            let beforeLoad = try Resources()
                            let load = Origin()
                            index.configure(config)
                            try await until("fixture snapshot load") { index.hasReadySnapshot(for: harness.root) }
                            _ = index.queuedPaths
                            loads.append(load.ms)
                            loadFootprints.append([beforeLoad.footprint, try Resources().footprint])
                            try check(
                                index.status.updated == manifest.updated && index.configuration.roots == [harness.root.path],
                                "Index rebuilt instead of loading the saved fixture")
                        }
                        rows += try await harness.pair(tool: tool, query: query, mode: mode, trial: trial)
                    }
                }
            }
            if tools.last == "indexed" { index.configure(IndexConfiguration()) }
            rows += try await harness.pair(tool: "replace", query: "needle", mode: "type", trial: trial)
        }
        let final = try Resources()
        // Drain the disabled index before export.
        _ = index.queuedPaths
        try fm.moveItem(at: captured, to: harness.snapshot)
        var usage = rusage()
        try check(getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0, "Missing peak RSS")
        let costs: Record = [
            "buildMs": buildMs, "loadMs": loads.sorted()[(loads.count - 1) / 2], "loadsMs": loads,
            "indexBytes": bytes, "peakBytes": usage.ru_maxrss,
            "buildFootprintBytes": [beforeBuild.footprint, afterBuild.footprint], "loadFootprintBytes": loadFootprints,
            "memoryMethod":
                "Darwin getrusage RUSAGE_SELF peak RSS across the whole test. Footprints are proc_pid_rusage v6 ri_phys_footprint before and after build, each load in loadsMs order and each UI search. Process totals exclude fd children.",
            "energy": final.energySince(initial),
            "buildMethod": "SearchIndex content build through persistence. Median load includes watcher setup and readiness polling.",
        ]
        let report: Record = [
            "revision": revision, "versions": versions, "tree": tree, "rows": rows, "costs": costs, "cap": cap,
            "refreshFound": rows.filter { $0["tool"] as? String == "refresh" && ($0["paths"] as? [String])?.count == 1 }.count == 2 * harness.trials,
            "staleRejected": rows.filter { ($0["rejectedPaths"] as? [String]) == ["noise.txt"] }.count == 2 * harness.trials,
            "capScope": "SearchIndex.search only. Folder and UI truncation are untested.",
            "replacement":
                "Real fd output held across cancellation. Replacement engine time includes shell startup and waiting for the old reader to drain.",
            "timing":
                "Monotonic ms. Dispatch at runner configuration exit. Callbacks observed at synchronous progress writes after sort dispatch. AppKit display-link name bitmap proxy excludes physical scanout. Main-thread KVO, layout and paired cell renders after model changes can delay callbacks and draws.",
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: harness.output, options: .atomic)
        print("M1-completed")
    }
}
#endif

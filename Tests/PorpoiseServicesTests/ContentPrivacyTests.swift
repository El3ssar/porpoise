import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@MainActor @Suite(.serialized) struct ContentPrivacyTests {
    private func candidates(_ index: SearchIndex, _ root: URL) -> Set<String> {
        index.contentPlan(
            scope: FilePath.canonical(root.path), query: "harbor", pattern: false,
            useIndex: true, cancelled: { false }
        ).candidates
    }

    @Test func legacyOptInDoesNotGrowWithLaterSelectionsOrPermissions() async throws {
        let s = try Scratch()
        let disk = try s.folder("disk")
        let folder = try s.folder("disk/chosen")
        let hit = try s.file("disk/chosen/file", "harbor")
        let other = try s.folder("disk/other")
        try s.file("disk/other/file", "harbor")
        let grant = try s.folder("disk/grant")
        try s.file("disk/grant/file", "harbor")
        let defaults = MemoryDefaults()
        let legacy: [String: Any] = ["enabled": true, "roots": [folder.path], "content": true, "exclusions": []]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "searchIndex.configuration")
        let index = SearchIndex(directory: s.path("store"), defaults: defaults)
        index.discoverVolumes = { [LocalVolume(path: disk.path, id: "fixture")] }
        defer { index.configure(IndexConfiguration()) }
        var config = index.configuration
        #expect(config.contentRoots == [folder.path])
        config.automaticLocalVolumes = true
        config.addFolders([other], to: \.roots)
        index.configure(config)
        try await index.waitUntilReady()
        let allowed = await withCheckedContinuation { continuation in
            index.allowIndexing(grant) { continuation.resume(returning: $0) }
        }
        try #require(allowed)
        try await index.waitUntilReady()
        #expect(index.configuration.contentRoots == [folder.path])
        #expect(candidates(index, disk) == [FilePath.canonical(hit.path)])
        #expect(index.search("harbor", scope: other, contents: true) == nil)
        #expect(index.search("harbor", scope: grant, contents: true) == nil)
        index.discoverVolumes = { [] }
        index.mountsChanged()
        try #require(await eventually { !index.status.building })
        #expect(candidates(index, disk).isEmpty)
        #expect(index.configuration.contentRoots == [folder.path])
    }

    @Test func nestedOptInExclusionsAndRemovalSurviveRestart() async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        let chosen = try s.folder("root/chosen")
        let hit = try s.file("root/chosen/hit", "harbor")
        try s.file("root/chosen/private/hidden", "harbor")
        try s.file("root/other", "harbor")
        let placeholder = try s.file("root/chosen/placeholder", "harbor")
        try s.symlink("root/chosen/link", to: hit.path)
        let defaults = MemoryDefaults()
        let index = SearchIndex(directory: s.path("store"), defaults: defaults)
        index.fixturePlaceholders = [FilePath.canonical(placeholder.path)]
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [root.path]
        config.exclusions = [s.path("root/chosen/private").path]
        index.configure(config)
        try await index.waitUntilReady()
        #expect(candidates(index, root).isEmpty)
        config.contentRoots = [chosen.path]
        index.configure(config)
        try await index.waitUntilReady()
        #expect(candidates(index, root) == [FilePath.canonical(hit.path)])
        try #require(await eventually { index.queuedPaths == 0 && s.listing("store").contains("manifest.json") })
        let old = Set(s.listing("store").filter { $0.hasSuffix(".idx") })
        try #require(!old.isEmpty)
        config.removeFolder(at: 0, from: \.contentRoots)
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        try #require(await eventually { old.isDisjoint(with: s.listing("store")) && s.listing("store").contains("manifest.json") })
        let restored = SearchIndex(directory: s.path("store"), defaults: defaults)
        restored.start()
        defer { restored.configure(IndexConfiguration()) }
        try await restored.waitUntilReady()
        #expect(restored.configuration.contentRoots.isEmpty)
        #expect(candidates(restored, root).isEmpty)
        #expect(restored.search("hit", scope: root)?.paths.count == 1)
    }

    @Test(arguments: [false, true])
    func bodySearchUnionsCurrentCandidatesDocumentsAndUncoveredFiles(indexed: Bool) async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        try s.file("root/harbor.txt", "name only")
        try s.file("root/nested/current", "before Harbor 7462 after")
        try s.file("root/nested/stale", "Harbor 7462")
        try s.file("root/nested/new", "before 0000")
        try s.file("root/nested/negative", "absent")
        try s.file("root/nested/private/secret", "Harbor 7462")
        try s.file("root/nested/document.rtf", #"{\rtf1\ansi Harbor \b 7462\b0\par}"#)
        try s.file("root/direct", "Harbor 7462")
        try s.file("root/nested/large.log", String(repeating: String(repeating: "a", count: 60000) + "\n", count: 100) + "Harbor 7462")
        try s.file("root/binary", "Harbor 7462\0")
        let denied = try s.file("root/locked", "Harbor 7462")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: denied.path) }
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        index.updateDelay = 30
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [s.path("root/nested").path]
        config.exclusions = [s.path("root/nested/private").path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        try s.file("root/nested/stale", "gone")
        try s.file("root/nested/new", "Harbor 7462")
        for pattern in [false, true] {
            var names: [String]?
            let runner = SearchRunner(body: pattern ? "Harbo[r] [0-9]{4}" : "harbor", scope: root, pattern: pattern) { items, done in
                if done { names = items.map(\.name).sorted() }
            }
            runner.usesIndex = indexed
            runner.index = index
            runner.folderTools = nil
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { names != nil })
            #expect(names == ["current", "direct", "document.rtf", "large.log", "new"])
            #expect(runner.usedIndex == indexed)
            #expect(runner.scannedDirectly)
            #expect(runner.checkedFiles == (indexed ? 9 : 10))
            #expect(runner.snippets.values.allSatisfy { $0.contains("Harbor 7462") })
            #expect(runner.skippedReasons.values.reduce(0, +) == 2)
            #expect(runner.contentStatus.contains("Binary") && runner.contentStatus.contains("Cannot open"))
        }
    }

    @Test(arguments: [false, true])
    func restoredPostingsAvoidReadingNegatives(pattern: Bool) async throws {
        let s = try Scratch()
        let root = try s.folder("chosen")
        try s.file("chosen/hit", "harbor")
        for i in 0..<24 { try s.file("chosen/miss-\(i)", "absent") }
        let defaults = MemoryDefaults()
        let index = SearchIndex(directory: s.path("store"), defaults: defaults)
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [root.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        try #require(await eventually { index.queuedPaths == 0 && s.listing("store").contains("manifest.json") })
        #expect(index.configuration.roots.isEmpty)
        #expect(!index.hasReadySnapshot(for: root))
        #expect(index.search("hit", scope: root) == nil)
        let restored = SearchIndex(directory: s.path("store"), defaults: defaults)
        restored.start()
        defer { restored.configure(IndexConfiguration()) }
        try await restored.waitUntilReady()
        #if PORPOISE_TEST_HOOKS
        #expect(restored.status.restoredRoots.contains(FilePath.canonical(root.path)))
        #endif
        for enabled in [true, false] {
            var names: [String]?
            let runner = SearchRunner(body: pattern ? "harbo[r]" : "harbor", scope: root, pattern: pattern) { items, done in
                if done { names = items.map(\.name) }
            }
            runner.usesIndex = enabled
            runner.index = restored
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { names != nil })
            #expect(names == ["hit"])
            #expect(runner.checkedFiles == (enabled ? 1 : 25))
            #expect(runner.usedIndex == enabled)
            #expect(runner.scannedDirectly == !enabled)
            #expect(runner.contentStatus == (enabled ? "Indexed" : "Direct"))
        }
    }

    @Test func everywhereMergesEditsWithoutRestartingTheHomeWalk() async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let home = try s.folder("home")
        let chosen = try s.folder("home/chosen")
        try s.file("home/chosen/kept", "harbor")
        let mounted = try s.folder("home/chosen/disk")
        try s.file("home/chosen/disk/unrelated", "harbor")
        try s.file("home/live", "absent")
        try s.file("home/Library/Mobile Documents/downloaded.txt", "harbor")
        try s.file("home/Library/CloudStorage/provider/local.txt", "harbor")
        try s.file("home/Library/CloudStorage/provider/.offline.icloud", "harbor")
        try s.file("home/Library/Application Support/private.txt", "harbor")
        try s.file("home/Library/Logs/session.log", "harbor")
        try s.file("home/.build/product", "harbor")
        try s.file("home/.Trash/discarded", "harbor")
        try s.file("home/project/node_modules/generated", "harbor")
        try s.file("home/project/.git/objects/pack", "harbor")
        try s.file("home/private/noise", "harbor")
        let outside = try s.folder("outside")
        try s.file("outside/noise", "harbor")
        try s.symlink("home/link", to: outside.path)
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        index.fixtureHome = home.path
        index.discoverVolumes = { [LocalVolume(path: mounted.path, id: "nested")] }
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [chosen.path]
        config.exclusions = [s.path("home/private").path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        var names = [String]()
        var invalidations = 0
        let runner = SearchRunner(body: "harbor", scope: home, pattern: false, everywhere: true) { items, done in
            if done { names = items.map(\.name).sorted() }
        }
        runner.index = index
        runner.onResultsInvalidated = { invalidations += 1 }
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { names == ["downloaded.txt", "kept", "local.txt"] })
        #expect(runner.checkedFiles == 4)
        #expect(runner.skippedReasons["Cloud placeholder"] == 1)
        #expect(runner.skippedReasons["Symbolic link"] == 1)
        #expect(runner.skippedReasons["Other or unavailable volume"] == 1)
        for i in 0..<12 {
            try s.file("home/Library/Logs/session.log", "harbor \(i)")
            try s.file("home/.build/product", "harbor \(i)")
            try s.file("home/private/noise", "harbor \(i)")
            try s.file("home/live", "harbor \(i)")
        }
        try #require(await eventually { names == ["downloaded.txt", "kept", "live", "local.txt"] })
        #expect(invalidations == 0)
        #expect(runner.checkedFiles == 5)
        try s.file("home/Library/Mobile Documents/downloaded.txt", "gone")
        try #require(await eventually { names == ["kept", "live", "local.txt"] })
        #expect(invalidations == 0)
    }

    @Test func everywhereFiltersCloudEventsUsingTheSameLibraryRules() throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let home = try s.folder("home")
        let cache = try s.file("home/Library/Caches/noise")
        let trash = try s.file("home/.Trash/discard")
        let cloud = try s.file("home/Library/Mobile Documents/live")
        let ordinary = try s.file("home/ordinary")
        let plan = ContentSearch.Plan(configuration: IndexConfiguration(), storage: s.path("store").path, placeholders: [])
        let filter = ContentSearch.Filter(root: FilePath.canonical(home.path), plan: plan, everywhere: true)
        #expect(!filter.acceptsEvent(FilePath.canonical(cache.path)))
        #expect(!filter.acceptsEvent(FilePath.canonical(trash.path)))
        #expect(filter.acceptsEvent(FilePath.canonical(cloud.path)))
        #expect(filter.acceptsEvent(FilePath.canonical(ordinary.path)))
    }

    @Test func everywhereStopsAtByteLimitBeforeDescending() async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let home = try s.folder("home")
        try s.file("home/large", size: Int(ContentSearch.ReadBudget().bytes))
        for i in 0..<32 { try s.file("home/deeper/item-\(i)", "harbor") }
        let plan = ContentSearch.Plan(configuration: IndexConfiguration(), storage: s.path("store").path, placeholders: [])
        let result = await Task.detached {
            var final: ContentSearch.Batch?
            ContentSearch.run(
                scope: home, plan: plan, everywhere: true, query: "harbor", pattern: false,
                limit: 100, cancelled: { false }
            ) { batch, done in
                if done { final = batch }
            }
            return final
        }.value
        let batch = try #require(result)
        #expect(batch.budgetLimited)
        #expect(batch.checked == 1)
        #expect(batch.visited <= 4)  // two children plus dot entries
        #expect(batch.items.isEmpty)
    }

    @Test func everywherePostingMissesDoNotSpendDirectEntries() async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let home = try s.folder("home")
        // More identical names and sizes than a single lookup chain can
        // examine. Each file has its own stamp and a negative posting.
        for i in 0..<300 { try s.file("home/project-\(i)/README.txt", "ordinary") }
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [home.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        let plan = index.contentPlan(
            scope: FilePath.canonical(home.path), query: "harbor", pattern: false,
            useIndex: true, cancelled: { false })
        try #require(!plan.tables.isEmpty && plan.candidates.isEmpty)
        var result: ContentSearch.Batch?
        ContentSearch.run(
            scope: home, plan: plan, everywhere: true, query: "harbor", pattern: false,
            limit: 100, entryLimit: 16, cancelled: { false }
        ) { batch, done in
            if done { result = batch }
        }
        let batch = try #require(result)
        #expect(batch.indexed)
        #expect(!batch.budgetLimited)
        #expect(batch.visited >= 600)
        #expect(batch.checked == 0)
    }

    @Test func everywhereReachesIndexedMatchBeyondDirectEntryLimit() async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let home = try s.folder("home")
        let chosen = try s.folder("home/projects/chosen")
        let hit = try s.file("home/projects/chosen/deep/hit.txt", "harbor")
        // Breadth-first traversal must finish the wide level before it
        // reaches the selected subtree, regardless of readdir ordering.
        let oversized = try s.file("home/large", size: Int(ContentSearch.ReadBudget().bytes) + 1)
        for i in 0..<16_500 {
            try FileManager.default.linkItem(at: oversized, to: s.path("home/entry-\(i)"))
        }
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [chosen.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        #expect(candidates(index, home) == [FilePath.canonical(hit.path)])
        var results: [URL]?
        let runner = SearchRunner(body: "harbor", scope: home, pattern: false, everywhere: true) { items, done in
            if done { results = items.map(\.url) }
        }
        runner.index = index
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { results != nil })
        #expect(results?.map(\.path) == [FilePath.canonical(hit.path)])
        #expect(runner.usedIndex && runner.checkedFiles == 1)
        #expect(runner.visitedEntries > 16_384)
        #expect(runner.isTruncated)  // oversized direct files were skipped
    }

    @Test func everywhereLimitsReadsAndReportsPartialResults() async throws {
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let home = try s.folder("home")
        try s.file("home/large", size: 128 * 1024 * 1024 + 1)
        try s.file("home/hit", "harbor")
        var names: [String]?
        let runner = SearchRunner(body: "harbor", scope: home, pattern: false, everywhere: true) { items, done in
            if done { names = items.map(\.name) }
        }
        runner.index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { names != nil })
        #expect(names == ["hit"])
        #expect(runner.skippedReasons.isEmpty)
        #expect(runner.checkedFiles == 1)
        #expect(runner.isTruncated)
        #expect(runner.contentStatus.contains("Everywhere read limit"))
    }

    @Test func removableContentGrantDoesNotAuthorizeFilenames() async throws {
        final class FixtureEvents: IndexEventWatching { let available = true }
        let s = try Scratch()
        defer { withExtendedLifetime(s) {} }
        let disk = try s.folder("disk")
        let folder = try s.folder("disk/chosen")
        let hit = try s.file("disk/chosen/hit", "harbor")
        try s.file("disk/outside", "harbor")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        index.makeEvents = { _, _, _, _ in FixtureEvents() }
        index.fixtureFullDiskAccess = false
        index.discoverVolumes = { [LocalVolume(path: disk.path, id: "external", removable: true)] }
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [folder.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        #expect(candidates(index, disk).isEmpty)
        config.automaticLocalVolumes = true
        index.configure(config)
        let allowed = await withCheckedContinuation { continuation in
            index.allowContentIndexing(folder) { continuation.resume(returning: $0) }
        }
        try #require(allowed)
        try await index.waitUntilReady()
        #expect(index.configuration.roots.isEmpty)
        #expect(index.configuration.allowedFolders.isEmpty)
        #expect(candidates(index, disk) == [FilePath.canonical(hit.path)])
        #expect(index.search("hit", scope: folder) == nil)
        #expect(index.search("outside", scope: disk) == nil)
        var saved = try JSONDecoder().decode(IndexConfiguration.self, from: JSONEncoder().encode(index.configuration))
        #expect(saved.grants.count == 1)
        #expect(saved.contentRoots == [FilePath.canonical(folder.path)])
        saved.removeFolder(at: 0, from: \.contentRoots)
        #expect(saved.grants.isEmpty)
    }

    @Test func truncatedSearchIgnoresUnrelatedBurstsAndRechecksTheOmittedHit() async throws {
        let s = try Scratch()
        let home = try s.folder("home")
        try s.file("home/first", "harbor")
        try s.file("home/second", "harbor")
        var deliveries = 0
        var shown: String?
        let runner = SearchRunner(body: "harbor", scope: home, pattern: false, everywhere: true) { items, done in
            if done { deliveries += 1; shown = items.first?.name }
        }
        runner.index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        runner.usesIndex = false
        runner.resultLimit = 1
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { deliveries == 1 && runner.isTruncated })
        let visible = try #require(shown)
        let root = ContentScanner.physicalPath(home.path)
        runner.enqueueBodyChanges(Set((0..<2048).map { root + "/unrelated-\($0)" }))
        runner.enqueueBodyChanges([root])  // A root loss with both versions still current.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(deliveries == 1)
        try s.file("home/" + visible, "harbor updated")
        try #require(await eventually { runner.snippets.values.first == "harbor updated" })
        #expect(shown == visible && runner.isTruncated)
        #expect(runner.checkedFiles == 4)  // Initial pair, then edited hit and spare.
        let omitted = visible == "first" ? "second" : "first"
        try s.file("home/" + omitted, "gone")
        try #require(await eventually { deliveries >= 3 && !runner.isTruncated })
        #expect(shown == visible)
    }

    @Test func globalMountRecheckWaitsWithoutReportingSkippedFiles() async throws {
        let s = try Scratch()
        let folder = try s.folder("disk")
        try s.file("disk/hit", "harbor")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        let volume = LocalVolume(path: folder.path, id: "original")
        index.discoverVolumes = { [volume] }
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [folder.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        index.discoverVolumes = {
            _ = gate.wait(timeout: .now() + 10)
            return [volume]
        }
        index.mountsChanged()
        let plan = index.contentPlan(scope: folder.path, query: "harbor", pattern: false, useIndex: true, cancelled: { false })
        #expect(plan.pending && plan.unavailable.isEmpty)
        var results = [[String]]()
        let runner = SearchRunner(body: "harbor", scope: folder, pattern: false) { items, done in
            if done { results.append(items.map(\.name)) }
        }
        runner.index = index
        runner.start()
        defer { runner.stop() }
        gate.signal()
        try #require(await eventually { results.last == ["hit"] })
        #expect(results == [["hit"]] && runner.skippedReasons.isEmpty)
    }

    @Test func explicitScopesSearchGeneratedAndExcludedFolders() async throws {
        let s = try Scratch()
        let root = try s.folder("project")
        let modules = try s.folder("project/node_modules")
        let logs = try s.folder("project/Library/Logs")
        try s.file("project/node_modules/dependency", "harbor")
        try s.file("project/DerivedData/artifact", "harbor")
        try s.file("project/.git/objects/object", "harbor")
        try s.file("project/Library/Logs/session.log", "harbor")
        try s.file("project/Bundle.app/internal", "harbor")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        var config = IndexConfiguration()
        config.exclusions = [logs.path]
        index.configure(config)
        for (scope, expected) in [(root, ["artifact", "dependency", "object"]), (modules, ["dependency"]), (logs, ["session.log"])] {
            var names: [String]?
            let runner = SearchRunner(body: "harbor", scope: scope, pattern: false) { items, done in
                if done { names = items.map(\.name).sorted() }
            }
            runner.index = index
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { names != nil })
            #expect(names == expected)
            if scope == root { #expect(runner.skippedReasons["Package"] == 1) }
        }
    }

    @Test func protectedContentFolderPreservesAutomaticFilenameSupplement() async throws {
        let s = try Scratch()
        let home = URL(fileURLWithPath: FilePath.canonical(try s.folder("home").path), isDirectory: true)
        let documents = try s.folder("home/Documents")
        try s.file("home/hit-indexed", "harbor")
        let body = try s.file("home/Documents/hit-protected", "harbor")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        index.fixtureHome = home.path
        index.fixtureFullDiskAccess = false
        index.discoverVolumes = { [LocalVolume(path: home.path, id: "home")] }
        var config = IndexConfiguration()
        config.enabled = true
        config.automaticLocalVolumes = true
        config.contentRoots = [documents.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        #expect(candidates(index, home) == [FilePath.canonical(body.path)])
        let coverage = index.contentCoverage(home)
        #expect(coverage.available == [FilePath.canonical(documents.path)])
        index.mountsChanged(paths: [s.path("elsewhere").path])
        try #require(await eventually { !index.status.building })
        #expect(index.contentCoverage(home) == coverage)
        let spec = try SearchSpec("hit")
        let plan = try #require(index.searchSnapshot(spec, scope: home, limit: 50, cancelled: { false }, allowSupplement: true))
        let supplement = try #require(plan.supplement)
        #expect(supplement.folders == [FilePath.canonical(documents.path)])
        #expect(supplement.configuration.policy?.isManual(FilePath.canonical(documents.path)) == false)
        var names: [String]?
        let runner = SearchRunner(text: "hit", scope: home, contents: false) { items, done in
            if done { names = items.map(\.name).sorted() }
        }
        runner.index = index
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { names == ["hit-indexed", "hit-protected"] })
        #expect(runner.usedIndex)
    }

    @Test func replacementVolumeCannotReuseTheSameDirectory() async throws {
        let s = try Scratch()
        let volume = try s.folder("disk")
        let root = try s.folder("disk/chosen")
        try s.file("disk/chosen/hit", "harbor")
        let index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        index.discoverVolumes = { [LocalVolume(path: volume.path, id: "original")] }
        var config = IndexConfiguration()
        config.enabled = true
        config.contentRoots = [root.path]
        index.configure(config)
        defer { index.configure(IndexConfiguration()) }
        try await index.waitUntilReady()
        var results = [[String]]()
        let runner = SearchRunner(body: "harbor", scope: root, pattern: false) { items, done in
            if done { results.append(items.map(\.name)) }
        }
        runner.index = index
        runner.start()
        defer { runner.stop() }
        try #require(await eventually { results.last == ["hit"] })
        index.discoverVolumes = { [LocalVolume(path: volume.path, id: "replacement")] }
        index.mountsChanged(paths: [volume.path])
        try #require(await eventually { results.last == [] && !runner.usedIndex })
        #expect(runner.snippets.isEmpty)
        #expect(runner.checkedFiles == 0)
        index.discoverVolumes = { [LocalVolume(path: volume.path, id: "original")] }
        index.mountsChanged(paths: [volume.path])
        try #require(await eventually { results.last == ["hit"] && runner.usedIndex })
    }

    @Test func stoppingRunnerDuringDeliveryDoesNotReportSkips() async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        for i in 0..<64 { try s.file("root/\(i)", "harbor") }
        var callbacks = 0
        var runner: SearchRunner?
        runner = SearchRunner(body: "harbor", scope: root, pattern: false) { _, _ in
            callbacks += 1
            runner?.stop()
        }
        defer { runner = nil }
        let search = try #require(runner)
        search.index = SearchIndex(directory: s.path("store"), defaults: MemoryDefaults())
        search.usesIndex = false
        search.start()
        try #require(await eventually { callbacks > 0 })
        #expect(callbacks == 1)
        #expect(search.skippedReasons.isEmpty)
        #expect(!search.contentStatus.contains("skipped"))
    }

    @Test func cancelledScanDoesNotReportSkips() throws {
        let s = try Scratch()
        let binary = try s.file("binary", "a\0b")
        let result = ContentScanner.scan(binary, query: "a", regex: false, cancelled: { true })
        #expect(result.skipReason == nil && result.snippet == nil)
    }
}

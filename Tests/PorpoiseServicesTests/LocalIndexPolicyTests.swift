import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing
import os

@testable import PorpoiseServices

private final class FixtureEvents: IndexEventWatching {
    let available = true
    let send: ([String], UInt64, Bool) -> Void
    init(_ send: @escaping ([String], UInt64, Bool) -> Void) { self.send = send }
}

private final class FixturePolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var roots: [LocalVolume] = []
    private var pressure: IndexLoad = .idle
    private var since: UInt64?
    var cursor: UInt64? { lock.withLock { since } }
    private var quiet = [String]()
    var ignored: [String] { lock.withLock { quiet } }
    private var stream: FixtureEvents?
    private var active = 0
    private var peak = 0
    private var entries = 0
    private var samples = 0
    private var start: TimeInterval = 0
    private var end: TimeInterval = 0
    private var pauseAt: Int?
    var events: FixtureEvents? { lock.withLock { stream } }
    var polls: Int { lock.withLock { samples } }
    var measured: (workers: Int, entries: Int, seconds: TimeInterval) { lock.withLock { (peak, entries, end - start) } }

    func mount(_ volumes: [LocalVolume]) { lock.withLock { roots = volumes } }
    func set(_ mode: IndexLoad) { lock.withLock { pressure = mode } }
    func pause(after count: Int) { lock.withLock { pauseAt = count } }

    func service(
        _ scratch: Scratch, defaults: UserDefaults = MemoryDefaults(), store: String = "store", workers: OperationQueue? = nil
    ) -> SearchIndex {
        let index =
            workers.map { SearchIndex(directory: scratch.path(store), defaults: defaults, crawlQueue: $0) }
            ?? SearchIndex(directory: scratch.path(store), defaults: defaults)
        index.discoverVolumes = { self.lock.withLock { self.roots } }
        index.currentEventID = { 100 }
        index.makeEvents = { _, cursor, excluding, send in
            let watcher = FixtureEvents(send)
            self.lock.withLock {
                self.stream = watcher; self.since = cursor; self.quiet = excluding
            }
            return watcher
        }
        index.load = {
            self.lock.withLock {
                self.samples += 1
                return self.pressure
            }
        }
        index.crawlActivity = { delta, count in
            self.lock.withLock {
                self.active += delta
                self.peak = max(self.peak, self.active)
                self.entries += count
                if delta > 0 && self.start == 0 { self.start = ProcessInfo.processInfo.systemUptime }
                if delta < 0 && self.active == 0 { self.end = ProcessInfo.processInfo.systemUptime }
                if self.entries == self.pauseAt { self.pressure = .critical; self.pauseAt = nil }
            }
        }
        return index
    }
}

@MainActor struct LocalIndexPolicyTests {
    @Test func inertWithoutFixturesAndCorruptPreferencesFailClosed() async throws {
        let s = try Scratch()
        let defaults = MemoryDefaults()
        let index = SearchIndex(directory: s.path("store"), defaults: defaults)
        index.start()
        try #require(await eventually { !index.status.building })
        #expect(index.status.updated == nil && index.status.count == 0)
        #expect(defaults.object(forKey: "searchIndex.configuration") == nil)
        #expect(!FileManager.default.fileExists(atPath: s.path("store").path))
        let invalid: [Any] = [
            "invalid",
            Data(#"{"enabled":true,"automaticLocalVolumes":true,"exclusions":null}"#.utf8),
            Data(#"{"enabled":true,"automaticLocalVolumes":true,"roots":[],"content":false}"#.utf8),
        ]
        for value in invalid {
            defaults.set(value, forKey: "searchIndex.configuration")
            let damaged = SearchIndex(directory: s.path("store"), defaults: defaults)
            #expect(!damaged.configuration.enabled && !damaged.configuration.automaticLocalVolumes)
        }
    }

    @Test func applicationStartupRequiresIsolatedFixturesAndExplicitRoots() async throws {
        typealias Startup = SearchIndex.Startup
        #expect(Startup.mode(testing: false, bridge: false, suite: false, directory: false) == .application)
        #expect(Startup.mode(testing: true, bridge: false, suite: false, directory: false) == .inert)
        #expect(Startup.mode(testing: false, bridge: true, suite: false, directory: false) == .inert)
        #expect(Startup.mode(testing: false, bridge: false, suite: false, directory: true) == .inert)
        #expect(Startup.mode(testing: false, bridge: false, suite: true, directory: false) == .inert)
        #expect(Startup.mode(testing: true, bridge: true, suite: true, directory: true) == .fixtures)
        let s = try Scratch()
        let root = try s.folder("fixture")
        try s.file("fixture/visible")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "fixture")])
        let defaults = MemoryDefaults()
        let empty = fixture.service(s, defaults: defaults)
        empty.startFixtureIndex()
        #expect(defaults.object(forKey: "searchIndex.configuration") == nil)
        #expect(!empty.status.building && fixture.events == nil)
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [root.path]
        defaults.set(try JSONEncoder().encode(config), forKey: "searchIndex.configuration")
        let selected = fixture.service(s, defaults: defaults)
        selected.startFixtureIndex()
        try await selected.waitUntilReady()
        #expect(selected.search("visible", scope: root)?.paths.count == 1)
    }

    @Test func networkFoldersRequireExplicitManualSelection() throws {
        let s = try Scratch()
        let share = FilePath.canonical(try s.folder("share/folder").path)
        var config = IndexConfiguration()
        config.enabled = true
        config.roots = [share]
        config.exclusions = []
        var status = IndexAvailability()
        let effective = LocalIndexPolicy.resolve(
            &config, discovered: [], mounts: [s.path("share").path],
            system: false, home: s.path("home").path, fullDiskAccess: true,
            availability: &status, isNetwork: { $0 == share })
        #expect(config.roots == [share] && effective.roots == [share])
        #expect(effective.policy?.isManual(share) == true && status.inactive.isEmpty)
        config.roots = []
        config.automaticLocalVolumes = true
        let automatic = LocalIndexPolicy.resolve(
            &config, discovered: [], mounts: [s.path("share").path],
            system: false, home: s.path("home").path, fullDiskAccess: true,
            availability: &status, isNetwork: { $0 == share })
        #expect(automatic.roots.isEmpty)
    }

    @Test func unconfirmedPrivatePickerSelectionStaysInactive() throws {
        let s = try Scratch()
        let home = FilePath.canonical(try s.folder("home").path)
        let folder = try s.folder("home/Documents/chosen")
        let volume = LocalVolume(path: home, id: "internal")
        let grant = try #require(FilenameGrant(folder, volumes: [volume], system: false, manual: false))
        var config = IndexConfiguration()
        config.enabled = true
        config.grants = [grant]
        var status = IndexAvailability()
        let denied = LocalIndexPolicy.resolve(
            &config, discovered: [volume], mounts: [],
            system: false, home: home, fullDiskAccess: false, availability: &status, isNetwork: { _ in false })
        #expect(denied.roots.isEmpty && config.grants == [grant])
        #expect(status.inactive.first?.contains("Allow Indexing") == true)
        let approved = LocalIndexPolicy.resolve(
            &config, discovered: [volume], mounts: [],
            system: false, home: home, fullDiskAccess: false, availability: &status, isNetwork: { _ in false },
            authorized: { $0 == grant && $1 == grant.path })
        #expect(approved.roots == [grant.path] && approved.policy?.manual.isEmpty == true)
    }

    @Test func manualRemovableSelectionExplainsMissingAccess() async throws {
        let s = try Scratch()
        let disk = try s.folder("disk")
        let folder = try s.folder("disk/work")
        try s.file("disk/work/visible.txt")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: disk.path, id: "usb", removable: true)])
        let index = fixture.service(s)
        var config = IndexConfiguration()
        config.enabled = true
        let added = config.addPath(folder.path, to: \.roots)
        #expect(added)
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.configuration.roots == [folder.path])
        #expect(index.status.inactiveSelections.first?.contains("Allow Indexing") == true)
        #expect(index.statusText.contains("Allow Indexing"))
        #expect(fixture.measured.entries == 0)
        try #require(await allow(folder, in: index))
        try await index.waitUntilReady()
        #expect(index.status.inactiveSelections.isEmpty)
        #expect(index.status.awaitingPermission.isEmpty)
        #expect(index.search("visible", scope: folder)?.paths.count == 1)
        #expect(index.search("visible", scope: disk) == nil)
    }

    @Test func typedOfflineExclusionSurvivesWrongDiskFirstAndRenamedRemount() async throws {
        let s = try Scratch()
        let defaults = MemoryDefaults()
        let fixture = FixturePolicy()
        let index = fixture.service(s, defaults: defaults)
        var config = index.configuration
        let added = config.addPath(s.path("Backup/private;data").path, to: \.exclusions)
        #expect(added)
        index.configure(config)
        try #require(await eventually { !index.status.building })
        let disk = try s.folder("Backup")
        fixture.mount([LocalVolume(path: disk.path, id: "unrelated", removable: true)])
        index.mountsChanged()
        try #require(await eventually { !index.status.building })
        #expect(fixture.measured.entries == 0)
        fixture.mount([])
        index.mountsChanged()
        try #require(await eventually { !index.status.building })
        try s.file("Backup/private;data/deep/secretmarker.txt")
        try s.file("Backup/visible.txt")
        fixture.mount([LocalVolume(path: disk.path, id: "intended")])
        let restored = fixture.service(s, defaults: defaults)
        restored.start()
        try await restored.waitUntilReady()
        #expect(restored.search("visible", scope: disk)?.paths.count == 1)
        #expect(restored.search("secretmarker", scope: disk)?.paths.isEmpty == true)
        #expect(restored.status.count == 2)
        try #require(await eventually { restored.queuedPaths == 0 })
        for file in try FileManager.default.contentsOfDirectory(at: s.path("store"), includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            #expect(bytes.range(of: Data("secretmarker".utf8)) == nil)
        }
        let moved = s.path("Renamed")
        try FileManager.default.moveItem(at: disk, to: moved)
        fixture.mount([LocalVolume(path: moved.path, id: "intended")])
        let renamed = fixture.service(s, defaults: defaults)
        renamed.start()
        try await renamed.waitUntilReady()
        #expect(renamed.search("secretmarker", scope: moved)?.paths.isEmpty == true)
        var updated = renamed.configuration
        updated.removeFolder(at: updated.exclusions.count - 1, from: \.exclusions)
        renamed.configure(updated)
        try await renamed.waitUntilReady()
        #expect(renamed.search("secretmarker", scope: moved)?.paths.count == 1)
    }

    @Test func legacyEntriesAndSettingsFolderEditsPreserveFilters() throws {
        let s = try Scratch()
        let defaults = MemoryDefaults()
        let root = try s.folder("a;b")
        let hidden = try s.folder("a;b/secret;notes")
        let legacy: [String: Any] = [
            "enabled": true, "content": true, "roots": [root.path + "/", "relative"],
            "exclusions": ["~/x", "bad"], "excludeGitObjects": false, "excludeBuildOutput": false,
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "searchIndex.configuration")
        var config = SearchIndex(directory: s.path("store"), defaults: defaults).configuration
        #expect(config.enabled && config.content && !config.automaticLocalVolumes)
        #expect(config.roots == [root.path] && config.exclusions == [IndexConfiguration.home + "/x"])
        let saved = try JSONDecoder().decode(IndexConfiguration.self, from: JSONEncoder().encode(config))
        #expect(saved.inactiveRoots == ["relative"] && saved.inactiveExclusions == ["bad"])
        var offline = saved
        let path = s.path("offline/a;b").path
        let added = offline.addPath(path, to: \.exclusions)
        #expect(added && offline.exclusions.last == path)
        config.removeFolder(at: 0, from: \.roots)
        #expect(config.roots.isEmpty)
        config.addFolders([root, root], to: \.roots)
        config.addFolders([hidden, hidden], to: \.exclusions)
        #expect(config.roots == [root.path] && config.exclusions.last == hidden.path)
        config.removeFolder(at: 1, from: \.exclusions)
        #expect(config.exclusions == [IndexConfiguration.home + "/x"])
        #expect(!config.excludeGitObjects && !config.excludeBuildOutput && config.excludeNodeModules && config.excludeSystemFolders)
    }

    @Test func automaticRemovableMountFilteringAndIndexStorage() async throws {
        let s = try Scratch()
        let disk = try s.folder("disk")
        let chosen = try s.folder("disk/chosen")
        try s.file("disk/chosen/visible.txt")
        try s.file("disk/chosen/store/never-index.txt")
        try s.file("disk/sibling.txt")
        let records: [LocalIndexPolicy.Mount] = [
            .init(path: "/Volumes/network", source: "remote", flags: 0),
            .init(path: "/Volumes/hidden", source: "hidden", flags: UInt32(MNT_LOCAL | MNT_DONTBROWSE)),
            .init(path: "/Volumes/external", source: "usb", flags: UInt32(MNT_LOCAL)),
        ]
        var boundaries = [String]()
        let volumes = LocalIndexPolicy.discover(records, boundaries: &boundaries) { record in
            #expect(record.source == "usb")
            return LocalVolume(path: disk.path, id: record.source, removable: true)
        }
        #expect(boundaries == records.map(\.path) && volumes.count == 1)
        let fixture = FixturePolicy()
        fixture.mount(volumes)
        let index = fixture.service(s, store: "disk/chosen/store")
        index.start()
        try #require(await eventually { !index.status.building })
        #expect(fixture.events == nil && fixture.measured.entries == 0)
        #expect(index.status.awaitingPermission == [FilePath.canonical(disk.path)])
        index.fixtureFullDiskAccess = true
        index.mountsChanged()
        try await index.waitUntilReady()
        #expect(index.status.awaitingPermission.isEmpty)
        #expect(index.search("sibling", scope: disk)?.paths.count == 1)
        #expect(index.search("never-index", scope: disk)?.paths.isEmpty == true)
        #expect(index.status.count == 4)
        try #require(await eventually { index.queuedPaths == 0 })
        let fresh = fixture.service(s, store: "disk/chosen/store")
        fresh.fixtureFullDiskAccess = true
        fresh.start()
        try await fresh.waitUntilReady()
        #expect(fresh.search("sibling", scope: disk)?.paths.count == 1)
        try #require(await eventually { fresh.queuedPaths == 0 })
        var config = index.configuration
        config.automaticLocalVolumes = false
        config.addFolders([chosen], to: \.roots)
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.search("visible", scope: chosen)?.paths.count == 1)
        #expect(index.search("never-index", scope: chosen)?.paths.isEmpty == true)
        #expect(index.search("sibling", scope: disk) == nil)
        #expect(index.status.count == 2)
    }

    private func allow(_ url: URL, in index: SearchIndex) async -> Bool {
        await withCheckedContinuation { continuation in
            index.allowIndexing(url) { continuation.resume(returning: $0) }
        }
    }

    @Test func pickerGrantsOnlyChosenNamesAndRevalidatesOnReconnect() async throws {
        let s = try Scratch()
        let disk = try s.folder("disk")
        let folder = try s.folder("disk/work;files")
        try s.file("disk/work;files/visible.txt", "contentmarker")
        try s.file("disk/work;files/hide;this/deep/secret.txt")
        try s.file("disk/sibling.txt")
        let defaults = MemoryDefaults()
        let fixture = FixturePolicy()
        let volume = LocalVolume(path: disk.path, id: "usb", removable: true)
        fixture.mount([volume])
        let index = fixture.service(s, defaults: defaults)
        var config = index.configuration
        config.content = true
        config.exclusions = [s.path("disk/work;files/hide;this").path]
        index.configure(config)
        try #require(await eventually { !index.status.building })
        #expect(fixture.measured.entries == 0)
        try #require(await allow(folder, in: index))
        try await index.waitUntilReady()
        #expect(index.configuration.roots.isEmpty && index.configuration.allowedFolders.count == 1)
        #expect(index.search("visible", scope: folder)?.paths.count == 1)
        #expect(index.search("contentmarker", scope: folder, contents: true) == nil)
        #expect(index.search("secret", scope: folder)?.paths.isEmpty == true)
        #expect(index.search("sibling", scope: disk) == nil)
        #expect(index.status.count == 2)
        try #require(await eventually { index.queuedPaths == 0 })

        fixture.mount([LocalVolume(path: disk.path, id: "replacement", removable: true)])
        index.mountsChanged()
        try #require(await eventually { !index.status.building })
        #expect(index.search("visible", scope: folder) == nil)
        let moved = s.path("new-name")
        try FileManager.default.moveItem(at: disk, to: moved)
        let restoredFolder = s.path("new-name/work;files")
        let restoredVolume = LocalVolume(path: moved.path, id: "usb", removable: true)
        fixture.mount([restoredVolume])
        let restored = fixture.service(s, defaults: defaults)
        restored.start()
        try await restored.waitUntilReady()
        #expect(restored.search("visible", scope: restoredFolder)?.paths.count == 1)
        #expect(restored.search("secret", scope: restoredFolder)?.paths.isEmpty == true)
        #expect(restored.search("sibling", scope: moved) == nil)
        #expect(restored.search("contentmarker", scope: restoredFolder, contents: true) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: restoredFolder.path)
        restored.mountsChanged()
        try #require(await eventually { !restored.status.building })
        #expect(restored.search("visible", scope: restoredFolder) == nil)
        let denied = await allow(restoredFolder, in: restored)
        #expect(!denied)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restoredFolder.path)
        restored.mountsChanged()
        try await restored.waitUntilReady()
        #expect(restored.search("visible", scope: restoredFolder)?.paths.count == 1)
        try FileManager.default.moveItem(at: restoredFolder, to: s.path("new-name/elsewhere"))
        try s.file("new-name/work;files/replacement.txt")
        #expect(restored.search("visible", scope: restoredFolder) == nil)
        restored.mountsChanged()
        try #require(await eventually { !restored.status.building })
        #expect(restored.search("replacement", scope: restoredFolder) == nil)
        try #require(await allow(moved, in: restored))
        try await restored.waitUntilReady()
        #expect(restored.search("sibling", scope: moved)?.paths.count == 1)
        #expect(restored.search("contentmarker", scope: moved, contents: true) == nil)
        try #require(await eventually { restored.queuedPaths == 0 })
        // A whole-drive picker choice is sufficient for automatic indexing at the
        // next launch, even with no blanket authorization and no manual roots.
        let relaunched = fixture.service(s, defaults: defaults)
        relaunched.start()
        try await relaunched.waitUntilReady()
        #expect(relaunched.search("sibling", scope: moved)?.paths.count == 1)
        #expect(relaunched.search("contentmarker", scope: moved, contents: true) == nil)
        var revoked = relaunched.configuration
        revoked.removePermission(at: 1)
        relaunched.configure(revoked)
        try #require(await eventually { !relaunched.status.building })
        #expect(relaunched.search("sibling", scope: moved) == nil)
    }

    @Test func automaticVolumeFiltersCloudAndSystemComponentsOnLateEvents() async throws {
        let s = try Scratch()
        let disk = try s.folder("disk")
        let cloud = try s.file("disk/Library/CloudStorage/provider/hidden.txt")
        let churn = try s.file("disk/.Spotlight-V100/db/hidden.txt")
        let visible = try s.file("disk/Library/CloudStorageArchive/visible.txt")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: disk.path, id: "local")])
        let index = fixture.service(s)
        index.start()
        try await index.waitUntilReady()
        #expect(index.status.count == 4)
        let watcher = try #require(fixture.events)
        let updated = index.status.updated
        watcher.send([cloud, churn, visible].map { FilePath.entry($0.path) }, 101, false)
        try #require(await eventually { index.status.updated != updated && index.queuedPaths == 0 })
        #expect(index.status.count == 4)
        #expect(index.search("ext:txt", scope: disk)?.paths == [FilePath.entry(visible.path)])
    }

    @Test func restoredHomeStillExcludesOriginalPath() async throws {
        let s = try Scratch()
        let home = try s.folder("home")
        try s.file("home/private;data/secret.txt")
        try s.file("home/public.txt")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: home.path, id: "original")])
        let index = fixture.service(s)
        index.fixtureHome = home.path
        var config = index.configuration
        config.exclusions = [FilePath.canonical(s.path("home/private;data").path)]
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.status.count == 2)
        fixture.mount([LocalVolume(path: home.path, id: "restored")])
        index.mountsChanged()
        try await index.waitUntilReady()
        #expect(index.status.count == 2)
        #expect(index.search("secret", scope: s.path("home/private;data")) == nil)
    }

    @Test func rescanSkipsPrivateAndExcludedTreesAndRefreshesOnlyReportedFolder() async throws {
        let s = try Scratch()
        let home = try s.folder("home")
        let projects = try s.folder("home/Projects")
        let excluded = try s.folder("home/private;files")
        try s.file("home/Library/Caches/noise")
        try s.file("home/private;files/hidden")
        try s.file("home/unchanged/item")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: home.path, id: "home")])
        let index = fixture.service(s)
        index.fixtureHome = home.path
        var config = index.configuration
        config.exclusions.append(excluded.path)
        index.configure(config)
        try await index.waitUntilReady()
        let watcher = try #require(fixture.events)
        let root = FilePath.canonical(home.path)
        #expect(fixture.ignored.contains(root + "/Library"))
        #expect(fixture.ignored.contains(root + "/private;files"))
        #expect(fixture.ignored.count <= IndexEvents.exclusionLimit)
        let before = fixture.measured.entries
        watcher.send(["Library", "Library/Caches", "Documents", "private;files", "node_modules"].map { root + "/" + $0 }, 101, true)
        // queuedPaths synchronizes with delivery on the index control queue.
        #expect(index.queuedPaths == 0)
        #expect(fixture.measured.entries == before)
        try s.file("home/Projects/added")
        watcher.send([root + "/Projects"], 102, true)
        try #require(await eventually { index.search("added", scope: projects)?.paths.count == 1 && index.queuedPaths == 0 })
        #expect(fixture.measured.entries == before + 1)
    }

    @Test func mountChangesAndRescansOnlyWalkAffectedRoots() async throws {
        let s = try Scratch()
        let a = try s.folder("a")
        let b = try s.folder("b")
        for i in 0..<20 { try s.file("a/stable-\(i)") }
        try s.file("b/first")
        let first = LocalVolume(path: a.path, id: "A")
        let second = LocalVolume(path: b.path, id: "B")
        let fixture = FixturePolicy()
        fixture.mount([first])
        let defaults = MemoryDefaults()
        let index = fixture.service(s, defaults: defaults)
        index.start()
        try await index.waitUntilReady()
        let initial = try #require(fixture.events)
        let cursor = try #require(fixture.cursor)
        index.currentEventID = { cursor + 20 }
        index.mountsChanged(paths: [b.path])
        try await index.waitUntilReady()
        #expect(fixture.events === initial && fixture.measured.entries == 20)
        fixture.mount([first, second])
        fixture.set(.critical)
        defer { fixture.set(.idle) }
        index.mountsChanged(paths: [b.path])
        try #require(await eventually { fixture.events !== initial })
        #expect(index.status.building && index.search("stable", scope: a)?.paths.count == 20)
        #expect(fixture.cursor == cursor)
        fixture.set(.idle)
        try await index.waitUntilReady()
        #expect(fixture.measured.entries == 21)
        let events = try #require(fixture.events)
        let file = try s.file("b/second")
        events.send([FilePath.canonical(file.path)], cursor + 1, true)
        try #require(await eventually { index.search("second", scope: b)?.paths.count == 1 && index.queuedPaths == 0 })
        #expect(fixture.measured.entries == 21)
        fixture.mount([first])
        let restored = fixture.service(s, defaults: defaults)
        restored.start()
        try await restored.waitUntilReady()
        #expect(fixture.measured.entries == 21 && fixture.cursor == cursor + 1)
        #expect(restored.search("stable", scope: a)?.paths.count == 20)
        #expect(restored.search("second", scope: b) == nil)
    }

    @Test func automaticNamesManualContentAndAliases() async throws {
        let s = try Scratch()
        let root = try s.folder("drive")
        let manual = try s.folder("drive/chosen")
        try s.file("drive/chosen/a.txt", "onlyinbytes")
        try s.file("drive/b.txt", "onlyinbytes")
        try s.file("drive/private;data/deep/secret.txt")
        try s.file("drive/node_modules/ignored.txt")
        try s.symlink("alias", to: root.path)
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "A"), LocalVolume(path: s.path("alias").path, id: "A")])
        let index = fixture.service(s)
        defer { index.configure(IndexConfiguration()) }
        var config = index.configuration
        config.exclusions = [s.path("drive/private;data").path]
        config.roots = [manual.path]
        config.content = true
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.status.count == 4)  // root, chosen and two files
        #expect(index.search("ext:txt", scope: root)?.paths.count == 2)
        #expect(index.search("secret", scope: root)?.paths.isEmpty == true)
        #expect(index.search("ignored", scope: root)?.paths.isEmpty == true)
        #expect(index.search("onlyinbytes", scope: root, contents: true) == nil)
        #expect(index.search("onlyinbytes", scope: manual, contents: true)?.paths == [FilePath.canonical(s.path("drive/chosen/a.txt").path)])
        #expect(index.search("secret", scope: s.path("drive/private;data")) == nil)
        config.automaticLocalVolumes = false
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.search("b.txt", scope: root) == nil)
        #expect(index.search("a.txt", scope: manual)?.paths.count == 1)
    }

    @Test func automaticHomeFallsBackAcrossProtectedFoldersAndChosenSubtrees() async throws {
        let s = try Scratch()
        let home = try s.folder("home")
        try s.symlink("homeAlias", to: home.path)
        let documents = try s.folder("home/Documents")
        let projects = try s.folder("home/Projects")
        try s.file("home/Projects/public.txt")
        try s.file("home/Documents/chosen.txt")
        try s.file("home/Desktop/private.txt")
        try s.file("home/Library/CloudStorage/provider/local.txt")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: home.path, id: "home")])
        let index = fixture.service(s)
        index.fixtureHome = s.path("homeAlias").path
        index.start()
        try await index.waitUntilReady()
        #expect(index.status.count == 3)
        #expect(!index.hasReadySnapshot(for: URL(fileURLWithPath: FilePath.canonical(home.path))))
        #expect(index.search("private", scope: home) == nil)
        #expect(index.search("chosen", scope: documents) == nil)
        #expect(index.hasReadySnapshot(for: URL(fileURLWithPath: FilePath.canonical(projects.path))))
        #expect(index.search("public", scope: projects)?.paths.count == 1)
        index.fixtureFullDiskAccess = true
        index.mountsChanged()
        try await index.waitUntilReady()
        #expect(index.search("public", scope: home)?.paths.count == 1)
        #expect(index.search("chosen", scope: home)?.paths.count == 1)
        #expect(index.search("local.txt", scope: home)?.paths.isEmpty == true)
        index.fixtureFullDiskAccess = false
        var selection = index.configuration
        selection.roots = [documents.path]
        index.configure(selection)
        try await index.waitUntilReady()
        #expect(index.status.count == 5)
        #expect(!index.hasReadySnapshot(for: URL(fileURLWithPath: FilePath.canonical(home.path))))
        #expect(index.search("chosen", scope: home) == nil)
        #expect(index.search("chosen", scope: documents)?.paths.count == 1)
    }

    @Test func automaticHomeMergesAllowedProtectedRootWithoutFullDiskAccess() async throws {
        let s = try Scratch()
        let home = URL(fileURLWithPath: FilePath.canonical(try s.folder("home").path), isDirectory: true)
        let documents = try s.folder("home/Documents")
        let top = try s.file("home/public.txt")
        let scopeMatch = try s.file("home/home-photo.jpg")
        let child = try s.file("home/Documents/chosen.txt")
        let download = try s.file("home/Downloads/only-download.txt")
        try s.file("home/Library/Caches/ignored.txt")
        try s.file("home/Library/Preferences/ignored.txt")
        try s.file("home/Downloads/node_modules/ignored.txt")
        let ungranted = ["Desktop", "Downloads", "Library", ".Trash", "Pictures", "Movies", "Music"]
        for folder in ungranted {
            try s.file("home/\(folder)/private.txt")
        }
        let volume = LocalVolume(path: home.path, id: "home")
        let fixture = FixturePolicy()
        fixture.mount([volume])
        let index = fixture.service(s)
        index.fixtureHome = home.path
        index.fixtureFullDiskAccess = false
        index.start()
        try await index.waitUntilReady()

        func search(_ query: String, limit: Int = 5000) async throws -> [String] {
            var final: [String]?
            let runner = SearchRunner(text: query, scope: home, contents: false) { items, done in
                if done { final = items.map { $0.url.path }.sorted() }
            }
            runner.index = index
            runner.resultLimit = limit
            runner.start()
            defer { runner.stop() }
            try #require(await eventually { final != nil })
            #expect(runner.usedIndex)
            if limit == 5000 {
                // A new index event can start a second walk between the final
                // delivery and this assertion. Wait for that walk to settle too.
                #expect(await eventually { !runner.handles(text: query, scope: home, contents: false, everywhere: false) })
            }
            if limit == 1 && query == "ext:txt" { #expect(runner.isTruncated) }
            return try #require(final)
        }

        #expect(index.search("ext:txt", scope: home) == nil)
        let before = try await search("ext:txt")
        let expected =
            [top, child, download].map { FilePath.canonical($0.path) }
            + ungranted.filter { $0 != ".Trash" && $0 != "Library" }.map { home.path + "/" + $0 + "/private.txt" }
        #expect(before == expected.sorted())
        // One indexed match fills the budget. A walk-only hit must still
        // signal truncation without displacing the indexed row.
        #expect(try await search("ext:txt", limit: 1) == [FilePath.canonical(top.path)])
        try #require(await allow(documents, in: index))
        try await index.waitUntilReady()
        #expect(index.configuration.roots.isEmpty)
        #expect(index.configuration.allowedFolders == [FilePath.canonical(documents.path)])
        #expect(!index.hasReadySnapshot(for: home))
        #expect(index.search("ext:txt", scope: home) == nil)
        #expect(index.search("chosen", scope: documents)?.paths == [FilePath.canonical(child.path)])
        let spec = try SearchSpec("ext:txt", contents: false)
        let plan = try #require(
            index.searchSnapshot(
                spec, scope: home, limit: 5000,
                cancelled: { false }, allowSupplement: true))
        #expect(plan.paths.sorted() == [FilePath.canonical(top.path), FilePath.canonical(child.path)].sorted())
        #expect(plan.supplement?.folders == Set(ungranted.filter { $0 != ".Trash" }.map { home.path + "/" + $0 }))
        #expect(try await search("ext:txt") == before)
        #expect(try await search("only-download") == [FilePath.canonical(download.path)])
        #expect(try await search("Documents") == [FilePath.canonical(documents.path)])
        #expect(try await search("Downloads") == [home.path + "/Downloads"])
        #expect(try await search("home", limit: 1) == [FilePath.canonical(scopeMatch.path)])
        #expect(try await search("ext:txt", limit: 1).count == 1)
        for folder in ungranted {
            let scope = home.appendingPathComponent(folder, isDirectory: true)
            #expect(!index.hasReadySnapshot(for: scope))
            #expect(index.search("private", scope: scope) == nil)
        }
        try #require(await allow(s.path("home/Desktop"), in: index))
        try await index.waitUntilReady()
        #expect(try await search("ext:txt") == before)
        try FileManager.default.moveItem(at: documents, to: s.path("home/retired"))
        try s.file("home/Documents/replacement.txt")
        #expect(index.searchSnapshot(spec, scope: home, limit: 5000, cancelled: { false }, allowSupplement: true) == nil)
    }

    @Test func newlyCreatedDesktopReopensHomeCoverageGap() async throws {
        let s = try Scratch()
        let home = try s.folder("home")
        let documents = try s.folder("home/Documents")
        try s.file("home/Documents/chosen.txt")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: home.path, id: "home")])
        let index = fixture.service(s)
        index.fixtureHome = FilePath.canonical(home.path)
        index.fixtureFullDiskAccess = false
        index.start()
        try await index.waitUntilReady()
        try #require(await allow(documents, in: index))
        try await index.waitUntilReady()
        #expect(index.search("chosen", scope: home)?.paths.count == 1)
        try s.file("home/Desktop/new.txt")
        #expect(index.search("new", scope: home) == nil)
    }

    #if PORPOISE_TEST_HOOKS
    @Test func branchReaderKeepsScanningButJoinsOutstandingPreviews() async throws {
        let scratch = try Scratch()
        for i in 0..<6 { try scratch.file("branch/hit-\(i)") }
        let release = DispatchSemaphore(value: 0)
        let first = OSAllocatedUnfairLock(initialState: true)
        var batches = [Int]()
        var final: [String]?
        let search = FolderSearch(
            spec: try SearchSpec("hit", contents: false), scope: scratch.url,
            limit: 100, tools: .native
        ) { items, _, done in
            if done { final = items.map(\.name).sorted() } else { batches.append(items.count) }
        }
        // Hold one metadata read in the only branch. Other candidates should
        // still stream, but completion must include the held item exactly once.
        search.beforeFolderLoad = {
            let hold = first.withLock { pending in
                defer { pending = false }
                return pending
            }
            if hold {
                _ = release.wait(timeout: .now() + 10)
            }
        }
        search.start()
        defer { release.signal(); search.stop() }
        try #require(await eventually { !batches.isEmpty || final != nil })
        #expect(final == nil)
        #expect(batches.first.map { (1...5).contains($0) } == true)
        release.signal()
        try #require(await eventually { final != nil })
        #expect(final == (0..<6).map { "hit-\($0)" })
    }

    @Test func failedChildListingPreservesNativeMatchesAndSiblings() async throws {
        let s = try Scratch()
        try s.file("root-hit.txt")
        try s.file("broken/lost-hit.txt")
        try s.file("other/kept-hit.txt")
        var final: [String]?
        var failed = false
        let search = FolderSearch(
            spec: try SearchSpec("hit", contents: false), scope: s.url,
            limit: 100, tools: .native
        ) { items, _, done in
            if done { final = items.map(\.name).sorted() }
        }
        search.simulateReadError = { $0.hasSuffix("/broken") }
        search.onFailure = { failed = true }
        search.start()
        defer { search.stop() }
        try #require(await eventually { final != nil || failed })
        #expect(!failed)
        #expect(search.isTruncated)
        #expect(final == ["kept-hit.txt", "root-hit.txt"])
    }
    #endif

    @Test func manualPlaceholdersKeepNamesWithoutReadingTheirContents() async throws {
        let s = try Scratch()
        let root = try s.folder("provider")
        let folder = try s.folder("provider/offline")
        let file = try s.file("provider/online-only.txt", "secretpayload")
        try s.file("provider/offline/unlisted.txt")
        let base = FilePath.canonical(root.path)
        let leaf = FilePath.canonical(file.path)
        let subtree = FilePath.canonical(folder.path)
        var holes = [String]()
        let table = IndexCrawler.crawl(
            base, exclusions: [], content: true, cancelled: { false }, unreadable: { holes.append($0) },
            skip: { _ in false }, budget: nil, device: nil, placeholders: [leaf, subtree], contentAllowed: { _ in true })
        #expect(table.count == 3 && holes == [subtree])
        #expect(table.countUnderPath(subtree) == 1 && table.countUnderPath(leaf) == 1)
        // Files without grams remain candidates even for an unrelated query.
        #expect(table.contentCandidates("unrelated", scope: base).map { table.path($0) } == [leaf])

        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "provider")])
        let index = fixture.service(s)
        index.fixturePlaceholders = [leaf]
        var config = IndexConfiguration()
        config.enabled = true
        config.content = true
        config.roots = [root.path]
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.search("online-only", scope: root)?.paths == [leaf])
        #expect(index.search("secretpayload", scope: root, contents: true)?.paths.isEmpty == true)
        index.fixturePlaceholders = [leaf, subtree]
        index.receive([subtree], event: 101)
        try #require(await eventually { index.status.warning != nil && index.queuedPaths == 0 })
        #expect(!index.hasReadySnapshot(for: root) && !index.hasReadySnapshot(for: folder))
        #expect(index.search("unlisted", scope: root) == nil)
        #expect(index.status.count == 3)
    }

    @Test func changingOneExclusionReusesUnrelatedTables() async throws {
        let s = try Scratch()
        let a = try s.folder("one")
        let b = try s.folder("two")
        try s.file("one/private/hidden")
        try s.file("two/untouched")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: a.path, id: "A"), LocalVolume(path: b.path, id: "B")])
        let index = fixture.service(s)
        index.start()
        try await index.waitUntilReady()
        try #require(await eventually { index.queuedPaths == 0 })
        let before = fixture.measured.entries
        var config = index.configuration
        config.exclusions.append(s.path("one/private").path)
        index.configure(config)
        try await index.waitUntilReady()
        #expect(fixture.measured.entries == before + 1)
        #expect(index.search("hidden", scope: a)?.paths.isEmpty == true)
        #expect(index.search("untouched", scope: b)?.paths.count == 1)
    }

    @Test func legacyManualHomeAndLocalCloudFilesRemainSearchable() async throws {
        let s = try Scratch()
        let home = try s.folder("home")
        let provider = try s.folder("home/Library/CloudStorage/provider")
        try s.file("home/Library/CloudStorage/provider/local.txt")
        try s.file("home/Library/Mobile Documents/other.txt")
        try s.file("home/Library/Preferences/ignored.txt")
        try s.file("home/Documents/chosen.txt")
        try s.file("home/Desktop/desktop.txt")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: home.path, id: "home")])
        for (i, root) in [home, provider].enumerated() {
            let defaults = MemoryDefaults()
            let legacy: [String: Any] = ["enabled": true, "roots": [root.path], "content": false, "exclusions": [String]()]
            defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "searchIndex.configuration")
            let index = fixture.service(s, defaults: defaults, store: "legacy-\(i)")
            index.fixtureHome = home.path
            index.start()
            try await index.waitUntilReady()
            #expect(index.search("local", scope: root)?.paths.count == 1)
            if root == home {
                #expect(index.search("ext:txt", scope: home)?.paths.count == 4)
                #expect(index.search("ignored", scope: home)?.paths.isEmpty == true)
            } else {
                #expect(index.search("desktop", scope: home) == nil)
            }
        }
    }

    @Test func nestedMountCannotExtendManualContentOrLeakThroughEvents() async throws {
        let s = try Scratch()
        let root = try s.folder("outer")
        let nested = try s.folder("outer/disk")
        let file = try s.file("outer/disk/nested.txt", "contentmarker")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "outer"), LocalVolume(path: nested.path, id: "nested")])
        let index = fixture.service(s)
        var config = index.configuration
        config.roots = [root.path]
        config.content = true
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.status.count == 3)
        #expect(index.hasReadySnapshot(for: URL(fileURLWithPath: FilePath.canonical(root.path))))
        #expect(index.search("nested", scope: root)?.paths == [FilePath.canonical(file.path)])
        #expect(index.search("contentmarker", scope: root, contents: true) == nil)
        #expect(index.search("nested", scope: nested)?.paths.count == 1)
        #expect(index.search("contentmarker", scope: nested, contents: true) == nil)
        config.automaticLocalVolumes = false
        index.configure(config)
        try await index.waitUntilReady()
        let events = try #require(fixture.events)
        events.send([FilePath.canonical(file.path), FilePath.canonical(root.path)], 20, false)
        try #require(await eventually { index.queuedPaths == 0 })
        #expect(!index.hasReadySnapshot(for: URL(fileURLWithPath: FilePath.canonical(root.path))))
        #expect(index.search("nested", scope: root) == nil)
        #expect(index.search("nested", scope: nested) == nil)
    }

    @Test func replacementDisconnectAndRestartAtDifferentPath() async throws {
        let s = try Scratch()
        let root = try s.folder("disk")
        try s.file("disk/visible.txt", "originalbytes")
        try s.file("disk/hide;this/deep/secret.txt")
        let defaults = MemoryDefaults()
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "A")])
        let index = fixture.service(s, defaults: defaults)
        var config = index.configuration
        config.roots = [root.path]
        config.content = true
        config.exclusions = [s.path("disk/hide;this").path]
        index.configure(config)
        try await index.waitUntilReady()
        #expect(index.search("originalbytes", scope: root, contents: true)?.paths.count == 1)
        let stale = try #require(fixture.events)
        fixture.mount([])
        index.mountsChanged()
        #expect(index.search("visible", scope: root) == nil)
        try #require(await eventually { !index.status.building })
        let moved = s.path("reconnected")
        try FileManager.default.moveItem(at: root, to: moved)
        try s.file("disk/hide;this/deep/replacement.txt", "replacementbytes")
        fixture.mount([LocalVolume(path: root.path, id: "B")])
        index.mountsChanged()
        try await index.waitUntilReady()
        stale.send([s.path("disk/visible.txt").path], 10, true)
        #expect(index.search("visible", scope: root)?.paths.isEmpty == true)
        #expect(index.search("replacement", scope: root)?.paths.count == 1)
        #expect(index.search("replacementbytes", scope: root, contents: true) == nil)
        try #require(await eventually { index.queuedPaths == 0 })
        fixture.mount([LocalVolume(path: moved.path, id: "A")])
        let restored = fixture.service(s, defaults: defaults)
        restored.start()
        try await restored.waitUntilReady()
        #expect(restored.search("visible", scope: moved)?.paths.count == 1)
        #expect(restored.search("originalbytes", scope: moved, contents: true)?.paths.count == 1)
        #expect(restored.search("secret", scope: moved)?.paths.isEmpty == true)
        #expect(restored.search("replacement", scope: root) == nil)
        #expect(restored.configuration.exclusions == config.exclusions)
        var unhidden = restored.configuration
        unhidden.exclusions.removeAll()
        restored.configure(unhidden)
        try await restored.waitUntilReady()
        #expect(restored.search("secret", scope: moved)?.paths.count == 1)
        restored.configure(IndexConfiguration())
        #expect(restored.search("visible", scope: moved) == nil)
    }

    @Test func exclusionDuringCrawlDropsOldFilesAndLateEvents() async throws {
        let s = try Scratch()
        let root = try s.folder("disk")
        let secret = try s.file("disk/remove;me/deep/secretmarker.txt")
        for i in 0..<500 { try s.file("disk/item-\(i)") }
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "A")])
        let defaults = MemoryDefaults()
        let index = fixture.service(s, defaults: defaults)
        index.start()
        try await index.waitUntilReady()
        try #require(await eventually { index.queuedPaths == 0 })
        #expect(index.search("secretmarker", scope: root)?.paths == [FilePath.canonical(secret.path)])
        let oldFiles = try FileManager.default.contentsOfDirectory(atPath: s.path("store").path).filter { $0.hasSuffix(".idx") }
        #expect(!oldFiles.isEmpty)
        let pauseAt = fixture.measured.entries + 128
        defer { fixture.set(.idle) }
        fixture.pause(after: pauseAt)
        let old = try #require(fixture.events)
        old.send([FilePath.canonical(root.path)], 49, true)
        try #require(await eventually { fixture.measured.entries == pauseAt })
        var config = index.configuration
        config.exclusions = [s.path("disk/remove;me").path]
        index.configure(config)
        #expect(index.search("secretmarker", scope: root) == nil)
        old.send([FilePath.canonical(secret.path)], 50, true)
        try #require(
            await eventually {
                oldFiles.allSatisfy { !FileManager.default.fileExists(atPath: s.path("store/" + $0).path) }
            })
        #expect(index.status.building)
        fixture.set(.idle)
        try await index.waitUntilReady()
        let new = try #require(fixture.events)
        new.send([FilePath.canonical(secret.path)], 51, false)
        new.send([FilePath.canonical(root.path)], 52, true)
        let updated = index.status.updated
        try #require(await eventually { index.status.updated != updated && index.queuedPaths == 0 })
        #expect(index.search("secretmarker", scope: root)?.paths.isEmpty == true)
        #expect(index.status.count == 501)
        for file in oldFiles { #expect(!FileManager.default.fileExists(atPath: s.path("store/" + file).path)) }
        for file in try FileManager.default.contentsOfDirectory(at: s.path("store"), includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            #expect(bytes.range(of: Data("secretmarker".utf8)) == nil)
        }
        let before = fixture.measured.entries
        let restored = fixture.service(s, defaults: defaults)
        restored.start()
        try await restored.waitUntilReady()
        #expect(fixture.measured.entries == before)
        #expect(restored.search("secretmarker", scope: root)?.paths.isEmpty == true)
    }

    @Test func criticalPausesAndReplaysEvents() async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "disk")])
        fixture.set(.critical)
        defer { fixture.set(.idle) }
        let index = fixture.service(s)
        index.start()
        try #require(await eventually { fixture.polls >= 2 })
        let file = try s.file("root/paused.txt")
        let events = try #require(fixture.events)
        events.send([FilePath.canonical(file.path)], 1, false)
        try #require(await eventually { index.status.pendingChanges == 1 })
        #expect(index.status.building && fixture.measured.entries == 0)
        fixture.set(.idle)
        try await index.waitUntilReady()
        #expect(index.search("paused", scope: root)?.paths == [FilePath.canonical(file.path)])
        try #require(await eventually { index.queuedPaths == 0 })
    }

    @Test func cancellationReleasesWorkerWithoutResuming() async throws {
        let s = try Scratch()
        let root = try s.folder("root")
        for i in 0..<500 { try s.file("root/entry-\(i)") }
        let fixture = FixturePolicy()
        fixture.mount([LocalVolume(path: root.path, id: "disk")])
        fixture.pause(after: 128)
        defer { fixture.set(.idle) }
        let workers = OperationQueue()
        workers.maxConcurrentOperationCount = 1
        let index = fixture.service(s, workers: workers)
        index.start()
        try #require(await eventually { fixture.measured.entries == 128 && workers.operationCount == 1 })
        index.configure(IndexConfiguration())
        try #require(await eventually { workers.operationCount == 0 })
        #expect(fixture.measured.entries == 128 && !index.status.building)
        #expect(index.search("entry", scope: root) == nil)
        #expect(!FileManager.default.fileExists(atPath: s.path("store/manifest.json").path))
    }

    private struct Row: Codable {
        let workers: Int
        let rate: Double
        let refreshMs: Double
    }

    @Test func measuredBudgets() async throws {
        let s = try Scratch()
        let root = try s.folder("tree")
        // 100 directories and 9,900 regular files. Restore the same tree after each rename.
        for folder in 0..<100 {
            for file in 0..<99 { try s.file("tree/d\(folder)/item-\(file).txt") }
        }
        let original = s.path("tree/d0/item-0.txt")
        let renamed = s.path("tree/d0/renamed-marker.txt")
        let modes: [IndexLoad] = [.idle, .input, .lowPower, .thermal]
        var trials = [String: [Row]]()
        // Rotate the starting mode to spread warm-cache and scheduling effects across modes.
        for trial in 0..<3 {
            for offset in modes.indices {
                let mode = modes[(offset + trial) % modes.count]
                let label = String(describing: mode)
                let fixture = FixturePolicy()
                fixture.mount([LocalVolume(path: root.path, id: "fixture")])
                fixture.set(mode)
                let index = fixture.service(s, store: "\(label)-\(trial)")
                index.start()
                try await index.waitUntilReady()
                let result = fixture.measured
                try #require(result.entries == 10_000 && result.seconds > 0)
                #expect(index.status.count == 10_001)
                #expect((1...(mode == .idle ? 2 : 1)).contains(result.workers))
                let rate = Double(result.entries) / result.seconds
                let watcher = try #require(fixture.events)
                let start = ProcessInfo.processInfo.systemUptime
                try FileManager.default.moveItem(at: original, to: renamed)
                watcher.send([FilePath.entry(original.path), FilePath.entry(renamed.path)], 2, false)
                try #require(
                    await eventually(5) {
                        index.search("renamed-marker", scope: root)?.paths == [FilePath.canonical(renamed.path)]
                            && index.search("item-0.txt", scope: original.deletingLastPathComponent())?.paths.isEmpty == true
                    })
                let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
                #expect(ms > 0 && ms <= 5000)
                trials[label, default: []].append(Row(workers: result.workers, rate: rate, refreshMs: ms))
                try #require(await eventually { index.queuedPaths == 0 })
                try FileManager.default.moveItem(at: renamed, to: original)
            }
        }
        var rows = [String: Row]()
        for mode in modes {
            let label = String(describing: mode)
            let samples = try #require(trials[label])
            try #require(samples.count == 3)
            let rates = samples.map(\.rate)
            let peak = try #require(samples.map(\.workers).max())
            let worst = try #require(samples.map(\.refreshMs).max())
            rows[label] = Row(workers: peak, rate: rates.sorted()[1], refreshMs: worst)
            print("M5 \(label) workers=\(peak) rates=\(rates) median=\(rates.sorted()[1]) refreshMs=\(worst)")
        }
        let idle = try #require(rows["idle"])
        for (name, row) in rows where name != "idle" { #expect(row.rate > 0 && row.rate < idle.rate) }
        if let output = ProcessInfo.processInfo.environment["M5_OUTPUT"] {
            try JSONEncoder().encode(rows).write(to: URL(fileURLWithPath: output), options: .atomic)
        }
    }
}

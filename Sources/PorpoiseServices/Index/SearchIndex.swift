import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// Programmatic configurations are opt-in. Only an absent preference selects automatic indexing.
public struct IndexConfiguration: Codable, Equatable, Sendable {
    public var enabled = false
    public var automaticLocalVolumes = false
    var locations: [String: VolumeLocation] = [:]
    // A literal exclusion protects the mount path as well as each known remount.
    var pathExclusions: [String: [VolumeLocation]] = [:]
    var policy: LocalIndexPolicy?
    var grants: [FilenameGrant] = []
    public var allowedFolders: [String] { grants.filter { !$0.manual }.map(\.path) }
    public mutating func removePermission(at index: Int) {
        let permissions = grants.indices.filter { !grants[$0].manual }
        if permissions.indices.contains(index) { grants.remove(at: permissions[index]) }
    }
    var hasSources: Bool { automaticLocalVolumes || !roots.isEmpty || !grants.isEmpty || (content && !contentRoots.isEmpty) }
    public var roots: [String] = []
    public fileprivate(set) var inactiveRoots: [String] = []
    public fileprivate(set) var inactiveExclusions: [String] = []

    /// Accept a single literal path even when its volume is offline.
    public mutating func addPath(_ raw: String, to key: WritableKeyPath<Self, [String]>) -> Bool {
        guard let path = Self.normalizedPath(raw) else { return false }
        if key == \Self.exclusions && pathExclusions[path] == nil { pathExclusions[path] = [] }
        if !self[keyPath: key].contains(path) { self[keyPath: key].append(path) }
        return true
    }

    private static func normalizedPath(_ raw: String) -> String? {
        var path = raw
        if path == "~" || path.hasPrefix("~/") { path = home + String(path.dropFirst()) }
        guard !path.contains("//") else { return nil }
        if path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return SearchIndex.validPath(path) ? path : nil
    }

    public var exclusions = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches").path,
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs").path,
    ]
    public var excludeGitObjects = true
    public var excludeNodeModules = true
    /// Build folders (`buildFolderNames`): a build rewrites thousands of files in them, many times a minute while
    /// someone works (most of what a folder of projects reports).
    public var excludeBuildOutput = true
    public static let buildFolderNames = [".build", "DerivedData"]
    /// Folders macOS and apps keep writing to (`systemFolders`). Indexed, they report changes all the time (most of
    /// what a home folder reports) and hold nothing people look for.
    public var excludeSystemFolders = true
    public var content = false
    // A missing list is the legacy combined opt-in. Freeze it at migration
    // or first configure, before any subsequent filename selections.
    private var selectedContentRoots: [String]?
    public var contentRoots: [String] {
        get { selectedContentRoots ?? (content ? roots : []) }
        set {
            selectedContentRoots = newValue
            content = !newValue.isEmpty
        }
    }

    fileprivate mutating func freezeContentRoots() {
        if content && selectedContentRoots == nil { selectedContentRoots = roots }
    }

    func indexesContent(_ path: String) -> Bool {
        content && contentRoots.contains { FilePath.contains(path: path, in: $0) && policy?.crossesMount(path, from: $0) != true }
    }

    public init() {}
    public mutating func addFolders(_ urls: [URL], to key: WritableKeyPath<Self, [String]>) {
        for url in urls where !self[keyPath: key].contains(url.path) {
            self[keyPath: key].append(url.path)
        }
    }

    public mutating func removeFolder(at index: Int, from key: WritableKeyPath<Self, [String]>) {
        guard self[keyPath: key].indices.contains(index) else { return }
        let path = self[keyPath: key].remove(at: index)
        if !exclusions.contains(path) { pathExclusions[path] = nil }
        let retained = grants.filter { $0.retained(in: self) }
        grants = retained
        if !roots.contains(path) && !contentRoots.contains(path) && !exclusions.contains(path) { locations[path] = nil }
    }

    /// Saved before a setting existed, a configuration gets that setting's default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = IndexConfiguration()
        for key in c.allKeys {
            guard try c.decodeNil(forKey: key) else { continue }
            throw DecodingError.valueNotFound(Self.self, .init(codingPath: c.codingPath + [key], debugDescription: "Null index setting"))
        }
        if c.contains(.automaticLocalVolumes) {
            automaticLocalVolumes = try c.decode(Bool.self, forKey: .automaticLocalVolumes)
            // Every writer supporting automatic coverage saves these fields. A partial
            // record must never turn missing selections or exclusions into broad access.
            for key in [CodingKeys.enabled, .roots, .exclusions, .content] where !c.contains(key) {
                throw DecodingError.keyNotFound(key, .init(codingPath: c.codingPath, debugDescription: "Incomplete index settings"))
            }
        }
        if c.contains(.locations) { locations = try c.decode([String: VolumeLocation].self, forKey: .locations) }
        pathExclusions = try c.decodeIfPresent([String: [VolumeLocation]].self, forKey: .pathExclusions) ?? [:]
        grants = try c.decodeIfPresent([FilenameGrant].self, forKey: .grants) ?? []
        policy = try c.decodeIfPresent(LocalIndexPolicy.self, forKey: .policy)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? defaults.roots
        exclusions = try c.decodeIfPresent([String].self, forKey: .exclusions) ?? defaults.exclusions
        inactiveRoots = try c.decodeIfPresent([String].self, forKey: .inactiveRoots) ?? []
        inactiveExclusions = try c.decodeIfPresent([String].self, forKey: .inactiveExclusions) ?? []
        if !c.contains(.automaticLocalVolumes) {
            // Keep unresolvable legacy text visible without probing relative paths.
            inactiveRoots += roots.filter { Self.normalizedPath($0) == nil }
            inactiveExclusions += exclusions.filter { Self.normalizedPath($0) == nil }
            roots = roots.compactMap(Self.normalizedPath)
            exclusions = exclusions.compactMap(Self.normalizedPath)
        }
        // Older preferences did not record which exclusions came from the text field.
        // Preserve unbound external paths even if another disk is present at upgrade.
        if !c.contains(.pathExclusions) {
            for path in exclusions where path.hasPrefix("/Volumes/") && locations[path] == nil {
                pathExclusions[path] = []
            }
        }
        excludeGitObjects = try c.decodeIfPresent(Bool.self, forKey: .excludeGitObjects) ?? defaults.excludeGitObjects
        excludeNodeModules = try c.decodeIfPresent(Bool.self, forKey: .excludeNodeModules) ?? defaults.excludeNodeModules
        excludeBuildOutput = try c.decodeIfPresent(Bool.self, forKey: .excludeBuildOutput) ?? defaults.excludeBuildOutput
        excludeSystemFolders = try c.decodeIfPresent(Bool.self, forKey: .excludeSystemFolders) ?? defaults.excludeSystemFolders
        content = try c.decodeIfPresent(Bool.self, forKey: .content) ?? defaults.content
        selectedContentRoots = try c.decodeIfPresent([String].self, forKey: .selectedContentRoots)
        freezeContentRoots()
    }

    /// Compare only inputs that can affect this table. Device numbers are checked
    /// independently for each root, and a reused mount point must match its volume ID.
    func snapshotKey(for root: String) -> Self {
        func intersects(_ path: String) -> Bool {
            FilePath.contains(path: path, in: root) || FilePath.contains(path: root, in: path)
        }
        var key = self
        key.locations = [:]
        key.pathExclusions = [:]
        key.roots = [root]
        key.contentRoots = content ? contentRoots.filter(intersects) : []
        key.exclusions = exclusions.filter(intersects)
        key.policy?.volumes.removeAll { !FilePath.contains(path: root, in: $0.path) }
        key.policy?.allowed = policy?.allowed.filter { intersects($0.key) } ?? [:]
        key.policy?.contentOnly = policy?.contentOnly?.contains(root) == true ? [root] : nil
        key.policy?.manual.removeAll { !intersects($0) }
        key.policy?.devices = policy?.devices.filter { $0.key == root } ?? [:]
        key.policy?.boundaries.removeAll { !intersects($0) }
        return key
    }

    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let library = home + "/Library"
    /// In the Library, what people keep there themselves: cloud drives (iCloud Drive, and Dropbox, Google Drive or
    /// OneDrive through File Provider). Everything else in it is the system's and apps' own.
    static let libraryKept: Set<String> = ["CloudStorage", "Mobile Documents"]
    /// Shown in Settings.
    public static let systemFolders = ["~/Library (except cloud drives)", "~/.Trash"]
    /// Whether `path` is in one of `systemFolders`. A root chosen inside one is indexed all the same.
    func inSystemFolder(_ path: String, selectedRoots: [String]? = nil) -> Bool {
        guard excludeSystemFolders else { return false }
        return Self.inSystemFolder(path, home: policy?.home ?? Self.home, roots: selectedRoots ?? policy?.manual ?? roots)
    }

    static func inSystemFolder(_ path: String, home: String, roots: [String]) -> Bool {
        let library = home + "/Library"
        if FilePath.contains(path: path, in: home + "/.Trash") {
            return !roots.contains { FilePath.contains(path: $0, in: home + "/.Trash") }
        }
        guard path.hasPrefix(library + "/") else { return false }
        let name = path.dropFirst(library.count + 1).prefix { $0 != "/" }
        let folder = library + "/" + name
        return !Self.libraryKept.contains(String(name)) && !roots.contains { FilePath.contains(path: $0, in: folder) }
    }
}

/// All mutation is serialized; immutable snapshots can be scanned on any query thread. Cancellation is synchronous.
public final class SearchIndex: @unchecked Sendable {
    public static let shared: SearchIndex = {
        let env = ProcessInfo.processInfo.environment
        // UI tests opt in explicitly, keeping both snapshots and defaults away from the user's index.
        if let suite = TestEnvironment.defaultsSuite.value(in: env), let path = TestEnvironment.testIndexDirectory.value(in: env),
            let defaults = UserDefaults(suiteName: suite)
        {
            return SearchIndex(directory: URL(fileURLWithPath: path), defaults: defaults)
        }
        return SearchIndex()
    }()
    public static let changed = Notification.Name("PorpoiseIndexChanged")
    public struct Status: Sendable {
        #if PORPOISE_TEST_HOOKS
        // Unlike updated, this survives subsequent watcher publications.
        var restoredRoots = Set<String>()
        #endif
        public var count = 0
        public var updated: Date?
        public var building = false
        public var message = "Index off"
        public var warning: String?
        public var pendingChanges = 0
        var availability = IndexAvailability()
        public var awaitingPermission: [String] { availability.drives }
        public var inactiveSelections: [String] { availability.inactive }
    }
    // Shared by snapshots of the same immutable table. Filename-only use,
    // restores and unrelated roots pay no per-body allocation.
    private final class BodyLookup {
        private let lock = NSLock()
        private var cached: ContentSearch.Buckets?

        func buckets(_ table: NameIndex, cancelled: () -> Bool) -> ContentSearch.Buckets? {
            if let existing = lock.withLock({ cached }) { return existing }
            guard let built = ContentSearch.Buckets(table, cancelled: cancelled) else { return nil }
            lock.withLock { cached = built }
            return built
        }
    }

    private struct Chunk {
        var path: String
        let table: NameIndex
        var shadowed = 0
        var file = UUID().uuidString + ".idx"
        var lookup = BodyLookup()
    }
    private struct Root {
        var path: String
        let base: NameIndex
        var patches: [Chunk] = []
        var holes: [String] = []
        var file = UUID().uuidString + ".idx"
        let lookup = BodyLookup()
    }
    private struct Manifest: Codable {
        /// Raised when what an index holds for the same configuration changes: an older snapshot is built again.
        /// 2: build output and system folders excluded (none before 0.8.6).
        /// 6: retain placeholder names and record gaps for unmaterialized folders.
        /// 7: explicit content selections and bounded text-only postings.
        /// 8: versioned postings and sparse content-only trees.
        static let current = 8
        var version: Int? = Manifest.current
        var configuration: IndexConfiguration
        var eventID: UInt64
        var updated: Date
        var roots: [RootFile]
    }
    private struct RootFile: Codable {
        var path: String
        var base: String
        var patches: [PatchFile]
        var holes: [String]
    }
    private struct PatchFile: Codable { var path: String; var file: String; var shadowed: Int }
    /// Reported changes not applied yet. Always changed where it is stored (`pendingBuild?.add(…)`): a copy taken
    /// first (`if var pending = pendingBuild`) shares the set with the stored one, so adding to it copied the whole set
    /// on every batch, and a long stream of changes cost more for each new one (v0.8.5).
    struct Changes {
        var generation: Int
        var paths = Set<String>()
        var event: UInt64 = 0
        /// Past this many paths they are replaced by their folders (see `fold`), keeping a long stream's memory bounded.
        private(set) var foldAt = Changes.foldLimit
        static let foldLimit = 4096
        init(generation: Int) { self.generation = generation }
        mutating func add(_ new: [String], event: UInt64, roots: [String]) {
            self.event = max(self.event, event)
            paths.formUnion(new)
            if paths.count > foldAt { fold(roots: roots) }
        }
        /// Each path becomes the folder holding it, walked again whole when the changes are applied, as an update
        /// does with many changes anyway. Only a folder inside a root: never the root, for what changed directly in it.
        /// The next fold waits until the set has doubled, so folding costs a constant amount per change even when it
        /// cannot shrink the set.
        mutating func fold(roots: [String]) {
            paths = Set(
                paths.map { p in
                    guard let slash = p.lastIndex(of: "/") else { return p }
                    let folder = String(p[..<slash])
                    return roots.contains { folder != $0 && FilePath.contains(path: folder, in: $0) } ? folder : p
                })
            foldAt = max(Changes.foldLimit, paths.count * 2)
        }
    }
    // A process-wide limit, rather than one pool per SearchIndex. Control queues never wait for these jobs.
    // One crawl at a time, on a serial queue of its own: such a queue always gets a thread. On the shared pool, utility
    // work got none while other work kept every core busy, and crawls stayed queued (CI's 3-core runner). Idle walks may recruit one helper.
    // Each work item drains its own autorelease pool: a serial queue kept busy by a changing tree never returns its
    // thread to the pool, and the URLs, paths and file caches Foundation autoreleases piled up (2.5 GB in 8 minutes).
    // Held: see below.
    private static let crawlThread = DispatchQueue(label: "app.porpoise.index-crawls", qos: .utility, autoreleaseFrequency: .workItem)
    private static let crawlers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.porpoise.index-crawls"
        queue.maxConcurrentOperationCount = 1
        queue.underlyingQueue = crawlThread  // unowned(unsafe): the static above keeps it alive
        return queue
    }()
    // Disk Arbitration and metadata probes can stall on a spinning-up drive.
    // Order discovery separately so watcher callbacks and shutdown remain responsive.
    // Owned by the serial discovery queue. Never serialize live access.
    private var panelSelections = [FilenameGrant]()
    private var scopedAccess = [FilenameGrant.Access]()
    private let discovery = DispatchQueue(label: "app.porpoise.index-discovery", qos: .utility, autoreleaseFrequency: .workItem)
    private let queue = DispatchQueue(label: "app.porpoise.index", qos: .utility, autoreleaseFrequency: .workItem)
    /// Snapshot files known to be in `directory`: saving writes only new ones and removes only those it replaced,
    /// instead of checking and listing every file of the index on every update.
    private var savedFiles: Set<String>?
    private let crawlQueue: OperationQueue
    private var pendingBuild: Changes?
    /// Changes reported while an update was waiting or running, applied together by the next one: a busy tree
    /// reports changes many times a second, and each update walks the changed folders again and saves the index.
    private var queuedChanges: Changes?
    /// How long reported changes wait to be applied together.
    var updateDelay: TimeInterval = 0.25
    private let lock = NSLock()
    private var current = IndexConfiguration()
    private var active = IndexConfiguration()
    // Copy closures under the lock and invoke them outside it. A nil discovery source
    // differs from an injected empty list (the last fixture disk disconnected).
    private var _systemDiscovery: Bool = false
    private var systemDiscovery: Bool {
        lock.withLock { _systemDiscovery }
    }
    private var _fixtureHome: String?
    var fixtureHome: String? {
        get { lock.withLock { _fixtureHome } }
        set { lock.withLock { _fixtureHome = newValue } }
    }
    private var _fixtureFullDiskAccess: Bool = false
    var fixtureFullDiskAccess: Bool {
        get { lock.withLock { _fixtureFullDiskAccess } }
        set { lock.withLock { _fixtureFullDiskAccess = newValue } }
    }
    private var _discoverVolumes: (() -> [LocalVolume])?
    var discoverVolumes: (() -> [LocalVolume])? {
        get { lock.withLock { _discoverVolumes } }
        set { lock.withLock { _discoverVolumes = newValue } }
    }
    private var _load: () -> IndexLoad = { .idle }
    var load: () -> IndexLoad {
        get { lock.withLock { _load } }
        set { lock.withLock { _load = newValue } }
    }
    private var _crawlActivity: (Int, Int) -> Void = { _, _ in }
    var crawlActivity: (Int, Int) -> Void {
        get { lock.withLock { _crawlActivity } }
        set { lock.withLock { _crawlActivity = newValue } }
    }
    private var _fixturePlaceholders: Set<String> = []
    var fixturePlaceholders: Set<String> {
        get { lock.withLock { _fixturePlaceholders } }
        set { lock.withLock { _fixturePlaceholders = newValue } }
    }
    private var state = Status()
    private var roots: [Root] = []
    private var absentAtActivation = Set<String>()
    private var readyDuringBuild = Set<String>()
    private var checkingMounts = Set<String>()
    private var mountRequest = 0
    private var contentEpoch = 0
    private var mountEpochs = [String: Int]()
    private var revision = 0
    private var eventID: UInt64 = 0
    var currentEventID: () -> UInt64 = { IndexEvents.currentEventID }
    private var events: (any IndexEventWatching)?
    /// A watcher is owned for its subscription lifetime. Tests may supply explicit events without kernel coalescing.
    var makeEvents: ([String], UInt64, [String], @escaping ([String], UInt64, Bool) -> Void) -> any IndexEventWatching = {
        roots, since, excluding, callback in IndexEvents(roots: roots, since: since, excluding: excluding, callback: callback)
    }
    private let directory: URL
    private let storagePath: String
    private let defaults: UserDefaults
    public convenience init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.init(directory: directory, defaults: defaults, crawlQueue: Self.crawlers)
    }
    init(directory: URL?, defaults: UserDefaults, crawlQueue: OperationQueue) {
        self.crawlQueue = crawlQueue
        self.defaults = defaults
        self.directory = directory ?? Settings.supportFolder.appendingPathComponent("SearchIndex", isDirectory: true)
        storagePath = FilePath.canonical(self.directory.path)
        if let saved = defaults.object(forKey: "searchIndex.configuration") {
            if let data = saved as? Data, let c = try? JSONDecoder().decode(IndexConfiguration.self, from: data),
                c.policy == nil, (c.roots + c.contentRoots + c.exclusions).allSatisfy(Self.validPath),
                c.grants.allSatisfy({ grant in
                    Self.validPath(grant.path) && !grant.location.id.isEmpty
                        && (grant.location.suffix.isEmpty
                            || (Self.validPath(grant.location.suffix)
                                && grant.path.hasSuffix(grant.location.suffix)))
                }),
                c.pathExclusions.allSatisfy({ path, bindings in
                    c.exclusions.contains(path)
                        && bindings.allSatisfy {
                            !$0.id.isEmpty && ($0.suffix.isEmpty || Self.validPath($0.suffix))
                        }
                }),
                c.locations.allSatisfy({ path, location in
                    (c.roots.contains(path) || c.contentRoots.contains(path) || c.exclusions.contains(path)) && !location.id.isEmpty
                        && (location.suffix.isEmpty || Self.validPath(location.suffix))
                })
            {
                current = c
            }
        } else {
            current.enabled = true
            current.automaticLocalVolumes = true
        }
    }
    // Validate without resolving links or touching a disconnected volume. Dot components could
    // otherwise bypass a component-boundary exclusion when processing a single leaf update.
    fileprivate static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && !path.contains("//")
            && !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }
    public var configuration: IndexConfiguration { lock.withLock { current } }
    public var status: Status {
        lock.withLock {
            var result = state
            if !checkingMounts.isEmpty { result.building = true }
            return result
        }
    }

    private func readyRoots() -> [Root] {
        roots.filter { root in
            (!state.building || readyDuringBuild.contains(root.path))
                && !checkingMounts.contains {
                    FilePath.contains(path: root.path, in: $0) || FilePath.contains(path: $0, in: root.path)
                }
        }
    }
    public var statusText: String {
        let s = status
        let hint = s.awaitingPermission.isEmpty ? "" : " · Some drives need access in Settings → Advanced → Allow Indexing"
        if s.building { return "Index building…" + hint }
        guard let updated = s.updated else { return s.message + hint }
        return "Index: \(FileFormat.count(s.count)) items, updated \(max(0, Int(Date().timeIntervalSince(updated))))s ago"
            + (s.warning.map { " · " + $0 } ?? "") + hint
    }
    // A parent walk stops at each boundary. Require the complete set of
    // contributing tables before scanning any of them, including during rebuilds.
    private func coveringRoots(
        _ path: String, config: IndexConfiguration, snapshot: [Root],
        absent: (String) -> Bool
    ) -> (tables: [Root], gaps: [String])? {
        guard config.enabled, let policy = config.policy, !excluded(path, config: config),
            let owner = policy.owner(path, roots: config.roots),
            policy.contentOnly?.contains(owner) != true,
            let gaps = policy.uncoveredFolders(below: path, config: config, absent: absent)
        else { return nil }
        var result = [Root]()
        for required in config.roots where required == owner || FilePath.contains(path: required, in: path) {
            if policy.contentOnly?.contains(required) == true { continue }
            guard let root = snapshot.first(where: { $0.path == required }),
                !root.holes.contains(where: { FilePath.contains(path: $0, in: path) || FilePath.contains(path: path, in: $0) })
            else { return nil }
            result.append(root)
        }
        return (result, gaps)
    }

    /// Cheap UI hint. The worker rechecks absent folders and validates devices and grants.
    public func hasReadySnapshot(for scope: URL) -> Bool {
        lock.withLock {
            coveringRoots(scope.path, config: active, snapshot: readyRoots(), absent: absentAtActivation.contains)?.gaps.isEmpty == true
        }
    }
    public enum Startup: Sendable {
        case application, fixtures, inert

        public static var current: Self {
            mode(
                testing: Settings.isTesting || Bundle.main.bundlePath.hasSuffix(".xctest")
                    || ProcessInfo.processInfo.processName.contains("xctest"), bridge: TestEnvironment.bridge.isSet,
                suite: TestEnvironment.defaultsSuite.isSet, directory: TestEnvironment.testIndexDirectory.isSet)
        }

        static func mode(testing: Bool, bridge: Bool, suite: Bool, directory: Bool) -> Self {
            guard testing || bridge || suite || directory else { return .application }
            return suite && directory ? .fixtures : .inert
        }
    }

    public func startFixtureIndex() {
        guard !configuration.roots.isEmpty || !configuration.contentRoots.isEmpty else { return }
        start()
    }

    /// Only the application opts into hardware discovery. A standalone service has no implicit test roots.
    public func startApplicationIndex() {
        guard Startup.current == .application else { return }
        lock.withLock {
            _systemDiscovery = true
            _load = IndexLoad.monitor()
        }
        start()
    }

    /// The open panel establishes the user intent. Capture the volume and folder
    /// on the discovery queue, then merge into the latest settings on the UI thread.
    public func allowIndexing(_ url: URL, manual: Bool = false, completion: @escaping (Bool) -> Void) {
        captureGrant(url, manual: manual, contentOnly: false, completion: completion)
    }

    public func allowContentIndexing(_ url: URL, completion: @escaping (Bool) -> Void) {
        captureGrant(url, manual: true, contentOnly: true, completion: completion)
    }

    private func captureGrant(_ url: URL, manual: Bool, contentOnly: Bool, completion: @escaping (Bool) -> Void) {
        discovery.async { [self] in
            if manual && !contentOnly && systemDiscovery && MountTable.isNetwork(url.path) {
                DispatchQueue.main.async { [self] in
                    var choice = configuration
                    choice.addFolders([url], to: \.roots)
                    configure(choice)
                    completion(true)
                }
                return
            }
            var request = configuration
            if contentOnly { request.contentRoots.append(url.path) } else { request.roots.append(url.path) }
            var mounts = [String]()
            let volumes =
                systemDiscovery
                ? LocalIndexPolicy.discover(request, boundaries: &mounts)
                : (discoverVolumes?() ?? []).map { volume -> LocalVolume in
                    LocalVolume(
                        path: FilePath.canonical(volume.path), id: volume.id,
                        removable: volume.removable)
                }
            // Resolve picker choices on the discovery queue. Only startup
            // folders can be stored unbound. Never resolve a symlink into
            // permission for its target.
            var selection = url
            var selectedInode: UInt64?
            if contentOnly {
                let physical = ContentScanner.physicalPath(url.path)
                var info = stat()
                guard url.isFileURL, !systemDiscovery || !MountTable.isNetwork(physical),
                    fstatat(AT_FDCWD, physical, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                    info.st_mode & S_IFMT == S_IFDIR, info.st_flags & LocalIndexPolicy.dataless == 0,
                    let path = FilePath.existing(physical)
                else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
                // A picker can return the data-volume spelling of a firmlink.
                // Accept the mount-table spelling only for the same directory.
                let data = "/System/Volumes/Data"
                let resolved = path.hasPrefix(data + "/Volumes/") ? String(path.dropFirst(data.count)) : path
                var target = stat()
                guard fstatat(AT_FDCWD, resolved, &target, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                    target.st_dev == info.st_dev, target.st_ino == info.st_ino
                else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
                selectedInode = UInt64(info.st_ino)
                let owner = volumes.filter { FilePath.contains(path: resolved, in: $0.path) }
                    .max { $0.path.count < $1.path.count }
                if owner?.removable != true && (!systemDiscovery || (!resolved.hasPrefix("/Volumes/") && MountTable.mountPoint(of: resolved) == "/"))
                {
                    DispatchQueue.main.async { [self] in
                        var choice = configuration
                        choice.addFolders([url], to: \.contentRoots)
                        configure(choice)
                        completion(true)
                    }
                    return
                }
                if resolved != url.path { selection = URL(fileURLWithPath: resolved, isDirectory: true) }
            }
            let grant = FilenameGrant(selection, volumes: volumes, system: systemDiscovery, manual: manual, contentOnly: contentOnly)
            let verified = !contentOnly || (grant?.path == selection.path && grant?.inode == selectedInode)
            DispatchQueue.main.async { [self] in
                guard let grant, verified else {
                    completion(false)
                    return
                }
                // Order the session permission immediately before its configuration,
                // even when a panel returns several folders.
                if systemDiscovery {
                    discovery.async { [self] in
                        panelSelections.removeAll { $0.location == grant.location && $0.manual == manual && $0.contentOnly == grant.contentOnly }
                        panelSelections.append(grant)
                    }
                }
                var choice = configuration
                if manual {
                    if contentOnly {
                        // The panel and saved selection can use different Darwin
                        // temporary-directory aliases. Keep one removable choice.
                        choice.contentRoots.removeAll {
                            $0 != grant.path && ContentScanner.physicalPath($0) == grant.path
                        }
                        if !choice.contentRoots.contains(grant.path) { choice.contentRoots.append(grant.path) }
                    } else if !choice.roots.contains(grant.path) {
                        choice.roots.append(grant.path)
                    }
                    choice.locations[grant.path] = grant.location
                }
                choice.grants.removeAll { $0.location == grant.location && $0.manual == manual && $0.contentOnly == grant.contentOnly }
                choice.grants.append(grant)
                configure(choice)
                completion(true)
            }
        }
    }

    public func mountsChanged(paths: [String] = []) {
        guard systemDiscovery || discoverVolumes != nil else { return }
        let request = lock.withLock { () -> Int in
            mountRequest += 1
            let changed = paths.isEmpty ? ["/"] : paths.map(ContentScanner.physicalPath)
            checkingMounts.formUnion(changed)
            for path in changed { mountEpochs[path] = mountRequest }
            // Bound history even when many different disks cycle through.
            if changed.contains("/") || mountEpochs.count > 128 {
                contentEpoch = mountRequest
                mountEpochs.removeAll()
            }
            return mountRequest
        }
        discovery.async { [self] in
            guard lock.withLock({ request == mountRequest }) else { return }
            var choice = configuration
            var pending = IndexAvailability()
            let selected = choice.enabled ? resolve(&choice, availability: &pending) : IndexConfiguration()
            queue.sync { applyMounts(choice, selected: selected, request: request, pending: pending) }
        }
    }

    private func applyMounts(_ choice: IndexConfiguration, selected: IndexConfiguration, request: Int, pending: IndexAvailability) {
        let generation = lock.withLock { () -> Int? in
            guard request == mountRequest else { return nil }
            checkingMounts.removeAll()
            guard choice.enabled else { return nil }
            state.availability = pending
            // A previously offline exclusion may have acquired an identity even
            // when this mount adds no crawl roots.
            if choice != current { current = choice; saveConfiguration(choice) }
            guard
                active.roots != selected.roots
                    || selected.roots.contains(where: {
                        active.snapshotKey(for: $0) != selected.snapshotKey(for: $0)
                    })
            else { return nil }
            revision += 1
            roots = readyRoots().filter {
                selected.roots.contains($0.path) && active.snapshotKey(for: $0.path) == selected.snapshotKey(for: $0.path)
            }
            readyDuringBuild = Set(roots.map(\.path))
            state.building = true
            return revision
        }
        guard let generation else { notify(); return }
        events = nil
        pendingBuild = nil
        queuedChanges = nil
        activate(choice, selected: selected, generation: generation, rebuild: false, pending: pending, retained: lock.withLock { roots })
    }

    public func start() {
        let config = configuration
        guard systemDiscovery || discoverVolumes != nil || (!config.roots.isEmpty || !config.contentRoots.isEmpty) else { return }
        configure(config, rebuild: false)
    }
    public func configure(_ proposed: IndexConfiguration, rebuild: Bool = false) {
        // Standalone manual clients expect the normalized selection synchronously. With
        // discovery, keep the original choices until we know the actual mount boundaries.
        var selection = proposed
        selection.freezeContentRoots()
        selection.grants.removeAll { !$0.retained(in: proposed) }
        let choices = Set(selection.roots + selection.contentRoots + selection.exclusions)
        selection.pathExclusions = selection.pathExclusions.filter { proposed.exclusions.contains($0.key) }
        selection.locations = selection.locations.filter { choices.contains($0.key) }
        if selection.enabled, !systemDiscovery, discoverVolumes == nil, !selection.automaticLocalVolumes,
            selection.locations.isEmpty, !selection.roots.isEmpty
        {
            let paths = Set(selection.roots.map(FilePath.canonical)).sorted()
            selection.roots = paths.filter { path in
                !paths.contains { parent in
                    guard parent != path, FilePath.contains(path: path, in: parent) else { return false }
                    var childInfo = stat(), parentInfo = stat()
                    return stat(path, &childInfo) == 0 && stat(parent, &parentInfo) == 0 && childInfo.st_dev == parentInfo.st_dev
                }
            }
        }
        let proposed = selection
        let retiringContent = configuration.content && !selection.content
        let generation = lock.withLock { () -> Int in
            mountRequest += 1
            contentEpoch = mountRequest
            mountEpochs.removeAll()
            checkingMounts.removeAll()
            readyDuringBuild.removeAll()
            current = proposed
            revision += 1
            roots = []
            active = IndexConfiguration()
            state = Status()
            state.building = proposed.enabled && proposed.hasSources
            state.message = state.building ? "Index queued" : (proposed.enabled ? "Select folders to index" : "Index off")
            saveConfiguration(proposed)
            return revision
        }
        queue.async { [self] in
            // After resolving aliases and remounts, activate evicts only tables
            // whose snapshot keys changed, before scheduling any crawls.
            guard valid(generation) else { return }
            events = nil
            pendingBuild = nil
            queuedChanges = nil
            savedFiles = nil
            guard proposed.enabled && proposed.hasSources else {
                // Standalone clients stop watching by resetting to the empty configuration.
                // Keep their durable event cursor for offline replay on the next start.
                if retiringContent || systemDiscovery || discoverVolumes != nil || proposed != IndexConfiguration() { discardSnapshot() }
                notify()
                return
            }
        }
        if !proposed.enabled || !proposed.hasSources {
            discovery.async { [self] in
                scopedAccess.removeAll()
                panelSelections.removeAll { !proposed.grants.contains($0) }
            }
        }
        if proposed.enabled && proposed.hasSources {
            discovery.async { [self] in
                guard valid(generation) else { return }
                var choice = proposed
                var pending = IndexAvailability()
                let selected = resolve(&choice, availability: &pending)
                queue.sync { activate(choice, selected: selected, generation: generation, rebuild: rebuild, pending: pending) }
            }
        }
        notify()
    }

    private func resolve(_ choice: inout IndexConfiguration, availability: inout IndexAvailability) -> IndexConfiguration {
        let (systemDiscovery, discoverVolumes, fixtureHome, fixtureFullDiskAccess) = lock.withLock {
            (_systemDiscovery, _discoverVolumes, _fixtureHome, _fixtureFullDiskAccess)
        }
        var mounts = [String]()
        let volumes = systemDiscovery ? LocalIndexPolicy.discover(choice, boundaries: &mounts) : (discoverVolumes?() ?? [])
        let home =
            systemDiscovery && MountTable.mountPoint(of: IndexConfiguration.home) == "/" && !MountTable.isNetwork(IndexConfiguration.home)
            ? FilePath.canonical(IndexConfiguration.home) : fixtureHome.map(FilePath.canonical) ?? IndexConfiguration.home
        var leases = [FilenameGrant.Access]()
        var resolved = LocalIndexPolicy.resolve(
            &choice, discovered: volumes, mounts: mounts, system: systemDiscovery,
            home: home, fullDiskAccess: systemDiscovery ? PrivacyAccess.hasFullDiskAccess : fixtureFullDiskAccess,
            availability: &availability, isNetwork: { systemDiscovery && MountTable.isNetwork($0) },
            authorized: { grant, path in
                if !systemDiscovery { return true }  // Simulated persistent picker permission.
                if grant.scoped == true, let data = grant.bookmark,
                    let access = FilenameGrant.Access(data, expected: path)
                {
                    leases.append(access)
                    return true
                }
                return self.panelSelections.contains(grant)
            })
        scopedAccess = leases.filter { resolved.policy?.allowed[$0.url.path] != nil }
        panelSelections.removeAll { !choice.grants.contains($0) }
        // Unusable legacy text belongs only in preferences, never in the manifest.
        resolved.inactiveRoots = []
        resolved.inactiveExclusions = []
        let filters = resolved
        resolved.roots.removeAll { excluded($0, config: filters) }
        return resolved
    }

    private func activate(
        _ choice: IndexConfiguration, selected: IndexConfiguration, generation: Int, rebuild: Bool, pending: IndexAvailability,
        retained: [Root]? = nil
    ) {
        var absent = Set<String>()
        if let policy = selected.policy, policy.owner(policy.home, roots: selected.roots) != nil {
            absent = Set(policy.protected.filter(LocalIndexPolicy.absent))
        }
        guard
            lock.withLock({ () -> Bool in
                guard revision == generation else { return false }
                if choice != current { current = choice; saveConfiguration(choice) }
                absentAtActivation = absent
                active = selected
                if selected.roots.isEmpty {
                    state = Status()
                    state.message = "No accessible folders selected"
                    if !selected.automaticLocalVolumes && (!choice.roots.isEmpty || !choice.contentRoots.isEmpty) { state.updated = Date() }
                }
                state.availability = pending
                return true
            })
        else { return }
        guard !selected.roots.isEmpty else {
            if systemDiscovery || discoverVolumes != nil || !choice.roots.isEmpty || !choice.contentRoots.isEmpty || rebuild { discardSnapshot() }
            notify()
            return
        }
        startupMessage("Index loading snapshot", generation: generation)
        var loaded = retained ?? []
        var updated = Date()
        var needsCheckpoint = true
        if retained == nil, !rebuild,
            let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))),
            manifest.version == Manifest.current || ((manifest.version == 6 || manifest.version == 7) && !manifest.configuration.content)
        {
            for root in manifest.roots
            where selected.roots.contains(root.path)
                && manifest.configuration.snapshotKey(for: root.path) == selected.snapshotKey(for: root.path)
                && !loaded.contains(where: { $0.path == root.path })
            {
                do {
                    loaded.append(
                        Root(
                            path: root.path, base: try read(root.base),
                            patches: try root.patches.map { Chunk(path: $0.path, table: try read($0.file), shadowed: $0.shadowed, file: $0.file) },
                            holes: root.holes, file: root.base))
                } catch { continue }  // A corrupt table invalidates only its root.
            }
            needsCheckpoint = manifest.configuration != selected || loaded.count != manifest.roots.count
            updated = manifest.updated
            eventID = manifest.eventID
        }
        guard valid(generation) else { return }
        let reusable = Set(loaded.map(\.path))
        #if PORPOISE_TEST_HOOKS
        lock.withLock {
            if revision == generation { state.restoredRoots = retained == nil ? reusable : [] }
        }
        #endif
        let missing = selected.roots.filter { !reusable.contains($0) }
        if loaded.isEmpty {
            discardSnapshot()
            eventID = currentEventID()
        } else {
            // Evict invalidated tables before a potentially long or paused crawl.
            if needsCheckpoint { persist(selected, snapshot: loaded) }
            lock.withLock { if revision == generation { readyDuringBuild = reusable } }
        }
        startupMessage("Index starting watcher", generation: generation)
        guard watch(selected, generation: generation) else { return }  // Start before crawling so changes during the walk are replayed.
        if !loaded.isEmpty {
            guard publish(loaded, updated: updated, generation: generation, building: !missing.isEmpty) else { return }
            notify()
            if missing.isEmpty { return }
        }
        startupMessage("Index queued for crawl", generation: generation)
        pendingBuild = Changes(generation: generation)
        var built = loaded
        let crawlLock = NSLock(), group = DispatchGroup()
        for path in missing {
            group.enter()
            crawlQueue.addOperation { [self] in
                defer { group.leave() }
                guard valid(generation) else { return }
                startupMessage("Index crawling", generation: generation)
                let result = crawl(path, config: selected, generation: generation)
                if result.table.count > 0 { crawlLock.withLock { built.append(Root(path: path, base: result.table, holes: result.holes)) } }
            }
        }
        group.notify(queue: queue) { [self] in
            guard valid(generation), let pending = pendingBuild, pending.generation == generation else { return }
            pendingBuild = nil
            let snapshot = crawlLock.withLock { built.sorted { $0.path < $1.path } }
            // Keep fallback active until changes received during the crawl have also been applied.
            guard publish(snapshot, updated: Date(), generation: generation, building: !pending.paths.isEmpty) else { return }
            if pending.paths.isEmpty {
                eventID = max(eventID, pending.event)
                persist(selected, snapshot: snapshot); notify()
            } else {
                refresh(Array(pending.paths), event: pending.event, config: selected, generation: generation)
            }
        }
    }
    private func saveConfiguration(_ config: IndexConfiguration) {
        if let data = try? JSONEncoder().encode(config) { defaults.set(data, forKey: "searchIndex.configuration") }
    }

    private func discardSnapshot() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name == "manifest.json" || name.hasSuffix(".idx") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        savedFiles = nil
    }

    private func startupMessage(_ message: String, generation: Int) {
        lock.withLock {
            if revision == generation { state.message = message }
        }
    }
    private func publish(_ snapshot: [Root], updated: Date, generation: Int, building: Bool = false) -> Bool {
        lock.withLock {
            guard revision == generation else { return false }
            roots = snapshot; state.building = building; state.updated = updated
            if !building { state.pendingChanges = 0 }
            state.count = snapshot.reduce(0) { $0 + $1.base.count + $1.patches.reduce(0) { $0 + $1.table.count - $1.shadowed } }
            state.warning = snapshot.contains { !$0.holes.isEmpty } ? "Some folders unreadable; regular search used for those scopes" : nil
            return true
        }
    }
    private func valid(_ generation: Int) -> Bool { lock.withLock { revision == generation } }
    private func read(_ file: String) throws -> NameIndex {
        guard !file.contains("/"), file.hasSuffix(".idx") else { throw NameIndex.Corrupt.snapshot }
        return try NameIndex(encoded: Data(contentsOf: directory.appendingPathComponent(file), options: .mappedIfSafe))
    }
    private static func sameVolume(_ a: String, _ b: String, device: dev_t?) -> Bool {
        var left = stat(), right = stat()
        guard stat(a, &left) == 0, left.st_dev == device else { return false }
        return a.utf8.elementsEqual(b.utf8) || (stat(b, &right) == 0 && left.st_dev == right.st_dev)
    }
    private func excluded(_ path: String, config: IndexConfiguration, generated: GeneratedPathExclusions? = nil) -> Bool {
        let generated =
            generated
            ?? GeneratedPathExclusions(
                gitObjects: config.excludeGitObjects, nodeModules: config.excludeNodeModules, buildOutput: config.excludeBuildOutput)
        if FilePath.contains(path: path, in: storagePath) || config.exclusions.contains(where: { FilePath.contains(path: path, in: $0) })
            || generated.matches(path)
        {
            return true
        }
        // A separate body table may enter its own protected tree. Never
        // promote that choice to a manual permission for the filename walk.
        if let policy = config.policy, let roots = policy.contentOnly,
            policy.owner(path, roots: roots) != nil
        {
            return config.inSystemFolder(path, selectedRoots: config.contentRoots)
        }
        return config.policy?.skip(path) == true || config.inSystemFolder(path)
    }
    private func crawl(_ path: String, config: IndexConfiguration, generation: Int) -> (table: NameIndex, holes: [String]) {
        let generated = GeneratedPathExclusions(
            gitObjects: config.excludeGitObjects, nodeModules: config.excludeNodeModules, buildOutput: config.excludeBuildOutput)
        guard let policy = config.policy, let root = policy.owner(path, roots: config.roots),
            !excluded(path, config: config, generated: generated), policy.stillAccessible(root)
        else { return (NameIndex(), []) }
        var holes: [String] = []
        // One update can walk many folders: what Foundation autoreleases on the way goes after each.
        let table = autoreleasepool {
            IndexCrawler.crawl(
                path, exclusions: [], content: config.content, cancelled: { !self.valid(generation) },
                unreadable: { holes.append($0) },
                skip: { policy.crossesMount($0, from: root) || self.excluded($0, config: config, generated: generated) },
                budget: CrawlBudget(load: load, activity: crawlActivity), device: policy.devices[root],
                placeholders: fixturePlaceholders, contentOnly: policy.contentOnly?.contains(root) == true,
                contentAllowed: config.indexesContent)
        }
        return (table, holes)
    }
    private func watch(_ config: IndexConfiguration, generation: Int) -> Bool {
        // A stream exclusion covers every watched root beneath it, including
        // separately authorized subfolders. Never silence one of those roots.
        var candidates = [storagePath]
        if let policy = config.policy {
            let library = policy.home + "/Library"
            if policy.skip(library) || (config.excludeSystemFolders && !policy.isManual(library)) {
                candidates.append(library)
            }
            let trash = policy.home + "/.Trash"
            if excluded(trash, config: config) { candidates.append(trash) }
            candidates += config.exclusions + policy.protected.filter { policy.skip($0) }
        }
        var quiet = [String]()
        for path in candidates {
            guard config.roots.contains(where: { FilePath.contains(path: path, in: $0) }),
                !config.roots.contains(where: { FilePath.contains(path: $0, in: path) }),
                !quiet.contains(where: { FilePath.contains(path: path, in: $0) })
            else { continue }
            quiet.removeAll { FilePath.contains(path: $0, in: path) }
            quiet.append(path)
            if quiet.count == IndexEvents.exclusionLimit { break }
        }
        events = makeEvents(config.roots, eventID, quiet) { [weak self] paths, id, rescan in
            self?.queue.async { [weak self] in self?.enqueue(paths, event: id, rescan: rescan, config: config, generation: generation) }
        }
        guard events?.available == true else {
            lock.withLock {
                guard revision == generation else { return }
                roots = []; state = Status(); state.message = "Index watcher unavailable; using regular search"
            }
            notify(); return false
        }
        return true
    }
    /// Collects reported changes; the first schedules the update that applies them all.
    private func enqueue(_ paths: [String], event: UInt64, rescan: Bool, config: IndexConfiguration, generation: Int) {
        guard valid(generation) else { return }
        // Match Darwin's physical spelling without resolving a changed entry through symlinks or another mount.
        let paths = paths.map { path in
            path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        }
        // A subtree refresh already replaces every descendant. Expand only
        // reports above a watched root, never promote a leaf to its whole drive.
        var filtered = [String]()
        for path in paths where Self.validPath(path) && !excluded(path, config: config) {
            if config.policy?.owner(path, roots: config.roots) != nil { filtered.append(path) }
            if rescan {
                filtered += config.roots.filter { $0 != path && FilePath.contains(path: $0, in: path) }
            }
        }
        if pendingBuild?.generation == generation {
            return refresh(filtered, event: event, config: config, generation: generation)
        }
        if queuedChanges?.generation == generation {
            queuedChanges?.add(filtered, event: event, roots: config.roots)
            return
        }
        guard !filtered.isEmpty else { eventID = max(eventID, event); return }
        queuedChanges = Changes(generation: generation)
        queuedChanges?.add(filtered, event: event, roots: config.roots)
        queue.asyncAfter(deadline: .now() + updateDelay) { [weak self] in
            guard let self, let queued = self.queuedChanges, queued.generation == generation else { return }
            self.queuedChanges = nil
            self.refresh(Array(queued.paths), event: queued.event, config: config, generation: generation)
        }
    }
    /// Takes changes in as the watcher reports them, returning once they have been (tests).
    func receive(_ paths: [String], event: UInt64) {
        let (config, generation) = lock.withLock { (active, revision) }
        // Synchronous work runs on the calling thread, outside the queue's own autorelease pools.
        autoreleasepool { queue.sync { enqueue(paths, event: event, rescan: false, config: config, generation: generation) } }
    }
    /// How many changed paths wait for the next update (tests).
    var queuedPaths: Int { queue.sync { (queuedChanges?.paths.count ?? 0) + (pendingBuild == nil ? 0 : 1) } }
    private func refresh(_ paths: [String], event: UInt64, config: IndexConfiguration, generation: Int) {
        guard valid(generation) else { return }
        // Our manifest and snapshot writes must never feed back into the index.
        let paths = paths.filter {
            Self.validPath($0) && !excluded($0, config: config)
                && config.policy?.owner($0, roots: config.roots) != nil
        }
        if pendingBuild?.generation == generation {
            pendingBuild?.add(paths, event: event, roots: config.roots)
            if let pending = pendingBuild, pending.paths.count > 1024 {
                pendingBuild?.paths = Set(pending.paths.compactMap { config.policy?.owner($0, roots: config.roots) })
            }
            let count = pendingBuild?.paths.count ?? 0
            lock.withLock { if revision == generation { state.pendingChanges = count } }
            return
        }
        guard !paths.isEmpty else { eventID = max(eventID, event); return }
        pendingBuild = Changes(generation: generation)
        let before = lock.withLock { roots }
        crawlQueue.addOperation { [self] in
            guard valid(generation) else { return }
            let copy = applying(paths, to: before, config: config, generation: generation)
            queue.async { [self] in
                guard valid(generation), let pending = pendingBuild else { return }
                pendingBuild = nil
                let catchingUp = lock.withLock { state.building } && !pending.paths.isEmpty
                guard publish(copy, updated: Date(), generation: generation, building: catchingUp) else { return }
                eventID = max(eventID, event)
                if !pending.paths.isEmpty {
                    refresh(Array(pending.paths), event: pending.event, config: config, generation: generation)
                } else {
                    eventID = max(eventID, pending.event)
                    persist(config, snapshot: copy)
                }
                notify()
            }
        }
    }

    private func applying(_ paths: [String], to snapshot: [Root], config: IndexConfiguration, generation: Int) -> [Root] {
        let placeholders = fixturePlaceholders
        var copy = snapshot
        for r in copy.indices {
            let root = copy[r].path
            var touched = Set(
                paths.filter { config.policy?.owner($0, roots: config.roots) == root }
                    .map { Self.outsidePackages($0, root: root, device: config.policy?.devices[root], placeholders: placeholders) })
            if touched.isEmpty { continue }
            if touched.count > 64 {
                // Many changes: their folders instead, walked again whole. Never the root for what changed directly in
                // it (a settings file saved in the home folder): that would walk the whole tree again for one file.
                touched = Set(
                    touched.map { p in
                        let folder = (p as NSString).deletingLastPathComponent
                        return p == root || folder == root ? p : folder
                    })
            }
            if touched.contains(copy[r].path) {
                let result = crawl(copy[r].path, config: config, generation: generation)
                copy[r] = Root(path: copy[r].path, base: result.table, holes: result.holes)
                continue
            }
            // Patches never overlap. A change inside an existing patch re-walks that patch.
            touched = Set(touched.map { p in copy[r].patches.first(where: { FilePath.contains(path: p, in: $0.path) })?.path ?? p })
            let top = touched.filter { p in !touched.contains { $0 != p && FilePath.contains(path: p, in: $0) } }
            for path in top where !excluded(path, config: config) {
                let result = crawl(path, config: config, generation: generation)
                copy[r].holes.removeAll { FilePath.contains(path: $0, in: path) }
                copy[r].holes.append(contentsOf: result.holes)
                copy[r].patches.removeAll { FilePath.contains(path: $0.path, in: path) }
                // Empty table is a deletion tombstone.
                copy[r].patches.append(Chunk(path: path, table: result.table, shadowed: copy[r].base.countUnderPath(path)))
            }
            if copy[r].patches.count >= 1024 {
                let result = crawl(copy[r].path, config: config, generation: generation)
                copy[r] = Root(path: copy[r].path, base: result.table, holes: result.holes)
            }
        }
        return copy
    }
    /// A change inside a package is a change of the folder holding it: walked from there, the package stays one
    /// entry, as in a full crawl (a walk starting inside it would index its contents).
    private static func outsidePackages(_ path: String, root: String, device: dev_t?, placeholders: Set<String>) -> String {
        guard path != root, FilePath.contains(path: path, in: root) else { return path }
        var rootInfo = stat()
        guard !placeholders.contains(root), lstat(root, &rootInfo) == 0,
            rootInfo.st_flags & LocalIndexPolicy.dataless == 0
        else { return root }
        var folder = root
        for name in path.dropFirst(root.count).split(separator: "/") {
            let next = (folder as NSString).appendingPathComponent(String(name))
            var info = stat()
            guard lstat(next, &info) == 0 else { return next }
            if placeholders.contains(next) || info.st_dev != device || info.st_mode & S_IFMT == S_IFLNK
                || info.st_flags & LocalIndexPolicy.dataless != 0
            {
                return next
            }
            if info.st_mode & S_IFMT == S_IFDIR, (try? URL(fileURLWithPath: next).resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                return folder
            }
            folder = next
        }
        return path
    }
    private func persist(_ config: IndexConfiguration, snapshot: [Root]) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // The folder is listed once (the first save, or after a failed one): files left by an older index go then.
            var saved = try savedFiles ?? Set(FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".idx") })
            savedFiles = nil
            var files: [RootFile] = []
            for root in snapshot {
                let base = root.file
                if !saved.contains(base) {
                    try root.base.write(to: directory.appendingPathComponent(base))
                    saved.insert(base)
                }
                var patches: [PatchFile] = []
                for patch in root.patches {
                    let file = patch.file
                    if !saved.contains(file) {
                        try patch.table.write(to: directory.appendingPathComponent(file))
                        saved.insert(file)
                    }
                    patches.append(PatchFile(path: patch.path, file: file, shadowed: patch.shadowed))
                }
                files.append(RootFile(path: root.path, base: base, patches: patches, holes: root.holes))
            }
            let manifest = Manifest(configuration: config, eventID: eventID, updated: Date(), roots: files)
            try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
            let keep = Set(files.flatMap { [$0.base] + $0.patches.map(\.file) })
            for file in saved.subtracting(keep) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(file)) }
            savedFiles = keep
        } catch { lock.withLock { state.warning = "Index could not be saved: \(error.localizedDescription)" } }
    }
    private func notify() { DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: self) } }

    /// nil means uncovered/not ready: caller must retain fd/ripgrep/Spotlight fallback.
    public func search(
        _ text: String, scope: URL, contents: Bool = false, limit: Int = 5000,
        cancelled: () -> Bool = { false }
    ) -> (paths: [String], snippets: [String: String], error: String?)? {
        do { return search(try SearchSpec(text, contents: contents), scope: scope, limit: limit, cancelled: cancelled) } catch {
            return ([], [:], error.localizedDescription)
        }
    }

    public func search(
        _ spec: SearchSpec, scope: URL, limit: Int = 5000, cancelled: () -> Bool = { false }
    ) -> (paths: [String], snippets: [String: String], error: String?)? {
        guard let result = searchSnapshot(spec, scope: scope, limit: limit, cancelled: cancelled, allowSupplement: false)
        else { return nil }
        return (result.paths, result.snippets, result.error)
    }

    struct Supplement: Sendable {
        let folders: Set<String>
        let exclusions: [String]
        let configuration: IndexConfiguration
        let generated: GeneratedPathExclusions

        // The explicit walk can enter an unindexed folder, but should not
        // undo the user's system and build folder filters there.
        func skips(_ path: String) -> Bool {
            configuration.inSystemFolder(path) || generated.matches(path)
        }
    }

    // Only the explicit filename runner can consume a partial home snapshot.
    // Index-only clients continue to get nil whenever any folder is missing.
    func searchSnapshot(
        _ spec: SearchSpec, scope: URL, limit: Int, cancelled: () -> Bool, allowSupplement: Bool
    ) -> (paths: [String], snippets: [String: String], error: String?, supplement: Supplement?)? {
        let contents = spec.contents, text = spec.text, query = spec.query
        let (config, snapshot, generation) = lock.withLock { (active, readyRoots(), revision) }
        guard config.enabled, !snapshot.isEmpty else { return nil }
        let requested = scope.path
        if systemDiscovery && config.policy?.isManual(requested) != true && MountTable.isNetwork(requested) {
            return nil
        }
        let scope = FilePath.canonical(requested)
        guard let policy = config.policy,
            let (tables, gaps) = coveringRoots(scope, config: config, snapshot: snapshot, absent: LocalIndexPolicy.absent),
            gaps.isEmpty || (allowSupplement && !contents && scope == policy.home && config.automaticLocalVolumes),
            !contents || config.indexesContent(scope),
            tables.allSatisfy({ root in
                let path = FilePath.contains(path: scope, in: root.path) ? scope : root.path
                return (!contents || config.indexesContent(path)) && policy.stillAccessible(root.path)
                    && Self.sameVolume(path, root.path, device: policy.devices[root.path])
            })
        else { return nil }
        var found: [String] = [], snippets: [String: String] = [:]
        var seen: Set<String> = []
        for root in tables {
            if found.count >= limit || cancelled() { break }
            let excludedPaths = root.patches.map(\.path)
            let chunks = [Chunk(path: root.path, table: root.base, file: root.file)] + root.patches
            for (number, chunk) in chunks.enumerated() {
                let exclusions = number == 0 ? excludedPaths : []
                // Only a table containing the scope itself can lose a slot when
                // the scope is removed. Nested roots are valid results.
                let remaining = limit - found.count
                let includesScope = FilePath.contains(path: scope, in: chunk.path)
                let budget = includesScope && remaining < Int.max ? remaining + 1 : remaining
                let ids = matchingIDs(
                    in: chunk.table, query: query, scope: scope, limit: budget,
                    excluding: exclusions, cancelled: cancelled)
                // The folder searched is not one of its results, as in a folder walk.
                for id in ids {
                    let path = chunk.table.path(id)
                    if path != scope, seen.insert(path).inserted { found.append(path) }
                    if found.count == limit { break }
                }
                if found.count == limit { break }
                if contents {
                    // Bloom candidates are always verified against current bytes. Unindexed files are included.
                    for id in chunk.table.contentCandidates(text, scope: scope, cancelled: cancelled) {
                        if cancelled() { return ([], [:], nil, nil) }
                        let p = chunk.table.path(id)
                        guard valid(generation), config.indexesContent(p), !excluded(p, config: config),
                            readableFile(p, device: config.policy?.devices[root.path]),
                            !exclusions.contains(where: { FilePath.contains(path: p, in: $0) }), !seen.contains(p),
                            let value = IndexFileText.read(p, limit: 5_000_000),
                            let line = value.split(separator: "\n", omittingEmptySubsequences: false).first(where: {
                                spec.contentMatches(String($0))
                            })
                        else { continue }
                        seen.insert(p)
                        found.append(p); snippets[p] = FolderSearch.snippet(String(line), around: text)
                        if found.count >= limit { break }
                    }
                }
                if found.count >= limit || cancelled() { break }
            }
        }
        guard valid(generation) else { return nil }
        var supplement: Supplement?
        if !gaps.isEmpty {
            // A grant can cover just a descendant of a missing folder.
            let nested = config.roots.filter {
                $0 != scope && policy.contentOnly?.contains($0) != true && FilePath.contains(path: $0, in: scope)
            }
            let generated = GeneratedPathExclusions(
                gitObjects: config.excludeGitObjects,
                nodeModules: config.excludeNodeModules, buildOutput: config.excludeBuildOutput)
            supplement = Supplement(
                folders: Set(gaps), exclusions: config.exclusions + nested + [storagePath],
                configuration: config, generated: generated)
        }
        return (Array(found.prefix(limit)), snippets, nil, supplement)
    }

    // A trailing slash leaves the path scanner with an empty final component,
    // forcing it to reconstruct ancestry for every entry. Use the preceding
    // literal as a necessary condition, then verify the slash on sparse hits.
    private func matchingIDs(
        in table: NameIndex, query: IndexQuery, scope: String, limit: Int,
        excluding: [String], cancelled: () -> Bool
    ) -> [Int] {
        let prefixes = query.paths.filter { $0.count > 1 && $0.hasSuffix("/") }
        if !prefixes.isEmpty {
            var coarse = query
            coarse.paths = query.paths.map { prefixes.contains($0) ? String($0.dropLast()) : $0 }
            let probe = min(limit, 256)
            let ids = table.search(coarse, scope: scope, limit: probe, excluding: excluding, cancelled: cancelled)
            // A capped superset could hide later matches. Use the original
            // predicate and budget for dense results, including small limits.
            if ids.count < probe {
                return ids.filter { id in
                    let path = IndexQuery.fold(table.path(id))
                    return prefixes.allSatisfy { path.contains($0) }
                }
            }
        }
        return table.search(query, scope: scope, limit: limit, excluding: excluding, cancelled: cancelled)
    }

    private func readableFile(_ path: String, device: dev_t?) -> Bool {
        var info = stat()
        return !fixturePlaceholders.contains(path) && lstat(path, &info) == 0 && info.st_dev == device
            && info.st_flags & LocalIndexPolicy.dataless == 0
    }
}

extension SearchIndex {
    // A folder watcher owns file edits. An unrelated filename table
    // publishing a patch must not repeatedly restart a long document scan.
    struct ContentCoverage: Equatable {
        let mount: Int
        let available: [String]
        let checking: Bool
    }

    func contentCoverage(_ scope: URL) -> ContentCoverage {
        let path = ContentScanner.physicalPath(scope.path)
        return lock.withLock {
            let available = roots.filter { root in
                (!state.building || readyDuringBuild.contains(root.path))
                    && (!root.base.bodies.isEmpty || root.patches.contains { !$0.table.bodies.isEmpty })
                    && active.contentRoots.contains { folder in
                        (FilePath.contains(path: path, in: folder) || FilePath.contains(path: folder, in: path))
                            && active.policy?.owner(folder, roots: active.roots) == root.path
                    }
            }.map(\.path).sorted()
            let checking = checkingMounts.contains {
                FilePath.contains(path: path, in: $0) || FilePath.contains(path: $0, in: path)
            }
            return ContentCoverage(mount: generationForScope(path), available: available, checking: checking)
        }
    }

    // A remount can reuse the same device and inode. Invalidate queued
    // deliveries as soon as discovery begins, even before policy resolution.
    private func generationForScope(_ path: String) -> Int {
        var generation = contentEpoch
        for (mount, epoch) in mountEpochs where epoch > generation {
            if FilePath.contains(path: path, in: mount) || FilePath.contains(path: mount, in: path) {
                generation = epoch
            }
        }
        return generation
    }

    func contentGeneration(for path: String) -> Int {
        lock.withLock { generationForScope(path) }
    }

    // Candidate paths are hints only. In particular a negative posting cannot
    // rule out an edit that hasn't reached the event stream yet.
    func contentPlan(
        scope: String, query: String, pattern: Bool, useIndex: Bool,
        cancelled: () -> Bool
    ) -> ContentSearch.Plan {
        let (config, snapshot, placeholders, settings, checking) = lock.withLock {
            (active.policy == nil ? current : active, useIndex ? readyRoots() : [], _fixturePlaceholders, current, checkingMounts)
        }
        var plan = ContentSearch.Plan(configuration: config, storage: storagePath, placeholders: placeholders)
        plan.pending = checking.contains {
            FilePath.contains(path: scope, in: $0) || FilePath.contains(path: $0, in: scope)
        }
        if plan.pending { return plan }
        for path in settings.contentRoots {
            guard let binding = settings.locations[path] else { continue }
            if config.policy?.volumes.contains(where: {
                $0.id == binding.id && $0.path + binding.suffix == ContentScanner.physicalPath(path)
            }) != true {
                plan.unavailable.append(ContentScanner.physicalPath(path))
            }
        }
        guard config.content, !snapshot.isEmpty, let policy = config.policy else { return plan }
        let needle = pattern ? ContentSearch.requiredLiteral(query) : query
        for root in snapshot where FilePath.contains(path: scope, in: root.path) || FilePath.contains(path: root.path, in: scope) {
            guard !cancelled(),
                config.contentRoots.contains(where: {
                    (FilePath.contains(path: scope, in: $0) || FilePath.contains(path: $0, in: scope))
                        && policy.owner($0, roots: config.roots) == root.path
                }), policy.stillAccessible(root.path)
            else { continue }
            // Patches do not overlap. Include empty patches too, since
            // they shadow deleted or no-longer-indexable base entries.
            let base = Chunk(path: root.path, table: root.base, file: root.file, lookup: root.lookup)
            for chunk in root.patches + [base] {
                if cancelled() { return plan }
                guard FilePath.contains(path: scope, in: chunk.path) || FilePath.contains(path: chunk.path, in: scope) else { continue }
                let table = chunk.table
                let hits = table.bodyCandidates(needle)
                let buckets = table.bodies.isEmpty ? nil : chunk.lookup.buckets(table, cancelled: cancelled)
                plan.tables[chunk.path] = .init(path: chunk.path, scope: scope, table: table, hits: hits, buckets: buckets)
            }
        }
        return plan
    }
}

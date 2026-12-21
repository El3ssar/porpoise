import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// Runs a search. In a folder: native filename discovery or bundled fd and the shared matcher, streaming results as they find them (hidden and
/// unindexed folders included). Everywhere: Spotlight, like Dolphin's Baloo search, with live results; where it finds
/// nothing or doesn't answer, the folders are searched as above. Without the tools, a simple walk of the folders.
public final class SearchRunner: NSObject {
    /// Where the results go (tests deliver stale ones by hand).
    let update: ([FileItem], Bool) -> Void
    private let spec: SearchSpec?
    private let text: String
    private let scope: URL
    private let contents: Bool
    private let everywhere: Bool
    // nil retains the combined name/body API for existing clients.
    private var bodyPattern: Bool?
    private var contentEvents = [IndexEvents]()
    private var coverage: SearchIndex.ContentCoverage?
    private var bodyBatch: ContentSearch.Batch?
    private var bodyChanges = Set<String>()
    private var bodyTimer: DispatchWorkItem?
    private var refillTimer: DispatchWorkItem?
    private var nextFullRefresh = DispatchTime.now()
    private var watchToken = UUID()
    public private(set) var skippedReasons = [String: Int]()
    private(set) var visitedEntries = 0
    public private(set) var checkedFiles = 0
    public private(set) var scannedDirectly = false
    private var budgetLimited = false
    public var contentStatus: String {
        var route = usedIndex ? (scannedDirectly ? "Indexed and direct" : "Indexed") : "Direct"
        if budgetLimited { route += " · Everywhere read limit reached" }
        let reasons = skippedReasons.keys.sorted().map { "\($0) (\(skippedReasons[$0] ?? 0))" }
        return reasons.isEmpty ? route : route + " · \(skippedReasons.values.reduce(0, +)) skipped · " + reasons.joined(separator: ", ")
    }
    public var onContentProgress: (() -> Void)?
    private var indexObserver: NSObjectProtocol?
    private var indexWork: DispatchWorkItem?
    private var indexRefreshPending = false
    private var indexedItems: [URL: FileItem]?
    var index = SearchIndex.shared
    var usesIndex = true
    private(set) var usedIndex = false
    public private(set) var queryError: String?
    private var spotlight: SpotlightQuery?
    // Scope traversal hints to one search bar, including replacements created
    // synchronously by its delegate. A fresh pane always starts empty.
    public final class FolderSession: @unchecked Sendable {
        @TaskLocal static var current: FolderSession?
        let leaves = FolderSearch.Leaves()

        // Narrowing a query often returns the same few files on every edit.
        // Reuse display metadata only for unchanged regular files. Never
        // cache the match decision, a missing file, or a symlink target.
        private let lock = NSLock()
        private var recent: [String: (stat, FileItem)] = [:]

        private func stamp(_ path: String) -> stat? {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_ctimespec.tv_nsec != 0, info.st_flags & LocalIndexPolicy.dataless == 0
            else { return nil }
            return info
        }

        private func unchanged(_ a: stat, _ b: stat) -> Bool {
            func equal(_ x: timespec, _ y: timespec) -> Bool {
                x.tv_sec == y.tv_sec && x.tv_nsec == y.tv_nsec
            }
            return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
                && a.st_mode == b.st_mode && a.st_flags == b.st_flags
                && equal(a.st_ctimespec, b.st_ctimespec) && equal(a.st_mtimespec, b.st_mtimespec)
                && equal(a.st_birthtimespec, b.st_birthtimespec) && equal(a.st_atimespec, b.st_atimespec)
        }

        func displayItem(_ path: String) -> FileItem? {
            guard let before = stamp(path) else { return FileItem.load(URL(fileURLWithPath: path)) }
            if let (prior, item) = lock.withLock({ recent[path] }), unchanged(prior, before) {
                return item
            }
            guard let item = FileItem.load(URL(fileURLWithPath: path, isDirectory: false)) else { return nil }
            if !item.isSymlink, !item.isDirectory, let after = stamp(path), unchanged(before, after) {
                lock.withLock {
                    if recent.count >= 128 { recent.removeAll(keepingCapacity: true) }
                    recent[path] = (after, item)
                }
            }
            return item
        }
        public init() {}
        public func withSearch<T>(_ body: () -> T) -> T {
            Self.$current.withValue(self, operation: body)
        }
    }
    // A small search can finish while the bar is still handling the edit.
    // Accept its first delivery before AppKit lays out and draws the old list.
    // Deliver a preview immediately. A short walk making progress may
    // finish before the next layout pass, avoiding a second sort and draw.
    // The worker never waits for the UI. After the deadline all deliveries
    // use the ordinary main queue, including refreshes and replacements.
    final class EditDelivery: @unchecked Sendable {
        @TaskLocal static var current: EditDelivery?
        private let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var pending = [() -> Void]()
        private var open = true
        private var shortWalk = false

        func passedHalfway() {
            lock.withLock { shortWalk = true }
        }
        // Set and inspected synchronously on the main thread only.
        var launched = false

        // At most an index miss, a folder preview and a final batch.
        // Close on submission of the final batch so any subsequent work
        // (including refreshes) goes through the normal main queue.
        func submit(more: Bool = false, _ action: @escaping () -> Void) {
            let accepted = lock.withLock {
                guard open else { return false }
                pending.append(action)
                open = more
                return true
            }
            if accepted { ready.signal() } else { DispatchQueue.main.async(execute: action) }
        }

        func finish(by deadline: DispatchTime, completionDeadline: DispatchTime? = nil) {
            var received = false
            while true {
                if launched, ready.wait(timeout: deadline) == .timedOut,
                    received, let completionDeadline, lock.withLock({ shortWalk })
                {
                    _ = ready.wait(timeout: completionDeadline)
                }
                let (action, more) = lock.withLock { () -> ((() -> Void)?, Bool) in
                    guard !pending.isEmpty else {
                        open = false
                        return (nil, false)
                    }
                    let action = pending.removeFirst()
                    return (action, open || !pending.isEmpty)
                }
                action?()
                if !more { return }
                received = true
            }
        }
    }

    @MainActor public static func withFilenameEdit(_ body: () -> Void) {
        let delivery = EditDelivery()
        EditDelivery.$current.withValue(delivery, operation: body)
        // Pane setup and observer registration can consume a whole short
        // search window before the worker has even been submitted.
        let start = DispatchTime.now()
        delivery.finish(by: start + .milliseconds(4), completionDeadline: start + .milliseconds(7))
    }

    private let delivery = EditDelivery.current
    private let session = FolderSession.current
    private var folderSearch: FolderSearch?
    private var folderFinished = false
    #if PORPOISE_TEST_HOOKS
    var beforeFolderLoad: (@Sendable () -> Void)?
    var beforeIndexedLoad: (@Sendable () -> Void)?
    #endif
    /// Cancellation token of the running simple search.
    private var fallbackWork: DispatchWorkItem?
    /// Results already read from disk (Spotlight reports the growing list again on every progress/update). Only
    /// touched on `loadQueue`: reading them on the main thread made typing in the search field stutter.
    private var loaded: [String: FileItem] = [:]
    private let loadQueue = DispatchQueue(label: "app.porpoise.search-results", qos: .userInitiated, autoreleaseFrequency: .workItem)
    /// The newest batch of Spotlight results; older ones still loading are dropped (main queue).
    private var generation = 0
    private var stopped = false
    private var invalidatedSpotlightPaths: Set<String> = []
    private var clearSpotlightCache = false
    private var spotlightLoad: DiskCancellation?
    private var snippetWork: DiskCancellation?
    private var snippetOperation: Operation?
    /// Across tabs, content snippets never consume an unbounded number of reader threads.
    private static let sharedSnippetQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.porpoise.search-snippets"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        return queue
    }()
    /// Tests can own their scheduling boundary; production readers share the same process-wide two lanes.
    var snippetQueue = SearchRunner.sharedSnippetQueue
    // Snapshotted before dispatch; tests can pause one metadata read without real network volumes.
    var loadSpotlightItem: (URL) -> FileItem? = { FileItem.load($0) }
    var readSpotlightText: (String, Int, () -> Bool) -> String? = { path, limit, cancelled in
        IndexFileText.read(path, limit: limit, cancelled: cancelled)
    }
    var onSnippetBatchFinished: (() -> Void)?
    /// Spotlight's latest results as last shown, shown again when their lines come in (main queue).
    private var shown: (items: [FileItem], done: Bool)?
    /// Files already read for their matching lines, so each is read once (main queue).
    private var asked: Set<URL> = []

    /// How long Spotlight may take to gather before the simple search takes over.
    var gatheringTimeout: TimeInterval = 5
    /// Off: only the simple search (what tests of it use, whatever Spotlight indexes on the machine).
    var usesSpotlight = true
    /// For the files found by their contents (in folders), the line that contains the text; current when `update`
    /// runs.
    public private(set) var snippets: [URL: String] = [:]
    /// The snippets name exactly the files found by contents only (the folders were searched with the tools).
    public var snippetsMarkContentMatches: Bool { bodyPattern != nil || folderSearch != nil || usedIndex }
    /// Reuse the parsed query for all presentation batches, including regular expressions.
    public var matches: SearchMatches {
        SearchMatches(text: text, contents: contents, spec: spec, snippets: snippets, verified: snippetsMarkContentMatches, bodyPattern: bodyPattern)
    }
    /// Filename traversal needs no helper. Content discovery still uses bundled fd when available.
    lazy var folderTools: FolderSearch.Tools? = contents ? FolderSearch.tools : .native

    private static let maxSpotlightResults = 5000
    var resultLimit = 5000
    public private(set) var isTruncated = false
    /// Retire pending presentation work when a backend loses coverage or fails mid-stream.
    public var onResultsInvalidated: (() -> Void)?
    private var fallbackScope: ScopeIdentity?
    private struct ScopeIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let exclusions: [String]

        init(_ url: URL, configuration: IndexConfiguration, contents: Bool) {
            var info = stat()
            _ = stat(url.path, &info)
            device = info.st_dev
            inode = info.st_ino
            // Filename searches honor excluded descendants even with indexing off.
            // Direct searches inside an exclusion and content search keep their own scope.
            guard !contents || configuration.enabled, !configuration.exclusions.isEmpty else {
                exclusions = []
                return
            }
            // fd and the directory enumerator can return different spellings of
            // the same scope. Resolve it once, without probing unrelated exclusions.
            let root = url.path, resolved = FilePath.canonical(root)
            var paths = [String]()
            for path in configuration.exclusions {
                if path == root || path == resolved { continue }
                if FilePath.contains(path: path, in: root) {
                    paths.append(path)
                    if root != resolved { paths.append(resolved + path.dropFirst(root.count)) }
                } else if FilePath.contains(path: path, in: resolved) {
                    paths.append(path)
                    paths.append(root + path.dropFirst(resolved.count))
                }
            }
            exclusions = paths
        }
    }
    private static let maxSimpleResults = 2000
    private static let maxSimpleVisited = 200_000
    /// Larger files are not searched for contents by the simple search.
    private static let maxContentSearchSize = 5_000_000

    /// `everywhere`: the scope is everything the user has (Spotlight's index); otherwise one folder.
    public init(text: String, scope: URL, contents: Bool, everywhere: Bool = false, update: @escaping ([FileItem], Bool) -> Void) {
        do { spec = try SearchSpec(text, contents: contents) } catch { spec = nil; queryError = error.localizedDescription }
        self.text = text
        self.scope = scope
        self.contents = contents
        self.everywhere = everywhere
        self.update = update
        super.init()
    }

    public convenience init(
        body text: String, scope: URL, pattern: Bool, everywhere: Bool = false,
        update: @escaping ([FileItem], Bool) -> Void
    ) {
        self.init(text: text, scope: scope, contents: true, everywhere: everywhere, update: update)
        bodyPattern = pattern
        queryError = ContentSearch.error(text, pattern: pattern)
    }

    // A continuous writer cannot starve the initial walk. A loss notification
    // already names the subtree to recover, so treat it like a directory edit.
    func enqueueBodyChanges(_ paths: Set<String>) {
        guard !stopped, let pattern = bodyPattern else { return }
        let root = ContentScanner.physicalPath(scope.path)
        if bodyChanges.contains(root) { return }
        if folderFinished, let batch = bodyBatch, batch.truncated {
            bodyChanges.formUnion(paths.intersection(batch.watchedPaths))
        } else {
            bodyChanges.formUnion(paths)
        }
        // Bound memory during a long scan. Recover an actual overflow just
        // once, subject to the same cooldown as a root-level stream loss.
        if bodyChanges.count > 16_384 { bodyChanges = [root] }
        scheduleBodyChanges(pattern: pattern)
    }

    // Keep serving file edits during the cooldown. Only a vacancy in a
    // capped batch or a root-level loss needs another traversal.
    private func scheduleRefill(pattern: Bool) {
        guard refillTimer == nil else { return }
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.refillTimer = nil
            guard self.folderFinished else {
                // A patch is still reading. Its completion drains the queue.
                self.bodyChanges = [ContentScanner.physicalPath(self.scope.path)]
                return
            }
            self.bodyTimer?.cancel()
            self.bodyTimer = nil
            self.bodyChanges = []
            self.searchBodies(pattern: pattern, refreshing: true)
        }
        refillTimer = timer
        DispatchQueue.main.asyncAfter(deadline: nextFullRefresh, execute: timer)
    }

    private func scheduleBodyChanges(pattern: Bool) {
        guard !stopped, folderFinished, !bodyChanges.isEmpty, bodyTimer == nil else { return }
        let root = ContentScanner.physicalPath(scope.path)
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.bodyTimer = nil
            let paths = self.bodyChanges
            self.bodyChanges = []
            if let batch = self.bodyBatch, batch.truncated {
                // Even a dropped event only requires checking the visible
                // versions and the first omitted hit, never all of home.
                let token = self.watchToken
                let work = self.indexWork
                self.folderFinished = false
                self.loadQueue.async {
                    let edits = batch.changedHits(changes: paths) { work?.isCancelled != false }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.watchToken == token, !self.stopped else { return }
                        self.folderFinished = true
                        if edits.isEmpty {
                            self.scheduleBodyChanges(pattern: pattern)
                        } else {
                            self.searchBodies(pattern: pattern, changes: edits, refreshing: true)
                        }
                    }
                }
                return
            }
            if paths.contains(root) {
                self.scheduleRefill(pattern: pattern)
            } else {
                self.searchBodies(pattern: pattern, changes: paths, refreshing: true)
            }
        }
        bodyTimer = timer
        let deadline = DispatchTime.now() + (everywhere ? 0.5 : 0.2)
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: timer)
    }

    private func resetBodyWatch() {
        watchToken = UUID()
        contentEvents = []
        bodyTimer?.cancel()
        bodyTimer = nil
        bodyChanges = []
        bodyBatch = nil
        refillTimer?.cancel()
        refillTimer = nil
        nextFullRefresh = .now()
    }

    #if PORPOISE_TEST_HOOKS
    var onBodyEventsForTesting: ((Set<String>) -> Void)?
    var beforeBodyDelivery: (() -> Void)?
    var queuedBodyHits = 0
    // A fence after the current scan includes the drain of its parallel readers.
    func afterSearchWork(_ completion: @escaping () -> Void) {
        loadQueue.async { DispatchQueue.main.async(execute: completion) }
    }
    #endif

    private func searchBodies(pattern: Bool, changes: Set<String> = [], refreshing: Bool = false) {
        guard !stopped, let coverage else { return }
        indexWork?.cancel()
        // Discovery posts changed on completion, even if the same disk returns.
        guard !coverage.checking else { return }
        let work = DispatchWorkItem {}
        indexWork = work
        folderFinished = false
        let scope = scope, index = index, limit = resultLimit, useIndex = usesIndex, query = text
        #if PORPOISE_TEST_HOOKS
        let beforeBodyDelivery = beforeBodyDelivery
        #endif
        let needsWatch = contentEvents.isEmpty
        let token = watchToken
        let previous = changes.isEmpty ? nil : bodyBatch
        let root = ContentScanner.physicalPath(scope.path)
        let generation = coverage.mount
        let everywhere = everywhere
        loadQueue.async(qos: everywhere ? .utility : .userInitiated, flags: .enforceQoS) { [weak self] in
            func cancelled() -> Bool { work.isCancelled || generation != index.contentGeneration(for: root) }
            guard !cancelled() else { return }
            if needsWatch {
                let settings = index.contentPlan(scope: root, query: query, pattern: pattern, useIndex: false, cancelled: cancelled)
                let filter = ContentSearch.Filter(root: root, plan: settings, everywhere: everywhere)
                if !settings.pending, scope.isFileURL, filter.directoryInfo() != nil {
                    let events = filter.watch { [weak self] paths, _, _ in
                        let relevant = Set(paths.map(ContentScanner.physicalPath).filter(filter.acceptsEvent))
                        guard !relevant.isEmpty else { return }
                        DispatchQueue.main.async {
                            guard let self, self.watchToken == token, !self.stopped else { return }
                            #if PORPOISE_TEST_HOOKS
                            self.onBodyEventsForTesting?(relevant)
                            #endif
                            self.enqueueBodyChanges(relevant)
                        }
                    }
                    DispatchQueue.main.async {
                        if !work.isCancelled, self?.watchToken == token { self?.contentEvents = events }
                    }
                }
            }
            let plan = index.contentPlan(
                scope: root, query: query, pattern: pattern,
                useIndex: useIndex && (previous == nil || everywhere), cancelled: cancelled)
            guard !cancelled() else { return }
            var publishedCount = 0
            ContentSearch.run(
                scope: scope, plan: plan, everywhere: everywhere, query: query, pattern: pattern, limit: limit,
                previous: previous, changes: changes, cancelled: cancelled
            ) { batch, done in
                let changed = batch.items.count != publishedCount
                publishedCount = batch.items.count
                #if PORPOISE_TEST_HOOKS
                if changed && !batch.items.isEmpty { beforeBodyDelivery?() }
                #endif
                let reasons = batch.skipped
                DispatchQueue.main.async {
                    #if PORPOISE_TEST_HOOKS
                    self?.queuedBodyHits += batch.items.count
                    #endif
                    guard let self, !work.isCancelled, self.indexWork === work,
                        generation == index.contentGeneration(for: root)
                    else { return }
                    self.usedIndex = batch.indexed
                    self.scannedDirectly = batch.direct
                    self.skippedReasons = reasons
                    self.visitedEntries = batch.visited
                    self.checkedFiles = batch.checked
                    self.budgetLimited = batch.budgetLimited
                    self.isTruncated = batch.truncated || batch.budgetLimited
                    self.folderFinished = done
                    if done {
                        self.bodyBatch = batch
                        if refreshing && changes.isEmpty {
                            self.nextFullRefresh = .now() + (everywhere ? 30 : 2)
                        }
                        if batch.truncated && batch.items.count == limit {
                            self.refillTimer?.cancel()
                            self.refillTimer = nil
                        } else if batch.truncated || previous?.truncated == true {
                            self.scheduleRefill(pattern: pattern)
                        }
                    }
                    if !done { self.onContentProgress?() }
                    guard !work.isCancelled else { return }
                    if done || (changed && !refreshing) {
                        self.snippets = batch.snippets
                        self.update(batch.items, done)
                    }
                    if done { self.scheduleBodyChanges(pattern: pattern) }
                }
            }
        }
    }

    /// Only predicates that can express the shared specification are sent to Spotlight.
    static func predicate(_ spec: SearchSpec) -> NSPredicate {
        let predicates = spec.query.terms.map { NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "*\($0)*") }
        let names = predicates.count == 1 ? predicates[0] : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        guard spec.contents else { return names }
        return NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(format: "kMDItemTextContent LIKE[cd] %@", "*\(spec.text)*"), names,
        ])
    }

    package func sameQuery(text: String, scope: URL, contents: Bool, everywhere: Bool, pattern: Bool?) -> Bool {
        !stopped && self.text == text && self.scope == scope && self.contents == contents
            && self.everywhere == everywhere && bodyPattern == pattern
    }

    /// A supplemental walk has no watcher for its unindexed siblings.
    /// Return must be able to refresh those rows even with a live index.
    public func handles(text: String, scope: URL, contents: Bool, everywhere: Bool, pattern: Bool? = nil) -> Bool {
        guard sameQuery(text: text, scope: scope, contents: contents, everywhere: everywhere, pattern: pattern) else { return false }
        // Return also coalesces with an active live patch until its final delivery.
        if bodyPattern != nil { return !folderFinished }
        return spec != nil && ((usedIndex && folderSearch == nil) || spotlight != nil || !folderFinished)
    }

    public func start() {
        stopped = false
        folderFinished = false
        isTruncated = false
        if let pattern = bodyPattern {
            guard queryError == nil else { folderFinished = true; update([], true); return }
            if indexObserver == nil {
                coverage = index.contentCoverage(scope)
                indexObserver = NotificationCenter.default.addObserver(forName: SearchIndex.changed, object: index, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    let next = self.index.contentCoverage(self.scope)
                    guard self.coverage != next else { return }
                    let invalidate = self.coverage?.mount != next.mount
                    self.coverage = next
                    self.resetBodyWatch()
                    if invalidate { self.onResultsInvalidated?() }
                    self.searchBodies(pattern: pattern, refreshing: true)
                }
            }
            return searchBodies(pattern: pattern)
        }
        guard spec != nil else { update([], true); return }
        if usesIndex && indexObserver == nil {
            indexObserver = NotificationCenter.default.addObserver(forName: SearchIndex.changed, object: index, queue: .main) { [weak self] _ in
                self?.refreshIndex()
            }
        }
        guard usesIndex else { startFallback(); return }
        refreshIndex()
    }

    /// Keep the current rows while checking a new snapshot. An index event can concern another folder or a file
    /// that does not match; restarting used to replay the first 50 hits and shrink the list on every such event.
    private func refreshIndex() {
        guard !stopped else { return }
        guard indexWork == nil else { indexRefreshPending = true; return }
        let work = DispatchWorkItem {}
        indexWork = work
        let firstSearch = !usedIndex
        let limit = resultLimit
        #if PORPOISE_TEST_HOOKS
        let beforeLoad = beforeIndexedLoad
        #endif
        let edit = firstSearch && !contents ? delivery : nil
        edit?.launched = true
        loadQueue.async(qos: edit == nil ? .userInitiated : .userInteractive) { [weak self] in
            guard let self, !work.isCancelled else { return }
            func deliver(more: Bool = false, _ action: @escaping () -> Void) {
                if let edit { edit.submit(more: more, action) } else { DispatchQueue.main.async(execute: action) }
            }
            // SearchIndex removes the scope before counting hits. Request one
            // additional result to detect truncation across all covered roots.
            guard let spec = self.spec,
                let result = self.index.searchSnapshot(
                    spec, scope: self.scope, limit: limit + 1,
                    cancelled: { work.isCancelled }, allowSupplement: true)
            else {
                guard !work.isCancelled else { return }
                let identity = ScopeIdentity(self.scope, configuration: self.index.configuration, contents: self.contents)
                // Keep the edit window open for the folder worker. Its
                // preview and completion still use the original deadline.
                deliver(more: true) { [weak self] in
                    guard let self, !work.isCancelled else { return }
                    // An uncovered scope keeps its existing folder/Spotlight search rather than restarting it.
                    if self.usedIndex || self.fallbackScope != identity {
                        if self.usedIndex || self.fallbackScope != nil { self.onResultsInvalidated?() }
                        self.stopFallback()
                        self.fallbackScope = identity
                    }
                    if self.folderSearch == nil && self.spotlight == nil && self.fallbackWork == nil { self.startFallback() }
                    self.finishIndexRefresh()
                }
                return
            }
            var items: [FileItem] = []
            let truncated = result.paths.count > limit
            let paths = result.paths.prefix(limit)
            // Refresh events always re-read all metadata. Limit reuse to
            // small interactive batches so broad prefixes can't flood the cache.
            let reuse = edit != nil && paths.count <= 64 ? self.session : nil
            func load(_ path: String) -> FileItem? {
                #if PORPOISE_TEST_HOOKS
                beforeLoad?()
                #endif
                return autoreleasepool {
                    let loaded = if let reuse { reuse.displayItem(path) } else { FileItem.load(URL(fileURLWithPath: path)) }
                    guard let item = loaded,
                        (self.contents ? !item.isBrowsableFolder : spec.metadataMatches(item))
                    else { return nil }
                    return item
                }
            }
            let snippets = Dictionary(uniqueKeysWithValues: result.snippets.map { (URL(fileURLWithPath: $0.key), $0.value) })
            func publishPrefix(_ first: [FileItem]) {
                guard firstSearch, result.paths.count > first.count else { return }
                deliver { [weak self] in
                    guard let self, !work.isCancelled else { return }
                    self.stopFallback()
                    self.isTruncated = false
                    self.usedIndex = true
                    self.queryError = result.error
                    self.snippets = snippets
                    self.update(first, false)
                }
            }
            if self.contents || paths.count < 2 {
                for path in paths {
                    guard !work.isCancelled else { return }
                    guard let item = load(path) else { continue }
                    items.append(item)
                    if items.count == (self.contents ? 50 : 1) { publishPrefix(items) }
                }
            } else {
                // Start the other reads alongside the first one, even for small
                // result sets. Only the leading partition can publish early, so
                // the preview remains a prefix of the ordered final snapshot.
                let lock = NSLock()
                let workers = min(4, paths.count)
                var parts = Array(repeating: [FileItem](), count: workers)
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    let lo = paths.count * worker / workers
                    let hi = paths.count * (worker + 1) / workers
                    var part = [FileItem]()
                    for path in paths[lo..<hi] {
                        guard !work.isCancelled else { return }
                        guard let item = load(path) else { continue }
                        part.append(item)
                        // One parallel batch can be sorted and drawn in a
                        // single update. Stream larger lists as before.
                        if worker == 0 && part.count == 1 && (edit == nil || paths.count > workers) {
                            publishPrefix(part)
                        }
                    }
                    lock.withLock { parts[worker] = part }
                }
                guard !work.isCancelled else { return }
                for part in parts { items.append(contentsOf: part) }
            }
            let complete = items
            if let extra = result.supplement, !truncated {
                deliver { [weak self] in
                    guard let self, !work.isCancelled else { return }
                    self.usedIndex = true
                    self.fallbackScope = nil
                    self.searchFolders(supplement: extra, initial: complete, refreshing: !firstSearch)
                }
                return
            }
            let byURL = Dictionary(uniqueKeysWithValues: complete.map { ($0.url, $0) })
            deliver { [weak self] in
                guard let self, !work.isCancelled else { return }
                self.stopFallback()
                self.fallbackScope = nil
                let changed =
                    self.indexedItems != byURL || self.snippets != snippets || self.queryError != result.error
                    || self.isTruncated != truncated
                self.isTruncated = truncated
                self.usedIndex = true
                self.queryError = result.error
                self.snippets = snippets
                self.indexedItems = byURL
                if changed { self.update(complete, true) }
                self.finishIndexRefresh()
            }
        }
    }

    private func finishIndexRefresh() {
        indexWork = nil
        // Coalesce events received while loading instead of repeatedly cancelling a large query before it finishes.
        if indexRefreshPending {
            indexRefreshPending = false
            refreshIndex()
        }
    }

    private func startFallback() {
        usedIndex = false
        indexedItems = nil
        queryError = nil
        isTruncated = false
        snippets = [:]
        guard let spec else { update([], true); return }
        guard usesSpotlight, everywhere, spec.supportsSpotlight else { searchFolders(); return }
        let q = SpotlightQuery(
            predicate: Self.predicate(spec), scopes: [scope], limit: Self.maxSpotlightResults + 1, live: true,
            timeout: gatheringTimeout
        ) { [weak self] event in self?.handle(event) }
        spotlight = q
        q.start()
    }

    private func handle(_ event: SpotlightQuery.Event) {
        guard spotlight != nil, !stopped else { return }
        switch event {
        case .progress(let paths): publish(paths, done: false)
        // Spotlight doesn't index hidden or excluded folders; Dolphin's simple search finds them. Without Spotlight
        // results it takes over (no "No items found" in between).
        case .gathered(let paths) where paths.isEmpty: searchFolders()
        case .gathered(let paths): publish(paths, done: true)
        case .updated(let paths, let changed):
            guard fallbackWork == nil, folderSearch == nil else { return }
            publish(paths, done: true, changed: changed)
        case .unavailable: searchFolders()
        }
    }

    /// Reads Spotlight's paths into items off the main thread, then shows them (unless newer ones came meanwhile).
    func publish(_ paths: [String], done: Bool, changed: Set<String> = []) {
        guard !stopped else { return }
        generation += 1
        let g = generation
        spotlightLoad?.cancel()
        snippetWork?.cancel()
        snippetOperation?.cancel()
        invalidatedSpotlightPaths.formUnion(changed)
        if invalidatedSpotlightPaths.count > Self.maxSpotlightResults {
            clearSpotlightCache = true
            invalidatedSpotlightPaths = []
        }
        let invalidations = invalidatedSpotlightPaths, clearCache = clearSpotlightCache
        for path in changed {
            let url = URL(fileURLWithPath: path)
            snippets[url] = nil
            asked.remove(url)
        }
        let cancellation = DiskCancellation()
        spotlightLoad = cancellation
        let exclusions = fallbackScope?.exclusions ?? []
        let load = loadSpotlightItem
        loadQueue.async { [weak self] in
            guard let self, !cancellation.isCancelled else { return }
            // Changed files are read again; each other path only once (Spotlight reports the whole list every time).
            if clearCache { self.loaded = [:] }
            for p in invalidations { self.loaded[p] = nil }
            var items: [FileItem] = []
            var seen: [String: FileItem] = [:]
            for p in paths.prefix(Self.maxSpotlightResults) {
                if exclusions.contains(where: { FilePath.contains(path: p, in: $0) }) { continue }
                guard !cancellation.isCancelled else { return }
                guard let it = self.loaded[p] ?? load(URL(fileURLWithPath: p)), !(self.contents && it.isBrowsableFolder) else {
                    continue
                }
                seen[p] = it
                items.append(it)
            }
            guard !cancellation.isCancelled else { return }
            self.loaded = seen
            DispatchQueue.main.async {
                guard !cancellation.isCancelled, g == self.generation else { return }
                self.invalidatedSpotlightPaths.subtract(invalidations)
                self.clearSpotlightCache = false
                let alive = Set(items.map(\.url))
                self.asked.formIntersection(alive)
                self.snippets = self.snippets.filter { alive.contains($0.key) }
                self.isTruncated = paths.count > Self.maxSpotlightResults
                self.shown = (items, done)
                self.update(items, done)
                self.fetchLines(for: items)
            }
        }
    }

    /// Spotlight found files by their contents but doesn't say where: their lines are read with the shared matcher (on a thread
    /// of its own), and the results shown again with them, as a search of a folder shows them.
    private func fetchLines(for items: [FileItem]) {
        guard contents else { return }
        guard let spec else { return }
        let new = items.filter {
            !asked.contains($0.url) && snippets[$0.url] == nil && !$0.isDirectory && !spec.nameMatches($0.name)
        }
        guard !new.isEmpty else { return }
        let g = generation
        let read = readSpotlightText
        let cancellation = DiskCancellation()
        snippetWork = cancellation
        let operation = BlockOperation { [weak self] in
            guard !cancellation.isCancelled else { return }
            let found = FolderSearch.lines(in: new.map(\.url.path), spec: spec, cancelled: { cancellation.isCancelled }, read: read)
            DispatchQueue.main.async {
                // Stopped (or the folders searched instead) meanwhile: nothing to show. Newer results: these lines
                // still belong to their files.
                guard let self, !cancellation.isCancelled, !self.stopped,
                    self.folderSearch == nil, self.fallbackWork == nil, g == self.generation, let shown = self.shown
                else { return }
                // Completed negative reads are cached too. Only cancelled/in-flight attempts may be retried.
                self.asked.formUnion(new.map(\.url))
                self.onSnippetBatchFinished?()
                guard !found.isEmpty else { return }
                for it in new { if let l = found[it.url.path] { self.snippets[it.url] = l } }
                self.update(shown.items, shown.done)
            }
        }
        snippetOperation = operation
        snippetQueue.addOperation(operation)
    }

    /// Walk either the entire scope or just the gaps in a home snapshot.
    private func searchFolders(supplement: SearchIndex.Supplement? = nil, initial: [FileItem] = [], refreshing: Bool = false) {
        folderFinished = false
        if !refreshing && shown != nil { onResultsInvalidated?() }
        stopFallback()
        snippets = [:]
        if !refreshing { isTruncated = false }
        guard let spec else { update([], true); return }
        guard let tools = supplement == nil ? folderTools : FolderSearch.Tools.native else { return simpleSearch() }
        let token = generation
        let exclusions = supplement?.exclusions ?? fallbackScope?.exclusions ?? []
        let s = FolderSearch(spec: spec, scope: scope, limit: resultLimit, tools: tools, exclusions: exclusions) {
            [weak self] items, snippets, done in
            guard let self, !self.stopped, token == self.generation, let active = self.folderSearch else { return }
            // Keep the entire previous snapshot visible while a refresh
            // checks the uncovered siblings, even if indexed hits arrive first.
            if refreshing && !done { return }
            self.folderFinished = done
            let previousTruncation = self.isTruncated
            self.isTruncated = active.isTruncated
            self.snippets = snippets
            let previousError = self.queryError
            self.queryError =
                active.hasInvalidNames
                ? "Partial results. Some files or folders have names that aren't valid UTF-8." : nil
            if done && supplement != nil {
                let byURL = Dictionary(items.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
                let changed = self.indexedItems != byURL || previousTruncation != self.isTruncated || previousError != self.queryError
                self.indexedItems = byURL
                if !refreshing || changed { self.update(items, true) }
                self.finishIndexRefresh()
            } else {
                self.update(items, done)
            }
        }
        // A tool that couldn't run doesn't mean nothing is there: the folder is walked instead.
        s.onFailure = { [weak self, weak s] in
            guard let self, let s, self.folderSearch === s else { return }
            self.folderSearch = nil
            self.isTruncated = false
            self.snippets = [:]
            if !refreshing { self.onResultsInvalidated?() }
            if supplement != nil {
                self.usedIndex = false
                self.fallbackScope = ScopeIdentity(self.scope, configuration: self.index.configuration, contents: false)
                self.finishIndexRefresh()
            }
            self.simpleSearch(refreshing: refreshing)
        }
        #if PORPOISE_TEST_HOOKS
        s.beforeFolderLoad = beforeFolderLoad
        #endif
        s.session = session
        if tools.nativeNames && !contents {
            delivery?.launched = true
            s.delivery = delivery
        }
        folderSearch = s
        if let supplement {
            s.restrictToChildren(supplement, initial: initial)
            if !refreshing && !initial.isEmpty { update(initial, false) }
        }
        s.start()
    }

    /// Dolphin's "Simple search" (filenamesearch:/): walks the folder tree.
    private func simpleSearch(refreshing: Bool = false) {
        guard let spec else { update([], true); return }
        let scope = scope
        let contents = contents
        fallbackWork?.cancel()
        let work = DispatchWorkItem {}
        fallbackWork = work
        let candidates = FolderSearchCandidates(spec: spec)
        let limit = contents ? min(resultLimit, Self.maxSimpleResults) : resultLimit
        let exclusions = fallbackScope?.exclusions ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard !work.isCancelled else { return }
            var out: [FileItem] = [], lines: [URL: String] = [:]
            let e = FileManager.default.enumerator(at: scope, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsPackageDescendants])
            var n = 0, lastBatch = 0
            while let u = e?.nextObject() as? URL {
                if work.isCancelled { return }
                n += 1
                if n > Self.maxSimpleVisited { break }
                // Names are checked before the item is read; what each entry autoreleases goes with it.
                if exclusions.contains(where: { FilePath.contains(path: u.path, in: $0) }) {
                    e?.skipDescendants()
                    continue
                }
                if !contents {
                    guard candidates.nameMatches(u.lastPathComponent) else { continue }
                    if !spec.query.paths.isEmpty || !spec.query.extensions.isEmpty {
                        guard candidates.pathMatches(u.path) else { continue }
                    }
                }
                autoreleasepool {
                    guard let item = FileItem.load(u), !(contents && item.isBrowsableFolder),
                        spec.metadataMatches(item)
                    else { return }
                    if !contents || spec.nameMatches(item.name) {
                        out.append(item)
                    } else if contents, let value = IndexFileText.read(u.path, limit: Self.maxContentSearchSize, cancelled: { work.isCancelled }),
                        let line = value.split(separator: "\n", omittingEmptySubsequences: false).first(where: { spec.contentMatches(String($0)) })
                    {
                        out.append(item); lines[u] = FolderSearch.snippet(String(line), around: spec.text)
                    }
                }
                if out.count > limit { break }
                if !refreshing && !contents && out.count > 0 && (lastBatch == 0 || out.count >= max(64, lastBatch * 2)) {
                    let batch = out
                    lastBatch = out.count
                    DispatchQueue.main.async { if !work.isCancelled { self?.update(batch, false) } }
                }
            }
            let truncated = n > Self.maxSimpleVisited || out.count > limit
            if out.count > limit { lines[out.removeLast().url] = nil }
            DispatchQueue.main.async {
                guard !work.isCancelled else { return }
                self?.folderFinished = true
                self?.isTruncated = truncated
                self?.snippets = lines
                self?.update(out, true)
            }
        }
    }

    deinit {
        if let indexObserver { NotificationCenter.default.removeObserver(indexObserver) }
        indexWork?.cancel()
        spotlightLoad?.cancel()
        snippetWork?.cancel()
        snippetOperation?.cancel()
        // A closed tab's search: fd would otherwise run on to the end of a big tree (their readers hold them).
        spotlight?.stop()
        folderSearch?.stop()
        fallbackWork?.cancel()
    }

    public func stop() {
        stopped = true
        resetBodyWatch()
        fallbackScope = nil
        if let indexObserver { NotificationCenter.default.removeObserver(indexObserver); self.indexObserver = nil }
        indexWork?.cancel()
        indexWork = nil
        indexRefreshPending = false
        indexedItems = nil
        usedIndex = false
        stopFallback()
    }

    private func stopFallback() {
        let hadSpotlightLoad = spotlightLoad != nil
        spotlightLoad?.cancel(); spotlightLoad = nil
        snippetWork?.cancel(); snippetWork = nil
        snippetOperation?.cancel(); snippetOperation = nil
        asked = []
        shown = nil
        invalidatedSpotlightPaths = []
        clearSpotlightCache = false
        spotlight?.stop()
        spotlight = nil
        folderSearch?.stop()
        folderSearch = nil
        generation += 1
        fallbackWork?.cancel()
        fallbackWork = nil
        if hadSpotlightLoad { loadQueue.async { [weak self] in self?.loaded = [:] } }
    }
}

import Foundation

public struct CloudKeepPlan: Equatable, Sendable {
    public var bytes: Int64
    public var items: Int
    public var available: Int64
    public var fits: Bool
    public var needsConfirmation: Bool { bytes >= 1_000_000_000 || items >= 500 }
    public init(bytes: Int64, items: Int, available: Int64, fits: Bool? = nil) {
        self.bytes = bytes; self.items = items; self.available = available; self.fits = fits ?? (bytes <= available)
    }
}

public struct CloudOfflineUsage: Equatable, Sendable {
    public var account: String
    public var kept: Int64
    public var recent: Int64
    public init(account: String = "", kept: Int64 = 0, recent: Int64 = 0) {
        self.account = account; self.kept = kept; self.recent = recent
    }
}

/// Synchronous snapshot for menus and Properties. All access to the facade is on the main queue.
public struct CloudOfflineDetails: Equatable, Sendable {
    public var downloaded = false
    public var kept = false
    public var inheritedFrom: String?
    public var bytes: Int64 = 0
    public var totalBytes: Int64 = 0
    public var items = 0
    public var totalItems = 0
    public var progress: Double?
    public var error: String?
    public var export: String?
    public init() {}
}

/// Provider-neutral, main-queue surface. A new snapshot posts `changed` without URLs (anything in the account may
/// have changed); a failed removal names its URL.
/// The facade owns account stores; UI consumers never need a Drive client or filesystem path.
public final class CloudOffline: CloudOfflineService, @unchecked Sendable {
    public static let shared = CloudOffline()
    public static let changed = Notification.Name("PorpoiseCloudOfflineChanged")
    static let spaceChanged = Notification.Name("PorpoiseCloudOfflineSpaceChanged")
    public let accounts: CloudAccounts
    public var operations = FileOperationsController.shared
    public var removalDenial: (URL) -> String? = { _ in nil }
    private var accountsWatch: NSObjectProtocol?
    private var accountStatus: [String: CloudAccount.Status] = [:]
    private var backgroundTasks: [String: Task<Void, Error>] = [:]
    private var backgroundPending: [String: [String: CloudRemoteItem]] = [:]
    private let resolveSource: ((URL) -> CloudContentSource?)?
    public var root: URL
    /// Only recent copies count towards this limit. nil means no limit.
    public var recentLimit: Int64? = 5_000_000_000 {
        didSet {
            Settings.store.set(recentLimit ?? -1, forKey: "cloudOfflineRecentLimit")
            for store in stores.values { Task { try? await store.setRecentLimit(recentLimit) } }
        }
    }
    private var stores: [String: CloudOfflineStore] = [:]
    private var keepers: [String: CloudPinKeeper] = [:]
    private var snapshots: [String: CloudOfflineSnapshot] = [:] {
        didSet { folderTotals = [:] }
    }
    /// Per account, what each folder holds: computed once per snapshot, not per drawn row.
    private var folderTotals: [String: [String: CloudFolderTotals]] = [:]
    private var sources: [String: CloudContentSource] = [:]
    private var owners: [String: String] = [:]
    private var epochs: [String: UUID] = [:]
    private final class RetiredSource {
        weak var source: CloudContentSource?
        init(_ source: CloudContentSource) { self.source = source }
    }
    private var retiredSources: [String: RetiredSource] = [:]
    public var editHeld: @Sendable (CloudItemRef) async -> Bool = { _ in false }

    public init(accounts: CloudAccounts = .shared, root: URL? = nil, source: ((URL) -> CloudContentSource?)? = nil) {
        self.resolveSource = source
        self.accounts = accounts
        if let stored = Settings.store.object(forKey: "cloudOfflineRecentLimit") as? NSNumber {
            self.recentLimit = stored.int64Value < 0 ? nil : stored.int64Value
        }
        self.root = root ?? Settings.supportFolder.appendingPathComponent("Cloud", isDirectory: true)
    }

    public func source(for url: URL) -> CloudContentSource? {
        if let resolveSource { return resolveSource(url) }
        return accounts.backend?.content(for: url)
    }

    public func activate() {
        if accountsWatch == nil {
            accountsWatch = NotificationCenter.default.addObserver(forName: CloudAccounts.changed, object: nil, queue: .main) { [weak self] _ in
                self?.refreshAccounts()
            }
        }
        refreshAccounts()
    }
    private func refreshAccounts() {
        for account in accounts.accounts {
            guard let source = accounts.backend?.content(for: account.id) else { continue }
            let existed = stores[account.id] != nil
            let cameOnline = accountStatus[account.id] != .ok && account.status == .ok
            accountStatus[account.id] = account.status
            _ = try? store(for: source)
            if existed && cameOnline { Task { await keepers[account.id]?.resume() } }
        }
    }
    deinit { if let accountsWatch { NotificationCenter.default.removeObserver(accountsWatch) } }

    @MainActor private func backgroundUpdate(_ items: [CloudRemoteItem], source: CloudContentSource, store: CloudOfflineStore) async throws {
        let id = source.accountID
        for item in items { backgroundPending[id, default: [:]][item.ref.item] = item }
        if let running = backgroundTasks[id] { try await running.value; return }
        let task = Task { @MainActor in
            let urls = items.map { source.url(for: $0) }
            _ = try await operations.cloudTask(title: "Updating offline copies · \(items.count) files", sources: urls, quiet: true) { context in
                let worker = CloudPinKeeper(store: store)
                var completed: [URL] = []
                while let pending = self.backgroundPending.removeValue(forKey: id), !pending.isEmpty {
                    let batch = Array(pending.values)
                    do { try await worker.download(batch, context: context) } catch {
                        for item in batch where self.backgroundPending[id]?[item.ref.item] == nil {
                            self.backgroundPending[id, default: [:]][item.ref.item] = item
                        }
                        throw error
                    }
                    completed += batch.map { source.url(for: $0) }
                }
                return completed
            }
        }
        backgroundTasks[id] = task
        defer { backgroundTasks[id] = nil }
        try await task.value
    }

    public var cacheLimit: Int64? {
        get { recentLimit }
        set { recentLimit = newValue }
    }
    public func supports(_ url: URL) -> Bool { source(for: url)?.ref(for: url) != nil }
    public func keepDenial(for url: URL) -> String? {
        guard let source = source(for: url), let ref = source.ref(for: url) else { return CloudContentError.unsupported.localizedDescription }
        if source.cachedItem(ref)?.canDownload == false { return "The owner turned off copying and downloading." }
        return nil
    }
    public func keep(_ urls: [URL]) { _ = keep(true, urls) }
    public func stopKeeping(_ urls: [URL]) { _ = keep(false, urls) }
    public func downloadNow(_ urls: [URL]) { _ = downloadNow(urls, done: { _ in }) }
    public func removeRecent(account: String) { removeRecent(account: account, done: { _ in }) }

    public func details(for url: URL) -> CloudOfflineDetails {
        guard let source = source(for: url), let ref = source.ref(for: url) else { return CloudOfflineDetails() }
        _ = try? store(for: source)
        guard let snapshot = snapshots[ref.account] else { return CloudOfflineDetails() }
        var result = CloudOfflineDetails()
        let item = snapshot.items[ref.item] ?? source.cachedItem(ref)
        result.kept = snapshot.isKept(ref.item)
        result.inheritedFrom = snapshot.inheritedPin(ref.item).flatMap { snapshot.items[$0]?.name }
        result.downloaded = snapshot.entries[ref.item] != nil
        result.progress = snapshot.progress[ref.item]
        result.error = snapshot.errors[ref.item]
        result.export = item?.export
        let totals: CloudFolderTotals
        if item?.isFolder == true {
            if folderTotals[ref.account] == nil { folderTotals[ref.account] = CloudFolderTotals.all(snapshot) }
            totals = folderTotals[ref.account]?[ref.item] ?? CloudFolderTotals()
        } else {
            totals = CloudFolderTotals(adding: ref.item, snapshot)
        }
        result.bytes = totals.bytes; result.items = totals.items
        result.totalBytes = totals.totalBytes; result.totalItems = totals.totalItems
        if item?.isFolder == true {
            result.downloaded = result.items > 0
            if result.error == nil { result.error = totals.error }
            if totals.downloading {
                result.progress = result.totalBytes > 0 ? min(1, totals.received / Double(result.totalBytes)) : nil
            }
        }
        return result
    }
    public func state(for url: URL) -> CloudState {
        guard let source = source(for: url), let ref = source.ref(for: url) else { return .local }
        let details = details(for: url)
        let folder = source.cachedItem(ref)?.isFolder == true
        if let reason = details.error { return .error(reason) }
        if let progress = details.progress { return .downloading(progress) }
        // Two states: downloaded (kept until Remove Download) or in the cloud only. A copy cached because the file
        // was opened is an implementation detail: the item is still in the cloud only.
        return details.kept && (details.downloaded || folder) ? .local : .cloudOnly
    }
    public func usage(account: String) -> CloudOfflineUsage {
        var usage = CloudOfflineUsage(account: account)
        for id in sourceIDs(account) {
            usage.kept += snapshots[id]?.usage.kept ?? 0
            usage.recent += snapshots[id]?.usage.recent ?? 0
        }
        return usage
    }

    /// Lazily opens the account index, then reconciles its persisted pins in the background.
    public func store(for source: CloudContentSource) throws -> CloudOfflineStore {
        guard retiredSources[source.accountID]?.source !== source else { throw CancellationError() }
        if let existing = stores[source.accountID], sources[source.accountID] === source { return existing }
        if let old = keepers[source.accountID] { Task { await old.stop() } }
        let id = source.accountID, epoch = UUID()
        epochs[id] = epoch; sources[id] = source
        let contentRoot = CloudRemoteItem(ref: .init(account: id, item: ""), name: source.providerTitle, isFolder: true)
        owners[id] = accounts.backend?.accountID(for: source.url(for: contentRoot)) ?? id
        let store = try CloudOfflineStore(
            source: source,
            directory: source.offlineDirectory
                ?? root.appendingPathComponent(cloudObjectKey(source.providerTitle)).appendingPathComponent(cloudObjectKey(id)),
            recentLimit: recentLimit,
            held: { [editHeld] ref in
                if await source.holdsCopy(ref) { return true }
                return await editHeld(ref)
            }
        ) { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self, self.epochs[id] == epoch else { return }
                self.snapshots[id] = snapshot
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }
        stores[id] = store
        let keeper = CloudPinKeeper(store: store) { [weak self] items in
            guard let self else { return }
            try await self.backgroundUpdate(items, source: source, store: store)
        }; keepers[id] = keeper
        Task {
            await store.publish(); await keeper.start()
        }
        return store
    }

    @discardableResult
    public func plan(keep urls: [URL], done: @escaping (Result<CloudKeepPlan, Error>) -> Void) -> () -> Void {
        let task = Task { @MainActor in
            do {
                var bytes: Int64 = 0, count = 0, available = Int64.max
                for (source, refs) in try grouped(urls) {
                    let store = try store(for: source)
                    let items = try await keepers[source.accountID]!.descendants(refs)
                    for item in items where !item.isFolder { bytes += item.size ?? 0; count += 1 }
                    let space = await store.space(); available = min(available, max(0, space.available - space.reserve))
                }
                try Task.checkCancellation()
                done(.success(CloudKeepPlan(bytes: bytes, items: count, available: available)))
            } catch { done(.failure(error)) }
        }
        return { task.cancel() }
    }
    @discardableResult
    public func downloadNow(_ urls: [URL], done: @escaping (Error?) -> Void) -> () -> Void {
        run(urls, pin: nil, done: done)
    }
    @discardableResult
    public func keep(_ on: Bool, _ urls: [URL], done: @escaping (Error?) -> Void = { _ in }) -> () -> Void {
        run(urls, pin: on, done: done)
    }
    private func grouped(_ urls: [URL]) throws -> [(CloudContentSource, [CloudItemRef])] {
        var groups: [String: (CloudContentSource, [CloudItemRef])] = [:]
        for url in urls {
            guard let source = source(for: url), let ref = source.ref(for: url) else { throw CloudContentError.unsupported }
            if groups[ref.account] == nil { groups[ref.account] = (source, []) }
            if groups[ref.account]?.1.contains(ref) != true { groups[ref.account]?.1.append(ref) }
        }
        return Array(groups.values)
    }
    private func run(_ urls: [URL], pin: Bool?, done: @escaping (Error?) -> Void) -> () -> Void {
        let task = Task { @MainActor in
            do {
                for (source, refs) in try grouped(urls) {
                    let store = try store(for: source)
                    if pin == false { try await store.unpin(refs); continue }
                    // Persist intent before network access, including while offline.
                    let cached = refs.compactMap { source.cachedItem($0) }
                    try await store.remember(cached)
                    if pin == true { try await store.pin(refs) }
                    let name = cached.first?.name ?? "files"
                    let title = pin == true ? "Keeping “\(name)” downloaded" : "Downloading offline copies"
                    let keeper = keepers[source.accountID]!
                    _ = try await operations.cloudTask(title: title, sources: urls) { context in
                        try await context.checkpoint()
                        let items = try await keeper.descendants(refs)
                        try await keeper.download(items, context: context)
                        return items.filter { !$0.isFolder }.map { source.url(for: $0) }
                    }
                }
                done(nil)
            } catch { done(error) }
        }
        return { task.cancel() }
    }
    /// Refusals known to the snapshot are returned immediately; byte removal runs off the main thread.
    public func removeDownload(_ urls: [URL]) -> [String] {
        var refused: [String] = []
        for url in urls {
            guard let source = source(for: url), let ref = source.ref(for: url), let store = try? store(for: source) else { continue }
            if let reason = removalDenial(url) { refused.append(reason); continue }
            if let parent = details(for: url).inheritedFrom {
                refused.append("Kept because “\(parent)” is kept downloaded."); continue
            }
            if let snapshot = snapshots[ref.account] {
                for item in snapshot.items.values where isDescendant(item.ref.item, of: ref.item, snapshot: snapshot) {
                    if let reason = removalDenial(source.url(for: item)) { refused.append(reason) }
                }
            }
            Task { @MainActor in
                do {
                    let snapshot = await store.snapshot()
                    let refs = snapshot.items.values.filter { item in
                        item.ref == ref || self.isDescendant(item.ref.item, of: ref.item, snapshot: snapshot)
                    }.map(\.ref)
                    if await source.holdsCopy(ref) { throw CloudContentError.heldForEditing }
                    try await store.unpin([ref])
                    for child in refs.isEmpty ? [ref] : refs {
                        do { try await store.remove([child], unpin: false) } catch CloudContentError.heldForEditing { continue }
                    }
                    NotificationCenter.default.post(name: Self.spaceChanged, object: nil)
                    await keepers[ref.account]?.resume()
                } catch { NotificationCenter.default.post(name: Self.changed, object: [url], userInfo: ["error": error.localizedDescription]) }
            }
        }
        return refused
    }
    private func isDescendant(_ id: String, of parent: String, snapshot: CloudOfflineSnapshot) -> Bool {
        var pending = snapshot.items[id]?.parents ?? [], seen: Set<String> = []
        while let next = pending.popLast() {
            if next == parent { return true }
            if seen.insert(next).inserted { pending += snapshot.items[next]?.parents ?? [] }
        }
        return false
    }
    private func sourceIDs(_ account: String) -> [String] {
        Set([account] + owners.compactMap { $0.value == account ? $0.key : nil }).sorted()
    }
    public func removeRecent(account: String, done: @escaping (Error?) -> Void) {
        let ids = sourceIDs(account)
        Task { @MainActor in
            do {
                for id in ids { try await stores[id]?.removeRecent(); await keepers[id]?.resume() }
                NotificationCenter.default.post(name: Self.spaceChanged, object: nil); done(nil)
            } catch { done(error) }
        }
    }
    /// Include team and shared namespaces even when no backend was registered to resolve their owner.
    @MainActor func dropboxSourceIDs(account: UUID) -> [String] {
        let prefix = "dropbox:" + account.uuidString.lowercased() + ":"
        return sources.keys.filter { $0.hasPrefix(prefix) }
    }
    @MainActor func oneDriveSourceIDs(account: UUID) -> [String] {
        let prefix = "onedrive:" + account.uuidString.lowercased() + ":"
        return sources.keys.filter { $0.hasPrefix(prefix) }
    }
    public func wipe(account: String, done: @escaping (Error?) -> Void = { _ in }) {
        var removed: [(CloudOfflineStore?, CloudPinKeeper?)] = []
        for id in sourceIDs(account) {
            if let source = sources[id] { retiredSources[id] = RetiredSource(source) }
            epochs[id] = nil
            backgroundTasks.removeValue(forKey: id)?.cancel(); backgroundPending[id] = nil
            removed.append((stores.removeValue(forKey: id), keepers.removeValue(forKey: id)))
            snapshots[id] = nil; sources[id] = nil; accountStatus[id] = nil; owners[id] = nil
        }
        Task { @MainActor in
            var failure: Error?
            for (store, keeper) in removed {
                await keeper?.stop()
                do { try await store?.wipe() } catch { failure = error }
            }
            done(failure); NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
}

/// What a folder's descendants hold in one snapshot: `details(for:)` of a folder.
struct CloudFolderTotals {
    var bytes: Int64 = 0
    var items = 0
    var totalBytes: Int64 = 0
    var totalItems = 0
    var error: String?
    var downloading = false
    /// Bytes downloaded so far, counting partial downloads by their fraction.
    var received = 0.0

    init() {}
    /// One item's own share.
    init(adding id: String, _ snapshot: CloudOfflineSnapshot) { add(id, snapshot) }
    mutating func add(_ id: String, _ snapshot: CloudOfflineSnapshot) {
        let child = snapshot.items[id]
        if let entry = snapshot.entries[id] { bytes += entry.size; items += 1 }
        if let child, !child.isFolder { totalBytes += child.size ?? 0; totalItems += 1 }
        if error == nil { error = snapshot.errors[id] }
        if let fraction = snapshot.progress[id] {
            downloading = true; received += fraction * Double(child?.size ?? 0)
        } else {
            received += Double(snapshot.entries[id]?.size ?? 0)
        }
    }
    /// Every folder's totals: each item is added to each of its ancestors once (O(items × depth) per snapshot).
    static func all(_ snapshot: CloudOfflineSnapshot) -> [String: CloudFolderTotals] {
        var totals: [String: CloudFolderTotals] = [:]
        for id in snapshot.items.keys {
            var queue = snapshot.items[id]?.parents ?? [], seen: Set<String> = []
            while let parent = queue.popLast() {
                guard seen.insert(parent).inserted else { continue }
                totals[parent, default: CloudFolderTotals()].add(id, snapshot)
                queue += snapshot.items[parent]?.parents ?? []
            }
        }
        return totals
    }
}

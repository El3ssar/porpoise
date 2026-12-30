import Foundation
import PorpoiseCore

/// OneDrive policy behind the same account/edit/search/offline contracts the UI uses for every provider.
public final class OneDriveCloudBackend: CloudBackend {
    public var onChange: (() -> Void)?
    public let store: OneDriveAccountStore
    private var quotas: [UUID: OneDriveClient.Quota] = [:]
    private var fetchingQuota: Set<UUID> = []
    private var quotaRefresh: CloudQuotaRefresh?
    private var providers: [UUID: OneDriveProvider] = [:]
    private var foreground = false
    private var removing: Set<UUID> = []
    private var paused: Set<UUID> = []
    private var holding: Set<UUID> = []
    private var monitor: Task<Void, Never>?
    /// Folders above a location being read once (by account, drive and item), so drawing doesn't ask again.
    private var ancestorFetches: Set<String> = []
    @MainActor public init(store: OneDriveAccountStore) {
        self.store = store
        quotaRefresh = CloudQuotaRefresh { [weak self] in self?.refreshQuotas() }
        store.onChange = { [weak self] in self?.install() }
        install()
        // Reconcile changes made outside Settings as well. Each client also checks eligibility at request time.
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                self?.reconcileSettings()
            }
        }
    }
    deinit { monitor?.cancel() }

    @MainActor private func reconcileSettings() {
        for account in store.accounts where !holding.contains(account.id) && !removing.contains(account.id) {
            guard let client = store.client(for: account.id) else { continue }
            if store.needsHold(account.id) || paused.contains(account.id) == client.eligible() {
                install()
                return
            }
        }
    }

    @MainActor private func pause(_ client: OneDriveClient) {
        let id = client.accountID
        guard !paused.contains(id), holding.insert(id).inserted else { return }
        store.setHold(id, true)
        let provider = providers.removeValue(forKey: id)
        provider?.setActive(false)
        if provider != nil { RemoteFS.registerCloud(nil, for: OneDriveLocation(accountID: id).url) }
        quotas[id] = nil
        let owner = provider ?? OneDriveProvider(client: client)
        CloudEditing.shared.hold(client.edits, additional: { try await owner.sharedEditClients().map(\.edits) }) { [weak self] success in
            guard let self else { return }
            self.holding.remove(id)
            guard success, self.store.client(for: id) === client else { return }
            self.store.setHold(id, false)
            self.paused.insert(id)
            if client.eligible() { self.install() }
        }
    }

    private func install() {
        MainActor.assumeIsolated {
            let live = Set(store.accounts.map(\.id))
            paused.formIntersection(live)
            let registered = store.accounts.filter { account in
                if removing.contains(account.id) { return true }
                guard let client = store.client(for: account.id), !holding.contains(account.id) else { return false }
                guard client.eligible(), !store.needsHold(account.id) else { pause(client); return false }
                paused.remove(account.id)
                return true
            }
            reconcileCloudProviders(
                registered, id: \.id, installedIDs: Array(providers.keys),
                client: store.client(for:), currentClient: { providers[$0]?.client },
                remove: { id in
                    RemoteFS.registerCloud(nil, for: OneDriveLocation(accountID: id).url); providers[id] = nil; quotas[id] = nil
                },
                install: { account, client in
                    providers[account.id]?.setActive(false)
                    let provider = OneDriveProvider(client: client); providers[account.id] = provider
                    RemoteFS.registerCloud(provider, for: OneDriveLocation(accountID: account.id).url)
                    CloudEditing.shared.restore(client)
                    Task { @MainActor [weak self] in
                        guard let shared = try? await provider.sharedEditClients(),
                            self?.providers[account.id] === provider, client.eligible()
                        else { return }
                        for drive in shared { CloudEditing.shared.restore(drive) }
                    }
                    fetchQuota(account.id)
                    if foreground { provider.setActive(true) }
                    client.onFreshness = { [weak self, weak client] in
                        Task { @MainActor [weak client] in
                            guard let self, let client, self.providers[account.id]?.client === client else { return }
                            NotificationCenter.default.post(name: CloudAccounts.remoteChanged, object: self.key(account))
                        }
                    }
                })
        }
        onChange?()
    }
    private func accountKey(_ id: UUID) -> String? { MainActor.assumeIsolated { store.accounts.first { $0.id == id }.map(key) } }
    private func key(_ account: OneDriveAccount) -> String { "onedrive:" + account.id.uuidString.lowercased() + ":" + account.driveID }
    private func account(_ key: String) -> OneDriveAccount? { MainActor.assumeIsolated { store.accounts.first { self.key($0) == key } } }
    private func provider(_ url: URL) -> OneDriveProvider? {
        guard let location = OneDriveLocation(url: url), !location.itemID.hasPrefix("collection:"),
            !removing.contains(location.accountID), let provider = providers[location.accountID], provider.client.eligible()
        else { return nil }
        return provider
    }
    public var accounts: [CloudAccount] {
        MainActor.assumeIsolated {
            store.accounts.map { account in
                CloudAccount(
                    id: key(account), provider: .oneDrive, email: account.email, displayName: account.displayName,
                    quotaUsed: quotas[account.id]?.used, quotaTotal: quotas[account.id]?.total, sharedDriveCount: 0,
                    status: providers[account.id] == nil ? .signInNeeded : (store.status[account.id] ?? .ok))
            }
        }
    }
    public func connect(
        _ provider: CloudProvider, openBrowser: @escaping (URL) -> Void, done: @escaping (Result<CloudAccount, CloudConnectError>) -> Void
    ) -> () -> Void {
        authenticate(nil, openBrowser: openBrowser) { result in done(result) }
    }
    private func authenticate(
        _ expected: OneDriveAccount?, openBrowser: @escaping (URL) -> Void, done: @escaping (Result<CloudAccount, CloudConnectError>) -> Void
    ) -> () -> Void {
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let account = try await store.connect(expected: expected, openBrowser: { openBrowser($0) }); install()
                guard let connected = accounts.first(where: { $0.id == self.key(account) }) else { throw OneDriveError.reconnect }
                setActive(true); done(.success(connected))
            } catch {
                done(.failure(.from(error) { id in self.accountKey(id).flatMap { key in self.accounts.first { $0.id == key } } }))
            }
        }
        return { task.cancel() }
    }
    public func signInAgain(_ id: String, openBrowser: @escaping (URL) -> Void, done: @escaping (Result<Void, CloudConnectError>) -> Void) -> () ->
        Void
    {
        guard let account = account(id) else { done(.failure(.failed("This account is no longer connected."))); return {} }
        return authenticate(account, openBrowser: openBrowser) { done($0.map { _ in () }) }
    }
    public func remove(_ id: String, done: @escaping (Error?) -> Void) {
        guard let account = account(id) else { done(nil); return }
        Task { @MainActor in
            guard !holding.contains(account.id), removing.insert(account.id).inserted else { done(CloudJournalError.busy); return }
            defer { removing.remove(account.id) }
            let current = providers[account.id]
            do {
                await current?.stopFeeds()
                try await store.disconnect(account.id); install(); done(nil)
            } catch {
                if foreground, let current, providers[account.id] === current, current.client.eligible() { current.setActive(true) }
                done(error)
            }
        }
    }
    public func url(_ id: String, root: CloudRoot) -> URL {
        guard root == .myDrive, let account = account(id) else { return URL(string: "cloud-disconnected:///")! }
        return OneDriveLocation(accountID: account.id, driveID: account.driveID).url
    }
    public func accountID(for url: URL) -> String? {
        guard let location = OneDriveLocation(url: url) else { return nil }
        return MainActor.assumeIsolated { store.accounts.first { $0.id == location.accountID }.map(key) }
    }
    public func info(for url: URL) -> CloudItemInfo? {
        guard let file = provider(url)?.metadata(url) else { return nil }
        return CloudItemInfo(name: file.name, isFolder: file.isFolder)
    }
    public func permissions(for url: URL) -> CloudPermissions? {
        guard let location = OneDriveLocation(url: url), provider(url) != nil else { return nil }
        let file = provider(url)?.metadata(url)
        if let file, file.isShortcut { return CloudPermissions(canCopy: false, name: file.name) }
        return CloudPermissions(
            canAddChildren: location.itemID.isEmpty || file?.isFolder == true, canRename: file != nil && file?.isRoot == false,
            canTrash: file != nil && file?.isRoot == false, canMove: file != nil && file?.isRoot == false, canCopy: true, name: file?.name)
    }
    public func content(for accountID: String) -> CloudContentSource? { account(accountID).flatMap { providers[$0.id]?.client.contentSource } }
    public func content(for url: URL) -> CloudContentSource? { try? provider(url)?.scoped(url).contentSource }
    public func savedAt(for folder: URL) -> Date? {
        guard let location = OneDriveLocation(url: folder), let client = try? provider(folder)?.scoped(folder) else { return nil }
        return client.metadataCache.snapshot(location.itemID)?.savedAt
    }
    public func createFolder(named name: String, in folder: URL, done: @escaping (Result<FileItem, Error>) -> Void) {
        run(folder, done: done) { provider in
            let client = try provider.scoped(folder)
            return provider.item(try await client.createFolder(name: name, parentID: provider.folderID(folder)), client: client)
        }
    }
    public func rename(_ url: URL, to name: String, done: @escaping (Result<FileItem, Error>) -> Void) {
        run(url, done: done) { provider in
            let client = try provider.scoped(url); let file = try await client.metadata(provider.location(url).itemID)
            return provider.item(try await client.rename(file, to: name), client: client)
        }
    }
    private func run<T>(_ url: URL, done: @escaping (Result<T, Error>) -> Void, work: @escaping (OneDriveProvider) async throws -> T) {
        guard let provider = provider(url) else { done(.failure(OneDriveError.reconnect)); return }
        Task { @MainActor in
            do { let result = try await work(provider); done(.success(result)); changed(url) } catch { done(.failure(Self.editError(error))) }
        }
    }
    /// Deletes go to OneDrive's recycle bin, but there's no Undo here; the caller has confirmed that.
    public func trash(_ urls: [URL], done: @escaping ([URL], Error?) -> Void) {
        Task { @MainActor in
            var removed: [URL] = []; var failure: Error?
            for url in urls {
                do {
                    guard let provider = provider(url) else { throw OneDriveError.reconnect }
                    let client = try provider.scoped(url); let file = try await client.metadata(provider.location(url).itemID)
                    _ = try await client.delete(file, confirmedWithoutUndo: true); removed.append(url); changed(url)
                } catch { failure = Self.editError(error) }
            }
            done(removed, failure)
        }
    }
    public func untrash(_ urls: [URL], done: @escaping ([URL], Error?) -> Void) { done([], OneDriveError.unsupportedUndo) }
    public func avatar(_ id: String, done: @escaping (Data?) -> Void) { done(nil) }
    /// Tries each account until one can see the linked item.
    public func resolveLink(_ text: String, done: @escaping (CloudLinkResult) -> Void) {
        guard CloudProviderDescriptor.linkProvider(text)?.provider == .oneDrive, let link = URL(string: text.trimmingCharacters(in: .whitespaces))
        else { done(.notALink); return }
        let clients = MainActor.assumeIsolated { store.accounts.compactMap { providers[$0.id]?.client } }
        Task { @MainActor [weak self] in
            for client in clients {
                guard client.eligible(), let item = try? await client.sharedLink(link), !item.isShortcut,
                    let provider = self?.providers[client.accountID], provider.client === client, client.eligible()
                else { continue }
                provider.drive(item.driveID).metadataCache.remember([item])
                let url = provider.item(item, client: client).url
                done(item.isFolder ? .folder(url) : .file(url))
                return
            }
            done(.noAccess)
        }
    }
    /// OneDrive locations name only the item: its folders are found by parent ID among the items already read, and the
    /// ones not read yet are fetched (they show the next time the location is drawn).
    public func ancestors(of url: URL) -> [URL] {
        guard let provider = provider(url), let location = try? provider.location(url), let client = try? provider.scoped(url),
            !location.itemID.isEmpty, !location.itemID.hasPrefix("collection:")
        else { return [] }
        let root = OneDriveLocation(accountID: location.accountID, driveID: location.driveID).url
        guard var file = client.metadataCache.file(location.itemID) else {
            fetchAncestors([location.itemID], client: client, account: location.accountID)
            return [root]
        }
        var chain: [URL] = [], seen: Set<String> = [file.id]
        while let parent = file.parentID, parent != client.rootID, seen.insert(parent).inserted {
            guard let folder = client.metadataCache.file(parent) else {
                fetchAncestors([parent], client: client, account: location.accountID); break
            }
            if folder.isRoot { break }
            chain.insert(provider.item(folder, client: client).url, at: 0); file = folder
        }
        if client.rootID == nil { fetchAncestors([""], client: client, account: location.accountID) }
        return [root] + chain
    }
    private func fetchAncestors(_ ids: [String], client: OneDriveClient, account: UUID) {
        let key = client.accountID.uuidString + client.driveID + "\n"
        let wanted = ids.filter { !ancestorFetches.contains(key + $0) }
        guard !wanted.isEmpty else { return }
        wanted.forEach { ancestorFetches.insert(key + $0) }
        Task { @MainActor [weak self] in
            for id in wanted { _ = try? await client.metadata(id) }
            guard let self else { return }
            wanted.forEach { self.ancestorFetches.remove(key + $0) }
            guard let onedrive = store.accounts.first(where: { $0.id == account }), providers[account]?.drive(client.driveID) === client else {
                return
            }
            NotificationCenter.default.post(name: CloudAccounts.remoteChanged, object: self.key(onedrive))
        }
    }
    public func search(
        _ text: String, in folder: URL, everywhere: Bool, contents: Bool, pageToken: String?, done: @escaping (Result<CloudSearchPage, Error>) -> Void
    ) -> () -> Void {
        let task = Task { @MainActor in
            do {
                guard let provider = provider(folder) else { throw OneDriveError.reconnect }
                let client = try provider.scoped(folder)
                let id = everywhere ? "" : try provider.folderID(folder)
                let page = try await client.search(text, in: id, cursor: pageToken)
                let parent = id.isEmpty ? client.rootID : id
                let items = page.items.filter { everywhere || $0.parentID == parent }.map { provider.item($0, client: client) }
                try Task.checkCancellation(); done(.success(CloudSearchPage(items: items, nextPageToken: page.cursor)))
            } catch { if !Task.isCancelled { done(.failure(error)) } }
        }
        return { task.cancel() }
    }
    @MainActor private func refreshQuotas() { for account in store.accounts { fetchQuota(account.id) } }
    @MainActor private func fetchQuota(_ id: UUID) {
        guard !removing.contains(id), let client = providers[id]?.client, client.eligible(), fetchingQuota.insert(id).inserted else { return }
        Task { @MainActor [weak self] in
            defer { self?.fetchingQuota.remove(id) }
            guard let value = try? await client.quota(), self?.providers[id]?.client === client, client.eligible() else { return }
            self?.quotas[id] = value; self?.onChange?()
        }
    }
    public func checkForChanges(_ id: String?) {
        MainActor.assumeIsolated {
            for account in store.accounts where id == nil || key(account) == id { fetchQuota(account.id) }
        }
        for (uuid, provider) in providers where !removing.contains(uuid) && (id == nil || account(id!)?.id == uuid) {
            Task { try? await provider.checkForChanges() }
        }
    }
    public func setActive(_ active: Bool) {
        foreground = active
        MainActor.assumeIsolated { quotaRefresh?.setActive(active && !providers.isEmpty) }
        for (id, provider) in providers where !removing.contains(id) { provider.setActive(active) }
    }
    private func changed(_ url: URL) { NotificationCenter.default.post(name: CloudAccounts.remoteChanged, object: accountID(for: url)) }
    /// OneDrive's error as the message bar says it after "Couldn’t rename “Q3”.", as Drive's and Dropbox's are.
    static func editError(_ error: Error) -> Error {
        switch error as? OneDriveError {
        case .reconnect: return CloudEditError.denied("Sign in to OneDrive again to make changes.")
        case .offline: return CloudEditError.denied("You’re offline. Nothing was changed.")
        case .notFound: return CloudEditError.denied("It’s no longer in OneDrive, or no longer shared with you.")
        case .conflict: return CloudEditError.denied("An item with that name is already there, or it changed meanwhile.")
        case .api(429, _), .http(429), .api(503, _): return CloudEditError.denied("OneDrive is busy. Try again in a moment.")
        case .api(403, _): return CloudEditError.denied("You don’t have permission to change this in OneDrive.")
        default: return error
        }
    }
}

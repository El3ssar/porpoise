import Combine
import Foundation
import PorpoiseCore

/// Google Drive accounts (DriveAccountStore) as the app's cloud accounts: adds what the screens need on top, the
/// quota, the shared drives, a cached picture, sharing details and pasted links.
public final class DriveCloudBackend: CloudBackend {
    public var onChange: (() -> Void)?
    let store: DriveAccountStore
    var quotaRefresh: CloudQuotaRefresh?
    private var watch: AnyCancellable?
    /// Quota and shared drives per account, refreshed at launch, on reload and while active.
    private var details: [UUID: (used: Int64?, total: Int64?, drives: Int)] = [:]
    private var fetching: Set<UUID> = []
    /// Pasted folders' parents being read, and parents this account can't read (above a folder shared with it).
    private var ancestorFetches: Set<String> = []
    private var unreachableParents: Set<String> = []
    /// Where account pictures are kept between launches.
    private let avatarFolder: URL
    private let automaticQuota: Bool

    @MainActor
    public init(store: DriveAccountStore, avatarFolder: URL? = nil, automaticQuota: Bool = true) {
        self.automaticQuota = automaticQuota
        self.store = store
        self.avatarFolder = avatarFolder ?? Settings.cachesFolder.appendingPathComponent("avatars")
        if automaticQuota { quotaRefresh = CloudQuotaRefresh { [weak self] in self?.refreshQuotas(recount: false) } }
        watch = store.objectWillChange.sink { [weak self] _ in
            // Published values change after this fires.
            DispatchQueue.main.async { self?.storeChanged() }
        }
        // Accounts restored at launch: their quota and shared drives.
        DispatchQueue.main.async { [weak self] in self?.storeChanged() }
    }

    private func storeChanged() {
        MainActor.assumeIsolated {
            for a in store.accounts where details[a.id] == nil { fetchDetails(a.id) }
        }
        onChange?()
    }

    public var accounts: [CloudAccount] {
        MainActor.assumeIsolated {
            store.accounts.map { a in
                let d = details[a.id]
                return CloudAccount(
                    id: Self.key(a.id), email: a.email, displayName: a.displayName, photoURL: a.photoURL, quotaUsed: d?.used,
                    quotaTotal: d?.total, sharedDriveCount: d?.drives ?? 0, status: store.status[a.id] ?? .ok,
                    // Unknown until the grant is checked: assume yes, so "Allow Changes" never flashes at launch.
                    canWrite: store.writeAccess[a.id] != false)
            }
        }
    }

    /// Account ids as they appear in locations (lowercased, like the URL's host).
    static func key(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func uuid(_ key: String) -> UUID? { UUID(uuidString: key) }

    private func account(_ key: String) -> DriveAccount? {
        guard let id = uuid(key) else { return nil }
        return MainActor.assumeIsolated { store.accounts.first { $0.id == id } }
    }

    /// `recount`: list the shared drives again too. The timer that refreshes quotas while active doesn't: that listing
    /// is every shared drive, every 45 seconds. Coming to the front and reloading do.
    @MainActor func refreshQuotas(_ id: String? = nil, recount: Bool = true) {
        for account in store.accounts where id == nil || Self.key(account.id) == id { fetchDetails(account.id, recount: recount) }
    }

    @MainActor private func fetchDetails(_ id: UUID, recount: Bool = true) {
        guard automaticQuota, let client = store.client(for: id), fetching.insert(id).inserted else { return }
        let known = recount ? nil : details[id]?.drives
        Task { @MainActor [weak self] in
            defer { self?.fetching.remove(id) }
            guard let info = try? await client.accountInfo() else { return }
            var drives = 0
            if info.hasSharedDrives {
                if let known, known > 0 {
                    drives = known
                } else {
                    drives = (try? await client.list(DriveLocation(accountID: id, collection: .sharedDrives)).count) ?? 1
                }
            }
            guard self?.store.client(for: id) === client else { return }
            self?.details[id] = (info.storageUsed, info.storageLimit, drives)
            self?.onChange?()
        }
    }

    // MARK: Sign-in

    public func connect(
        _ provider: CloudProvider, openBrowser: @escaping (URL) -> Void, done: @escaping (Result<CloudAccount, CloudConnectError>) -> Void
    ) -> () -> Void {
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let a = try await self.store.connect(openBrowser: { openBrowser($0) })
                self.fetchDetails(a.id)
                done(
                    .success(
                        self.accounts.first { $0.id == Self.key(a.id) }
                            ?? CloudAccount(id: Self.key(a.id), email: a.email, displayName: a.displayName)))
            } catch {
                done(.failure(self.connectError(error)))
            }
        }
        return { task.cancel() }
    }

    private func connectError(_ error: Error) -> CloudConnectError {
        .from(error, cancelled: { ($0 as? DriveError) == .oauthCancelled }) { id in self.accounts.first { $0.id == Self.key(id) } }
    }

    public func signInAgain(_ id: String, openBrowser: @escaping (URL) -> Void, done: @escaping (Result<Void, CloudConnectError>) -> Void)
        -> () -> Void
    {
        guard let a = account(id) else { done(.failure(.failed("This account is no longer connected."))); return {} }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.reauthorize(a, openBrowser: { openBrowser($0) })
                done(.success(()))
            } catch {
                done(.failure(self.connectError(error)))
            }
        }
        return { task.cancel() }
    }

    public func remove(_ id: String, done: @escaping (Error?) -> Void) {
        guard let a = account(id) else { done(nil); return }
        Task { @MainActor in
            var failure: Error?
            do { try await store.disconnect(a) } catch { failure = error }
            if store.client(for: a.id) == nil {
                details[a.id] = nil
                do { try FileManager.default.removeItem(at: avatarFile(Self.key(a.id))) } catch let error as CocoaError
                    where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
                {} catch { failure = error }
            }
            done(failure)
        }
    }

    // MARK: Locations

    public func url(_ id: String, root: CloudRoot) -> URL {
        let collection: DriveLocation.Collection
        switch root {
        case .myDrive: collection = .myDrive
        case .sharedWithMe: collection = .sharedWithMe
        case .sharedDrives: collection = .sharedDrives
        }
        return DriveLocation(accountID: uuid(id) ?? UUID(), collection: collection).url
    }

    /// Locations carry their folders (my-drive/<id>/<id>/), except a pasted folder link (folder/<id>): its parents
    /// are read from Drive, and the chain shows once they are (`remoteChanged`). Until then it's empty, never guessed.
    public func ancestors(of url: URL) -> [URL] {
        guard url.pathComponents.dropFirst().first == "folder", let location = DriveLocation(url: url),
            case .folder(let id, _) = location.collection
        else { return CloudAncestry.fromPath(url) }
        return MainActor.assumeIsolated {
            guard let client = store.client(for: location.accountID) else { return [] }
            switch DriveAncestry.resolve(id, account: location.accountID, file: client.cachedFile(id:), unreachable: unreachableParents) {
            case .found(let urls): return urls
            case .missing:
                fetchAncestors(of: id, client: client, account: location.accountID)
                return []
            }
        }
    }

    /// Reads the files the chain still needs, one after another, then tells the screens.
    @MainActor private func fetchAncestors(of id: String, client: DriveClient, account: UUID) {
        let key = Self.key(account) + "/" + id
        guard ancestorFetches.insert(key).inserted else { return }
        Task { @MainActor [weak self] in
            defer { self?.ancestorFetches.remove(key) }
            for _ in 0..<64 {
                guard let self else { return }
                guard
                    case .missing(let next) = DriveAncestry.resolve(
                        id, account: account, file: client.cachedFile(id:), unreachable: self.unreachableParents)
                else { break }
                do { _ = try await client.file(next) } catch {
                    // A parent this account can't read: the folder below it was shared with it. The item itself, or
                    // being offline: try again the next time the location is drawn.
                    guard next != id, next != "root", (error as? DriveError) == .notFound || (error as? DriveError) == .permissionDenied else {
                        return
                    }
                    self.unreachableParents.insert(next)
                }
            }
            NotificationCenter.default.post(name: CloudAccounts.remoteChanged, object: Self.key(account))
        }
    }

    public func accountID(for url: URL) -> String? { DriveLocation(url: url).map { Self.key($0.accountID) } }

    public func info(for url: URL) -> CloudItemInfo? {
        guard let location = DriveLocation(url: url), let file = (RemoteFS.provider(for: url) as? DriveProvider)?.metadata(for: url) else {
            return nil
        }
        let me = MainActor.assumeIsolated { store.accounts.first { $0.id == location.accountID }?.email.lowercased() }
        return Self.info(file, me: me)
    }

    /// What the screens show about a Drive item, from its metadata. `me`: the account's email.
    static func info(_ file: DriveFile, me: String?) -> CloudItemInfo {
        let owner = file.owners?.first
        let permissions = file.permissions ?? []
        let people = permissions.filter { $0.type != "anyone" && $0.role != "owner" }
        let anyone = permissions.first { $0.type == "anyone" }
        var access: CloudItemInfo.Access?
        if let me, owner?.emailAddress?.lowercased() == me {
            access = .owner
        } else if let role = permissions.first(where: { $0.emailAddress?.lowercased() == me && me != nil })?.role ?? anyone?.role {
            access = Self.access(role)
        }
        return CloudItemInfo(
            ownerName: owner?.displayName, ownerEmail: owner?.emailAddress, access: access,
            sharedWithCount: file.permissions == nil ? nil : people.count,
            sharedWithNames: people.prefix(3).compactMap { $0.displayName ?? $0.emailAddress },
            anyoneWithLink: anyone.map { "can " + (Self.access($0.role).map(Self.verb) ?? "view") },
            modifiedBy: file.lastModifyingUser?.displayName, sharedBy: file.sharingUser?.displayName,
            webLink: file.webViewLink ?? (file.isFolder ? URL(string: "https://drive.google.com/drive/folders/\(file.id)") : nil),
            isWebDocument: file.isGoogleDocument, kind: Self.kind(file.mimeType), name: file.name, isFolder: file.isFolder)
    }

    static func access(_ role: String?) -> CloudItemInfo.Access? {
        switch role {
        case "owner": return .owner
        case "organizer", "fileOrganizer", "writer": return .editor
        case "commenter": return .commenter
        case "reader": return .viewer
        default: return nil
        }
    }

    private static func verb(_ a: CloudItemInfo.Access) -> String {
        switch a {
        case .owner, .editor: return "edit"
        case .commenter: return "comment"
        case .viewer: return "view"
        }
    }

    /// "Google Sheets spreadsheet" for Google's own types; nil for ordinary files (their type says it).
    static func kind(_ mimeType: String) -> String? {
        switch mimeType.replacingOccurrences(of: "application/vnd.google-apps.", with: "") {
        case "document": return "Google Docs document"
        case "spreadsheet": return "Google Sheets spreadsheet"
        case "presentation": return "Google Slides presentation"
        case "form": return "Google Forms form"
        case "drawing": return "Google Drawings drawing"
        case "site": return "Google Sites site"
        case "jam": return "Jamboard"
        case "map": return "Google My Maps map"
        default: return nil
        }
    }

    /// Tries each account until one can see the item.
    public func resolveLink(_ text: String, done: @escaping (CloudLinkResult) -> Void) {
        guard let u = URL(string: text.trimmingCharacters(in: .whitespaces)), let link = DriveLink(url: u) else { done(.notALink); return }
        let ids = MainActor.assumeIsolated { store.accounts.map(\.id) }
        Task { @MainActor [weak self] in
            for id in ids {
                guard let client = self?.store.client(for: id), let file = try? await client.file(link.itemID, resourceKey: link.resourceKey)
                else { continue }
                let location = file.location(accountID: id)
                done(file.isFolder ? .folder(location.url) : .file(file.webViewLink ?? location.url))
                return
            }
            done(.noAccess)
        }
    }

    // MARK: Pictures

    private func avatarFile(_ id: String) -> URL { avatarFolder.appendingPathComponent(id + ".img") }

    /// The cached picture, else downloaded once (https only) and kept.
    public func avatar(_ id: String, done: @escaping (Data?) -> Void) {
        guard let a = account(id), let client = MainActor.assumeIsolated({ store.client(for: a.id) }) else { done(nil); return }
        let file = avatarFile(Self.key(a.id))
        if let d = try? Data(contentsOf: file) { done(d); return }
        guard let photo = a.photoURL, photo.scheme == "https" else { done(nil); return }
        Task { @MainActor [weak self] in
            // Use the ephemeral cloud transport. Serialize publication with removal so a
            // response from a disconnected or replaced client cannot restore its cache.
            guard let (picture, response) = try? await client.http.transport.withoutRedirects.response(URLRequest(url: photo)),
                response.statusCode == 200, let self, self.store.client(for: a.id) === client
            else { done(nil); return }
            try? FileManager.default.createDirectory(at: self.avatarFolder, withIntermediateDirectories: true)
            try? picture.write(to: file, options: .atomic)
            done(picture)
        }
    }
}

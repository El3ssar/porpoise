#if M10_INTERFACE
import AppKit
import PorpoiseCore
import PorpoiseTestSupport
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings)
struct ConnectedInterfaceTests {
    static func productionPair(
        provider: CloudProvider, ids: [UUID], scratch: URL,
        list: @escaping (UUID, URLRequest) throws -> String
    ) throws -> CloudBackend {
        let defaults = try #require(Settings.store as? MemoryDefaults)
        let credentials = MemoryCredentials()
        let tokenURL = URL(string: "https://fixture.invalid/token")!
        let send: CloudHTTPTransport.Send = { request in
            let url = try #require(request.url)
            let json: [String: Any]
            if provider == .googleDrive && url == tokenURL {
                let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
                let token = try #require(URLComponents(string: "?" + body)?.queryItems?.first { $0.name == "refresh_token" }?.value)
                try #require(ids.contains { ConnectedCloudRequest.fixtureMarker(provider, $0) == token })
                json = ["access_token": token, "expires_in": 3600, "token_type": "Bearer"]
            } else {
                let bearer = request.value(forHTTPHeaderField: "Authorization")
                let id = try #require(ids.first { bearer == "Bearer " + ConnectedCloudRequest.fixtureMarker(provider, $0) })
                if provider == .googleDrive {
                    if request.httpMethod == "GET", url.host == "www.googleapis.com",
                        ["/drive/v3/files/test", "/drive/v3/files/uncached"].contains(url.path)
                    {
                        // Drive resolves a folder (including shortcut targets) before listing it.
                        json = [
                            "id": url.lastPathComponent, "name": url.lastPathComponent,
                            "mimeType": "application/vnd.google-apps.folder",
                        ]
                    } else {
                        let name = try list(id, request)
                        json = ["files": [["id": name, "name": name, "mimeType": "text/plain", "size": "1", "version": "1"]]]
                    }
                } else {
                    let name = try list(id, request)
                    json = [
                        "cursor": "fixture", "has_more": false,
                        "entries": [
                            [
                                ".tag": "file", "id": "id:" + name, "name": name, "rev": "1", "size": 1,
                                "path_lower": "/test/" + name.lowercased(), "path_display": "/test/" + name,
                            ]
                        ],
                    ]
                }
            }
            return (
                try JSONSerialization.data(withJSONObject: json), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        if provider == .googleDrive {
            let records = CloudAccountRecords<DriveAccount>(defaults: defaults, key: "googleDriveAccounts", clientField: "clientID")
            try records.save(
                ids.map { id in
                    try credentials.save(ConnectedCloudRequest.fixtureMarker(provider, id), clientID: "fixture", accountID: id)
                    return .init(account: DriveAccount(id: id, subject: id.uuidString, email: "", displayName: "Fixture"), clientID: "fixture")
                })
            let store = DriveAccountStore(
                defaults: defaults, credentials: credentials, http: DriveHTTP(send: send),
                configuration: DriveOAuthConfiguration(clientID: "fixture", tokenURL: tokenURL),
                automaticPolling: false)
            return DriveCloudBackend(store: store, avatarFolder: scratch, automaticQuota: false)
        }
        try #require(provider == .dropbox)
        let records = CloudAccountRecords<DropboxAccount>(defaults: defaults, key: "dropboxAccounts", clientField: "appKey")
        try records.save(
            ids.enumerated().map { index, id in
                let namespace = String(9001 + index)
                return .init(
                    account: DropboxAccount(
                        id: id, accountID: id.uuidString, email: "", displayName: "Fixture",
                        rootNamespaceID: namespace, homeNamespaceID: namespace), clientID: "fixture")
            })
        let store = DropboxAccountStore(
            defaults: defaults, credentials: credentials, directory: scratch.standardizedFileURL,
            http: CloudHTTPTransport(send: send))
        for id in ids {
            let client = try #require(store.client(for: id))
            client.isolatedToken = { ConnectedCloudRequest.fixtureMarker(provider, id) }
        }
        return DropboxCloudBackend(store: store, editing: CloudEditCoordinator(), automaticQuota: false)
    }

    private final class CachedSource: LocationContentSource {
        let location: URL
        let row: FileItem
        var deliver: ((LocationListing) -> Void)?
        init(_ url: URL) { location = url; row = FileItem(url: url.appendingPathComponent("cached"), name: "cached", isDirectory: false) }
        var traits: LocationTraits { .init(prunesSelection: true, paintsCache: true) }
        func cached(_ folder: URL) -> [FileItem]? { [row] }
        func load(_ folder: URL, expanded: Set<URL>, deliver: @escaping (LocationListing) -> Void) -> LocationLoad {
            self.deliver = deliver
            return LocationLoad()
        }
    }

    @Test func offlineListingSurvivesAndRefreshesOnce() async throws {
        _ = NSApplication.shared
        let a = CloudAccount(id: UUID().uuidString.lowercased(), email: "", displayName: "A", status: .offline)
        let b = CloudAccount(id: UUID().uuidString.lowercased(), email: "", displayName: "B")
        let backend = DemoCloudBackend(accounts: [a, b]), old = CloudAccounts.shared.backend
        CloudAccounts.shared.backend = backend
        defer { CloudAccounts.shared.backend = old }
        let url = backend.url(a.id, root: .myDrive), other = backend.url(b.id, root: .myDrive)
        let pane = ViewContainer(url: url, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        let source = CachedSource(url)
        pane.model.sourceFactory = { _, _ in source }
        var refresh = [URL]()
        pane.reconnectReload = { refresh.append($0) }
        pane.reload()
        try #require(await poll { source.deliver != nil && !pane.model.items.isEmpty })
        pane.model.selection = [source.row.url]
        source.deliver?(.init(part: .end, error: .provider("Offline")))
        pane.cloudAccountsChanged()
        #expect(pane.offlineNotice == a.id && !pane.messageBar.isHidden)
        backend.setStatus(b.id, .offline)
        backend.setStatus(b.id, .ok)
        pane.cloudAccountsChanged()
        #expect(refresh.isEmpty && pane.model.selection == [source.row.url])
        backend.setStatus(a.id, .ok)
        for _ in 0..<3 { NotificationCenter.default.post(name: CloudAccounts.changed, object: nil) }
        try #require(await poll { !refresh.isEmpty })
        #expect(refresh == [url] && !refresh.contains(other))
        #expect(pane.model.rows.map { $0.item.url } == [source.row.url])
    }

    private final class DeferredSignIn: CloudBackend {
        let accounts: [CloudAccount]
        var onChange: (() -> Void)?
        var reply: ((Result<Void, CloudConnectError>) -> Void)?
        init(_ ids: [UUID]) {
            accounts = ids.map { CloudAccount(id: $0.uuidString.lowercased(), email: "", displayName: "Fixture", status: .signInNeeded) }
        }
        func url(_ id: String, root: CloudRoot) -> URL { DriveLocation(accountID: UUID(uuidString: id)!).url }
        func accountID(for url: URL) -> String? { url.host }
        func info(for url: URL) -> CloudItemInfo? { nil }
        func avatar(_ id: String, done: @escaping (Data?) -> Void) { done(nil) }
        func resolveLink(_ text: String, done: @escaping (CloudLinkResult) -> Void) { done(.noAccess) }
        func connect(
            _ provider: CloudProvider, openBrowser: @escaping (URL) -> Void,
            done: @escaping (Result<CloudAccount, CloudConnectError>) -> Void
        ) -> () -> Void {
            Issue.record("Unexpected connection"); return {}
        }
        func signInAgain(
            _ id: String, openBrowser: @escaping (URL) -> Void,
            done: @escaping (Result<Void, CloudConnectError>) -> Void
        ) -> () -> Void {
            reply = done
            return {}
        }
        func remove(_ id: String, done: @escaping (Error?) -> Void) { Issue.record("Unexpected removal") }
    }

    private func checkLateSignIn() throws {
        let first = UUID(), second = UUID()
        let deferred = DeferredSignIn([first, second]), old = CloudAccounts.shared.backend
        CloudAccounts.shared.backend = deferred
        defer { CloudAccounts.shared.backend = old }
        let a = DriveLocation(accountID: first).url, b = DriveLocation(accountID: second).url
        let pane = ViewContainer(url: a, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.model.sourceFactory = { url, _ in CachedSource(url) }
        pane.showCloudState(retry: false)
        pane.messageBar.performAction()
        let fail = try #require(deferred.reply)
        fail(.failure(.failed("Current sign-in failed")))
        #expect(pane.messageBar.text == "Current sign-in failed")
        for returnToFirst in [false, true] {
            if pane.model.location != a { pane.setURL(a) }
            deferred.reply = nil
            pane.showCloudState(retry: false)
            pane.messageBar.performAction()
            let late = try #require(deferred.reply)
            pane.setURL(b)
            if returnToFirst { pane.setURL(a) }
            pane.showCloudState(retry: false)
            let current = pane.messageBar.text
            late(.failure(.failed("Previous sign-in failed")))
            #expect(pane.messageBar.text == current && !pane.messageBar.isHidden)
        }
    }

    @Test func lateResultsCannotReplaceNewLocation() async throws {
        _ = NSApplication.shared
        try checkLateSignIn()
        let first = DriveLocation(accountID: UUID()).url, second = DriveLocation(accountID: UUID()).url
        let a = CachedSource(first), b = CachedSource(second)
        let pane = ViewContainer(url: first, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        let factory = pane.model.sourceFactory
        pane.model.sourceFactory = { url, _ in url == first ? a : b }
        pane.reload()
        try #require(await poll { a.deliver != nil })
        pane.setURL(second)
        try #require(await poll { b.deliver != nil })
        pane.model.selection = [b.row.url]
        a.deliver?(.init(part: .whole, items: [a.row]))
        b.deliver?(.init(part: .end, error: .provider("Offline")))
        try #require(await poll { !pane.model.isLoading && !pane.model.isRefreshing })
        #expect(pane.model.selection == [b.row.url] && pane.model.location == second)
        #expect(pane.model.rows.map { $0.item.url } == [b.row.url])

        // The next visit can be a previously mounted share. A late reply from the
        // cloud must not repopulate its rows or change the current selection.
        let scratch = try Scratch()
        let root = try scratch.folder("share")
        let file = try scratch.file("share/movie.mp4", "original")
        let remote = try #require(URL(string: "smb://test.invalid/share"))
        pane.model.sourceFactory = factory
        let ops = makeController(ScriptedUI())
        ops.volumeRoots = { [] }
        ops.mountIdentity = { folder in folder.path == root.path ? "A" : nil }
        pane.shareOperations = ops
        pane.mountEffects = NetworkMounts.Effects(
            volumes: { [(root, remote)] },
            attach: { _, reply in
                Issue.record("Unexpected attachment")
                reply(.failure(URLError(.cannotConnectToHost)))
            })
        pane.setURL(remote)
        try #require(pane.model.location.path == root.path)
        try #require(await poll(timeout: 5) { !pane.model.isLoading })
        pane.model.selection = [file]
        b.deliver?(.init(part: .whole, items: [b.row]))
        #expect(pane.model.selection == [file] && pane.model.loadError == nil)
        #expect(pane.model.items.map(\.name) == ["movie.mp4"])
        #expect(pane.model.items.map(\.url) == [file])
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @Test func disabledProvidersExplainTheLimit() throws {
        _ = NSApplication.shared
        let sheet = ConnectSheet(open: { _ in Issue.record("Unexpected navigation") })
        defer { sheet.close(nil) }
        sheet.show(.pick)
        let views = descendants(try #require(sheet.window?.contentView))
        let labels = views.compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
        #expect(labels.contains { $0.stringValue.contains("read, create, edit and delete files across your Drive") })
        #expect(views.compactMap { $0 as? NSButton }.contains { $0.title == "Privacy Policy" && $0.action != nil })
        for descriptor in CloudProviderDescriptor.catalog {
            guard let limit = descriptor.connectionLimit else { continue }
            #expect(labels.contains { $0.stringValue == limit })
            #expect(!views.contains { $0.identifier?.rawValue == "tile-" + descriptor.provider.rawValue })
        }
    }

    @Test func partialTransferShowsRemainingWork() throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), sent = try scratch.file("sent"), pending = try scratch.file("pending")
        let activity = Activity(kind: .copy, sources: [sent, pending], destination: scratch.url, job: nil)
        activity.failedSources = [pending]
        activity.errors = ["Unavailable"]
        activity.state = .failed
        let card = TransferProgressView(window: nil)
        card.update(activity)
        let strings = descendants(card).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        #expect(strings.joined().contains("pending") && strings.joined().contains("1 remaining"))
        #expect(ActivityPresentation(activity).actions.contains(.retry))
        activity.retryUnsafe = true
        #expect(!ActivityPresentation(activity).actions.contains(.retry))
        activity.state = .interrupted
        card.update(activity)
        let buttons = descendants(card).compactMap { $0 as? NSButton }
        #expect(!buttons.contains { $0.title == "Retry" && !$0.isHiddenOrHasHiddenAncestor })
        #expect(activity.requiresReviewBeforeRetry)
    }
}
#endif

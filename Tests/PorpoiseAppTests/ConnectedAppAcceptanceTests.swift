import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

#if M10_CONNECTED
private enum UploadWire {
    static func argument(_ request: URLRequest, route: String) -> [String: Any]? {
        guard ["start", "append_v2", "finish"].contains(route), request.httpMethod == "POST",
            request.url?.absoluteString == "https://content.dropboxapi.com/2/files/upload_session/" + route,
            request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream",
            request.httpBodyStream == nil,
            let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
            let object = try? JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any]
        else { return nil }
        switch route {
        case "start":
            guard object.count == 1, flag(object["close"], false) else { return nil }
        default:
            guard let cursor = object["cursor"] as? [String: Any],
                let offset = cursor["offset"] as? NSNumber, CFGetTypeID(offset) != CFBooleanGetTypeID(),
                ["s", "i", "l", "q", "S", "I", "L", "Q"].contains(String(cString: offset.objCType)),
                let count = offset as? Int, count >= 0
            else { return nil }
            if route == "append_v2", let close = object["close"], !flag(close, false) { return nil }
            if route == "finish" {
                guard let commit = object["commit"] as? [String: Any],
                    flag(commit["strict_conflict"], true), flag(commit["autorename"], false)
                else { return nil }
            }
        }
        return object
    }

    private static func flag(_ raw: Any?, _ expected: Bool) -> Bool {
        guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue == expected
    }

    static func controls() throws {
        for route in ["start", "append_v2", "finish"] {
            let suffix = "/files/upload_session/" + route
            let url = try #require(URL(string: "https://content.dropboxapi.com/2" + suffix))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            func valid(
                _ offset: String = "0", _ close: String = "false",
                _ rename: String = "false", _ strict: String = "true"
            ) -> Bool {
                let cursor = #"{"session_id":"fixture","offset":\#(offset)}"#
                let commit = #"{"mode":{".tag":"add"},"path":"/file","autorename":\#(rename),"strict_conflict":\#(strict)}"#
                let header: String
                switch route {
                case "start": header = #"{"close":\#(close)}"#
                case "append_v2": header = #"{"cursor":\#(cursor),"close":\#(close)}"#
                default: header = #"{"cursor":\#(cursor),"commit":\#(commit)}"#
                }
                request.setValue(header, forHTTPHeaderField: "Dropbox-API-Arg")
                return argument(request, route: route) != nil
            }
            #expect(valid())
            request.httpMethod = "GET"
            #expect(!valid())
            request.httpMethod = "POST"
            for bad in ["https://content.dropboxapi.com/2/wrong/" + route, "https://other.invalid" + suffix, url.absoluteString + "?wrong=1"] {
                request.url = URL(string: bad)
                #expect(!valid())
            }
            request.url = url
            if route == "start" {
                #expect(!valid("0", "0"))
            } else {
                #expect(valid("1"))
                for bad in ["false", "true", "0.0", "1.0", "-1", "null"] { #expect(!valid(bad)) }
                if route == "append_v2" {
                    for close in ["0", "1", "true", "null"] { #expect(!valid("0", close)) }
                }
                if route == "finish" {
                    #expect(!valid("0", "false", "0"))
                    #expect(!valid("0", "false", "false", "1"))
                }
            }
        }
    }
}

/// The test supplies intent independently from the commit. A fresh operation must
/// match the prepared journal observed before its first request.
struct ConnectedUploadIntent: Equatable {
    let path: String
    let revision: String?
    let bytes: Data
    var operation: UUID? = nil
    var excluding: Set<UUID> = []

    static func emptyBody(_ request: URLRequest) -> Bool {
        request.httpBodyStream == nil && (request.httpBody?.isEmpty ?? true)
    }

    func accepts(
        _ finish: URLRequest, destination: String, update: String?, id: UUID,
        prepared: UUID?, sent: Data
    ) -> Bool {
        Self.emptyBody(finish) && destination == path && update == revision && sent == bytes
            && id == (operation ?? prepared) && (prepared == nil || prepared == id) && !excluding.contains(id)
    }
}

/// Bridge only the real serialized account entry across isolated processes.
@MainActor private struct SavedRegistration {
    let defaults: MemoryDefaults
    let account: DropboxAccount
    let key = "dropboxAccounts"

    init(_ id: UUID) throws {
        defaults = try #require(Settings.store as? MemoryDefaults)
        account = DropboxAccount(
            id: id, accountID: "fixture", email: "", displayName: "Fixture",
            rootNamespaceID: "home", homeNamespaceID: "home")
    }

    private var records: CloudAccountRecords<DropboxAccount> {
        .init(defaults: defaults, key: key, clientField: "appKey")
    }

    func seed() throws {
        try records.save([.init(account: account, clientID: "fixture")])
    }

    @discardableResult func checkedBytes() throws -> Data {
        let data = try #require(defaults.data(forKey: key))
        let rows = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        try #require(rows.count == 1 && rows.first?["appKey"] as? String == "fixture")
        let saved = records.load()
        try #require(saved.count == 1 && saved.first?.account == account && saved.first?.clientID == "fixture")
        return data
    }

    func restore(from file: URL) throws {
        try #require(defaults.object(forKey: key) == nil)
        let bytes = try Data(contentsOf: file)
        defaults.set(bytes, forKey: key)
        try #require(try checkedBytes() == bytes)
    }
}

private final class UploadSessions: CloudCredentialStore, @unchecked Sendable {
    private let sessions: Locked<[UUID: String]>
    init(_ sessions: Locked<[UUID: String]>) { self.sessions = sessions }
    var removeSession: ((UUID) throws -> Void)?
    func read(clientID: String, accountID: UUID) throws -> String? { sessions.value[accountID] }
    func save(_ token: String, clientID: String, accountID: UUID) throws {
        sessions.change { $0[accountID] = token }
    }
    func remove(clientID: String, accountID: UUID) throws {
        try removeSession?(accountID)
        sessions.change { $0[accountID] = nil }
    }
}

extension ProviderReleaseTests {
    static func savedDropbox(
        id: UUID, directory: URL, editing: CloudEditCoordinator,
        existingRegistration: Bool = false,
        sessionMarkers: Locked<[UUID: String]> = Locked([:]),
        expectedUpload: @escaping () -> ConnectedUploadIntent? = { nil },
        observeUpload: ((String, String?, UUID, Data) -> Void)? = nil,
        metadata: ((String) throws -> DropboxItem)? = nil,
        listing: ((String) throws -> [DropboxItem])? = nil,
        removeSession: ((UUID) throws -> Void)? = nil,
        afterReplace: ((DropboxOperation, URL) throws -> Void)? = nil,
        finishResponse: ((DropboxItem) -> DropboxItem)? = nil,
        finishFailure: (() -> (Int, Data))? = nil,
        interruptUpload: ((DropboxClient, UUID) throws -> Void)? = nil,
        prepare: (DropboxClient) throws -> Void, record: @escaping (String) -> Void
    ) throws -> DropboxCloudBackend {
        let registration = try SavedRegistration(id)
        if !existingRegistration { try registration.seed() }
        let registrationBytes = try registration.checkedBytes()
        let defaults = registration.defaults
        let sessions = UploadSessions(sessionMarkers)
        sessions.removeSession = removeSession
        let uploads = Locked<[String: Data]>([:])
        let prepared = Locked<[UUID]>([])
        let started = Locked<ConnectedUploadIntent?>(nil)
        let finished = Locked(false)
        let http = CloudHTTPTransport(send: { request in
            let url = try #require(request.url)
            func response(_ bytes: Data, status: Int = 200) throws -> (Data, HTTPURLResponse) {
                (bytes, try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
            }
            func json(_ value: Any) throws -> (Data, HTTPURLResponse) {
                try response(JSONSerialization.data(withJSONObject: value))
            }
            func arguments() throws -> [String: Any] {
                let bytes = request.value(forHTTPHeaderField: "Dropbox-API-Arg").map { Data($0.utf8) } ?? request.httpBody ?? Data()
                return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            }
            switch url.lastPathComponent {
            case "get_space_usage":
                record("quota")
                return try json(["used": 0, "allocation": [".tag": "individual", "allocated": 1000]])
            case "list_folder", "continue":
                record(DropboxClient.explicitRefresh ? "explicitRefresh" : "list")
                let path = try arguments()["path"] as? String ?? ""
                let entries = try listing?(path) ?? []
                let values = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries))
                return try json(["entries": values, "cursor": UUID().uuidString, "has_more": false])
            case "get_metadata":
                record("metadata")
                let path = try #require(try arguments()["path"] as? String)
                let completed = path == "id:completed"
                let name = completed ? "draft (2).txt" : "draft.txt"
                let item = try metadata?(path) ?? DropboxItem(id: path, name: name, path: "/" + name, rev: completed ? "new" : "old")
                return try response(JSONEncoder().encode(item))
            case "start":
                record("start")
                _ = try #require(UploadWire.argument(request, route: "start"))
                let expected = try #require(expectedUpload())
                try #require(ConnectedUploadIntent.emptyBody(request))
                try #require(uploads.value.isEmpty && started.value == nil)
                try #require(prepared.value.count <= 1)
                let operation = try #require(expected.operation ?? prepared.value.first)
                try #require(!expected.excluding.contains(operation))
                if let actual = prepared.value.first { try #require(actual == operation) }
                started.change { $0 = expected }
                let key = UUID().uuidString
                uploads.change { $0[key] = Data() }
                return try json(["session_id": key])
            case "append_v2", "finish":
                let finish = url.lastPathComponent == "finish"
                record(finish ? "upload" : "append")
                let expected = try #require(expectedUpload())
                try #require(expected == started.value && !finished.value)
                let args = try #require(UploadWire.argument(request, route: finish ? "finish" : "append_v2"))
                let cursor = try #require(args["cursor"] as? [String: Any])
                let key = try #require(cursor["session_id"] as? String)
                let bytes = try #require(uploads.value[key])
                guard cursor["offset"] as? Int == bytes.count else { throw DropboxError.invalidResponse }
                if !finish {
                    try #require(request.httpBodyStream == nil && bytes.isEmpty && !expected.bytes.isEmpty)
                    let payload = try #require(request.httpBody)
                    try #require(payload == expected.bytes)
                    uploads.change { $0[key]?.append(payload) }
                    return try response(Data())
                }
                let commit = try #require(args["commit"] as? [String: Any])
                let path = try #require(commit["path"] as? String)
                // NSNumber bridges integer zero and one to Bool. Require JSON booleans.
                func flag(_ key: String, _ expected: Bool) throws {
                    let number = try #require(commit[key] as? NSNumber)
                    try #require(CFGetTypeID(number) == CFBooleanGetTypeID())
                    try #require(number.boolValue == expected)
                }
                try flag("strict_conflict", true)
                try flag("autorename", false)
                let mode = try #require(commit["mode"] as? [String: String])
                let revision: String?
                if mode == [".tag": "add"] {
                    revision = nil
                } else {
                    let update = try #require(mode["update"])
                    try #require(!update.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    try #require(mode == [".tag": "update", "update": update])
                    revision = update
                }
                let op = try #require(DropboxClient.uploading)
                try #require(prepared.value.count <= 1)
                try #require(
                    expected.accepts(
                        request, destination: path, update: revision, id: op,
                        prepared: prepared.value.first, sent: bytes))
                finished.change { $0 = true }
                observeUpload?(path, revision, op, bytes)
                if let failure = finishFailure?() { return try response(failure.1, status: failure.0) }
                let identity = path == "/draft.txt" ? "id:pending" : path == "/second.txt" ? "id:other" : "id:completed"
                let item = DropboxItem(
                    id: identity, name: (path as NSString).lastPathComponent, path: path,
                    rev: "new", size: Int64(bytes.count), contentHash: DropboxContentHash.hash(bytes))
                return try response(JSONEncoder().encode(finishResponse?(item) ?? item))
            default:
                record(url.lastPathComponent)
                throw DropboxError.invalidResponse
            }
        })
        // Standardize the existing root before appending missing children. macOS can spell the
        // existing folder under /var and the not-yet-created Edits folder under /private/var.
        let root = directory.standardizedFileURL
        let original = try FileManager.default.attributesOfItem(atPath: directory.path)
        let normalized = try FileManager.default.attributesOfItem(atPath: root.path)
        for key in [FileAttributeKey.systemNumber, .systemFileNumber] {
            let identity = try #require(original[key] as? NSNumber)
            try #require(normalized[key] as? NSNumber == identity)
        }
        let store = DropboxAccountStore(defaults: defaults, credentials: sessions, directory: root, http: http)
        try #require(store.accounts == [registration.account])
        try #require(try registration.checkedBytes() == registrationBytes)
        let client = try #require(store.client(for: id))
        try #require(client.accountID == id)
        client.isolatedToken = { "synthetic" }
        client.journal.afterReplace = afterReplace
        client.interruptUpload = { client, operation in
            let job = try #require(try client.journal.load(operation))
            try #require(job.operationID == operation && job.phase == "prepared")
            prepared.append(operation)
            try interruptUpload?(client, operation)
        }
        try prepare(client)
        return DropboxCloudBackend(store: store, editing: editing, automaticQuota: false)
    }
}

@MainActor private func verifyAccessCounters(_ calls: Locked<[String]>) throws {
    let scratch = try Scratch(), defaults = MemoryDefaults(), memory = MemoryCredentials()
    _ = BoxAccountStore(defaults: defaults, credentials: memory, configuration: .init(clientID: "", clientSecret: ""), directory: scratch.path("box"))
    try #require(calls.value == ["boxStore"])
    _ = OneDriveAccountStore(defaults: defaults, credentials: memory, configuration: .init(clientID: ""), directory: scratch.path("one"))
    try #require(calls.value == ["boxStore", "oneDriveStore"])
    defaults.set("fixture", forKey: "boxClientID")
    try BoxApplicationSecret.save("synthetic", defaults: defaults, credentials: memory)
    try #require(calls.value == ["boxStore", "oneDriveStore", "boxSave"])
    let sample = try BoxApplicationSecret.read(defaults: defaults, credentials: memory)
    try #require(sample == "synthetic")
    try #require(calls.value == ["boxStore", "oneDriveStore", "boxSave", "boxRead"])
    calls.change { $0.removeAll() }
}

#endif

#if M10_CONNECTED
@MainActor private func checkAutomaticRetry() async throws {
    let scratch = try Scratch(), id = UUID(), editID = UUID()
    let root = DropboxLocation(accountID: id).url
    let marker = Data(UUID().uuidString.utf8)
    let calls = Locked<[String]>([])
    let coordinator = CloudEditCoordinator()
    let previous = CloudEditCoordinator.shared.restoresAtLaunch
    CloudEditCoordinator.shared.restoresAtLaunch = false
    defer {
        coordinator.restoresAtLaunch = false
        CloudEditCoordinator.shared.restoresAtLaunch = previous
        RemoteFS.use(nil, for: root)
    }
    Settings.store.set("fixture", forKey: "dropboxAppKey")
    let operation = UUID()
    let permitted = Locked<ConnectedUploadIntent?>(nil)
    let backend = try ProviderReleaseTests.savedDropbox(
        id: id, directory: scratch.url, editing: coordinator,
        expectedUpload: { permitted.value },
        prepare: { client in
            let folder = DropboxEditEngine(client: client).directory
            try #require(folder.standardizedFileURL.path.hasPrefix(scratch.url.standardizedFileURL.path + "/"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let local = folder.appendingPathComponent("draft.txt")
            try marker.write(to: local)
            var edit = DropboxEditStore.Session(
                id: editID, localURL: local,
                file: DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "old"), sentHash: "old")
            edit.state = .unsent("Saved changes have not reached the cloud.")
            edit.uploadOperation = operation
            try JSONEncoder().encode(edit).write(to: folder.appendingPathComponent(editID.uuidString + ".json"))
        }
    ) { calls.append($0) }
    let client = try #require(backend.store.client(for: id))
    client.reached(URLError(.notConnectedToInternet))
    coordinator.restoresAtLaunch = true
    coordinator.restore(client)
    await coordinator.waitForRecovery()
    try #require(client.isOffline && coordinator.contains(editID))
    #expect(calls.value.isEmpty)
    #if M10_INTERFACE
    try await checkRestoredActivity(coordinator, edit: editID, account: id, recovery: .automatic, send: false) {
        calls.value
    }
    #endif
    permitted.change { $0 = .init(path: "/draft.txt", revision: "old", bytes: marker, operation: operation) }
    client.reached(nil)
    NotificationCenter.default.post(name: CloudAccounts.changed, object: nil)
    await coordinator.waitForRecovery()
    try #require(calls.value == ["start", "append", "upload"])
    let saved = try #require(await client.edits.session(editID))
    #expect(saved.state == .saved && saved.uploadOperation == nil)
    #expect(saved.file.id == "id:pending" && saved.file.rev == "new" && saved.file.pathDisplay == "/draft.txt")
    #expect(saved.sentHash == DropboxContentHash.hash(marker))
    #expect(try Data(contentsOf: saved.localURL) == marker)
    NotificationCenter.default.post(name: CloudAccounts.changed, object: nil)
    await coordinator.waitForRecovery()
    #expect(calls.value == ["start", "append", "upload"])
}
#endif

#if M10_CONNECTED && !M10_INTERFACE
@MainActor @Suite(.serialized, .isolatedSettings)
struct StartupReleaseAcceptanceTests {
    @Test func actualStartupNeverTouchesBlockedStores() throws {
        _ = NSApplication.shared
        Settings.store.set("fixture", forKey: "oneDriveClientID")
        Settings.store.removeObject(forKey: "boxClientID")
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let old = CloudAccounts.shared.backend
        let launch = CloudEditCoordinator.shared.restoresAtLaunch
        let post = CloudEditCoordinator.shared.post
        let open = CloudEditCoordinator.shared.openFile
        defer {
            CloudEditCoordinator.shared.restoresAtLaunch = launch
            CloudEditCoordinator.shared.post = post
            CloudEditCoordinator.shared.openFile = open
        }
        let attempted = Locked<[String]>([])
        CloudProviderDescriptor.observeBlockedAccess = { attempted.append($0) }
        defer {
            CloudAccounts.shared.backend = old
            CloudProviderDescriptor.observeBlockedAccess = nil
        }
        try verifyAccessCounters(attempted)
        let app = AppDelegate()
        var calls = [CloudProvider]()
        let fakeDrive = DemoCloudBackend(), fakeDropbox = DemoCloudBackend(), fakeOneDrive = DemoCloudBackend()
        let effects = Locked<[String]>([])
        AppDelegate.withIsolatedLaunchEffects(
            drive: {
                calls.append(.googleDrive)
                return fakeDrive
            },
            dropbox: {
                calls.append(.dropbox)
                return fakeDropbox
            },
            oneDrive: {
                calls.append(.oneDrive)
                return fakeOneDrive
            },
            box: {
                Issue.record("Box has no registration")
                return DemoCloudBackend()
            }, nonCloud: { effects.append($0) }
        ) {
            app.connectServices()
        }
        #expect(!effects.value.isEmpty)
        #expect(Set(calls) == [CloudProvider.googleDrive, .dropbox, .oneDrive] && calls.count == 3)
        let active = CloudAccounts.shared.backend as? CompositeCloudBackend
        #expect(active?.backends.count == 3)
        #expect((active?.backends[.googleDrive] as? DemoCloudBackend) === fakeDrive)
        #expect((active?.backends[.dropbox] as? DemoCloudBackend) === fakeDropbox)
        #expect((active?.backends[.oneDrive] as? DemoCloudBackend) === fakeOneDrive)
        #expect(attempted.value.isEmpty)
    }

    @Test func dropboxCanBecomeAvailableAndUnavailableWithoutRestart() throws {
        Settings.store.removeObject(forKey: "dropboxAppKey")
        let dropbox = DemoCloudBackend()
        var created = 0
        let backend = AppDelegate.productionCloudBackend(catalog: { CloudProviderDescriptor.catalog }) { provider in
            if provider == .dropbox { created += 1; return dropbox }
            return DemoCloudBackend()
        }
        let accounts = CloudAccounts()
        accounts.backend = backend
        #expect(created == 0)
        for enabled in [false, true, false] {
            if enabled { Settings.store.set("fixture", forKey: "dropboxAppKey") } else { Settings.store.removeObject(forKey: "dropboxAppKey") }
            let before = dropbox.browserRequests.count
            var refused = false
            let cancel = accounts.connect(.dropbox, openBrowser: { _ in Issue.record("Browser requested") }) {
                if case .failure = $0 { refused = true }
            }
            #expect(refused == !enabled && dropbox.isSigningIn == enabled)
            #expect(dropbox.browserRequests.count == before + (enabled ? 1 : 0))
            cancel()
            if !enabled {
                var blocked = false
                let stop = backend.connect(.dropbox, openBrowser: { _ in Issue.record("Browser requested") }) {
                    if case .failure = $0 { blocked = true }
                }
                #expect(blocked && !dropbox.isSigningIn && dropbox.browserRequests.count == before)
                stop()
            }
        }
        #expect(created == 1)
    }

    #if !M10_INTERFACE
    @Test func uploadSessionBodiesMustMatchIntent() throws {
        try UploadWire.controls()
        let op = UUID(), payload = Data("snapshot".utf8)
        let copy = ConnectedUploadIntent(path: "/copy.txt", revision: nil, bytes: payload, operation: op)
        let update = ConnectedUploadIntent(path: "/copy.txt", revision: "old", bytes: payload, operation: op)
        var request = URLRequest(url: URL(fileURLWithPath: "/synthetic"))
        request.httpBody = Data()
        func accepted(_ expected: ConnectedUploadIntent, _ revision: String?) -> Bool {
            expected.accepts(request, destination: "/copy.txt", update: revision, id: op, prepared: op, sent: payload)
        }
        #expect(accepted(copy, nil) && accepted(update, "old"))
        #expect(!accepted(copy, "old") && !accepted(update, nil) && !accepted(update, "other"))
        #expect(!copy.accepts(request, destination: "/wrong", update: nil, id: op, prepared: op, sent: payload))
        #expect(!copy.accepts(request, destination: "/copy.txt", update: nil, id: UUID(), prepared: op, sent: payload))
        #expect(!copy.accepts(request, destination: "/copy.txt", update: nil, id: op, prepared: op, sent: Data()))
        request.httpBody = Data([1])
        #expect(!ConnectedUploadIntent.emptyBody(request))
        #expect(!accepted(copy, nil) && !accepted(update, "old"))
        request.httpBodyStream = InputStream(data: payload)
        #expect(!accepted(copy, nil))
    }

    @Test func uploadRequiresActualFile() async throws {
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        for tag in ["deleted", "folder", "file"] {
            let scratch = try Scratch(), id = UUID(), operation = UUID()
            let root = DropboxLocation(accountID: id).url
            let coordinator = CloudEditCoordinator()
            defer { coordinator.restoresAtLaunch = false; RemoteFS.use(nil, for: root) }
            let replies = Locked<[String]>([])
            let calls = Locked<[String]>([])
            let local = scratch.path("example.txt")
            let bytes = Data("upload example".utf8)
            try bytes.write(to: local)
            let backend = try ProviderReleaseTests.savedDropbox(
                id: id, directory: try scratch.folder("backend"), editing: coordinator,
                expectedUpload: { .init(path: "/example.txt", revision: nil, bytes: bytes, operation: operation) },
                finishResponse: { item in
                    var result = item
                    result.tag = tag
                    replies.append(tag)
                    return result
                }, prepare: { _ in }
            ) { calls.append($0) }
            let client = try #require(backend.store.client(for: id))
            if tag == "file" {
                let item = try await client.upload(local, to: "/example.txt", operationID: operation)
                #expect(item.tag == "file")
                let job = try #require(try client.journal.load(operation))
                #expect(job.phase == "done" && job.result?.tag == "file")
            } else {
                await #expect(throws: (any Error).self) { _ = try await client.upload(local, to: "/example.txt", operationID: operation) }
                let job = try #require(try client.journal.load(operation))
                #expect(job.phase == "uncertain" && job.result == nil)
                let before = calls.value
                await #expect(throws: (any Error).self) { _ = try await client.upload(local, to: "/example.txt", operationID: operation) }
                #expect(calls.value == before)
            }
            #expect(calls.value == ["start", "append", "upload"])
            #expect(replies.value == [tag])
            #expect(try Data(contentsOf: local) == bytes)
        }
    }

    @Test func savedDropboxAccountPausesAndRestoresDispatch() async throws {
        let scratch = try Scratch(), id = UUID()
        let root = DropboxLocation(accountID: id).url
        let calls = Locked<[String]>([])
        let changes = Locked<[Bool]>([])
        RemoteFS.observeRegistration = { url, installed in
            if DropboxLocation(url: url)?.accountID == id { changes.append(installed) }
        }
        defer { RemoteFS.observeRegistration = nil }
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let editID = UUID(), operation = UUID()
        let marker = Data(UUID().uuidString.utf8)
        let state = CloudEditState.unsent("Saved changes have not reached the cloud.")
        let coordinator = CloudEditCoordinator()
        coordinator.restoresAtLaunch = false
        let previous = CloudEditCoordinator.shared.restoresAtLaunch
        CloudEditCoordinator.shared.restoresAtLaunch = false
        defer {
            coordinator.restoresAtLaunch = false
            CloudEditCoordinator.shared.restoresAtLaunch = previous
        }
        let dropbox = try ProviderReleaseTests.savedDropbox(
            id: id, directory: scratch.url, editing: coordinator,
            prepare: { client in
                let folder = DropboxEditEngine(client: client).directory
                try #require(folder.standardizedFileURL.path.hasPrefix(scratch.url.standardizedFileURL.path + "/"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let local = folder.appendingPathComponent("draft.txt")
                try marker.write(to: local)
                var edit = DropboxEditStore.Session(
                    id: editID, localURL: local,
                    file: DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "old"), sentHash: "old")
                edit.state = state
                edit.uploadOperation = operation
                try JSONEncoder().encode(edit).write(to: folder.appendingPathComponent(editID.uuidString + ".json"))
            }
        ) { calls.append($0) }
        let persistedRegistration = try SavedRegistration(id)
        let initialRegistration = try persistedRegistration.checkedBytes()
        func verifyPending(_ active: DropboxClient) async throws {
            try #require(try persistedRegistration.checkedBytes() == initialRegistration)
            let folder = DropboxEditEngine(client: active).directory
            let bytes = try Data(contentsOf: folder.appendingPathComponent(editID.uuidString + ".json"))
            let persisted = try JSONDecoder().decode(DropboxEditStore.Session.self, from: bytes)
            let pending = await active.edits.pending()
            let actual = try #require(pending.first { $0.id == editID })
            for record in [persisted, actual] {
                #expect(record.id == editID && record.uploadOperation == operation && record.state == state)
                #expect(record.file.id == "id:pending" && record.file.rev == "old")
                #expect(record.localURL == folder.appendingPathComponent("draft.txt"))
                #expect(try Data(contentsOf: record.localURL) == marker)
            }
            #expect(calls.value.allSatisfy { ["list", "explicitRefresh", "quota"].contains($0) })
        }
        defer { RemoteFS.use(nil, for: root) }
        let backend = AppDelegate.productionCloudBackend(catalog: { CloudProviderDescriptor.catalog }) {
            if $0 == .dropbox { return dropbox }
            return DemoCloudBackend()
        }
        let accounts = CloudAccounts()
        accounts.backend = backend
        let prior = try #require(RemoteFS.provider(for: root) as? DropboxProvider)
        try #require(changes.value.last == true && RemoteFS.hasRegistration(for: root))
        changes.change { $0.removeAll() }
        let client = prior.client
        try await verifyPending(client)
        _ = try await client.listPage()
        _ = try await prior.refresh(root)
        try #require(calls.value.contains("list"))
        try await Task.sleep(nanoseconds: 200_000_000)
        let first = calls.value.count
        backend.checkForChanges(nil)
        try #require(await poll { calls.value.dropFirst(first).contains("explicitRefresh") })
        try await Task.sleep(nanoseconds: 100_000_000)
        let paused = calls.value
        Settings.store.removeObject(forKey: "dropboxAppKey")
        await #expect(throws: (any Error).self) { try await client.listPage() }
        await #expect(throws: (any Error).self) { try await prior.refresh(root) }
        #expect(calls.value == paused)
        try #require(await poll { RemoteFS.provider(for: root) == nil && !RemoteFS.hasRegistration(for: root) })
        #expect(changes.value.contains(false) && changes.value.last == false)
        changes.change { $0.removeAll() }
        coordinator.restoresAtLaunch = true
        coordinator.restore(client)
        await coordinator.waitForRecovery()
        try #require(coordinator.contains(editID))
        #expect(!CloudEditCoordinator.shared.contains(editID))
        try await verifyPending(client)
        let inactive = calls.value.count
        backend.checkForChanges(nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!calls.value.dropFirst(inactive).contains("explicitRefresh"))
        #expect(calls.value.count == inactive)
        await #expect(throws: (any Error).self) { try await client.listPage() }
        await #expect(throws: (any Error).self) { try await prior.refresh(root) }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(calls.value == paused)
        #expect(dropbox.store.accounts.contains { $0.id == id })
        #expect(!RemoteFS.hasRegistration(for: root) && changes.value.isEmpty)
        try await verifyPending(client)
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        try #require(await poll { RemoteFS.provider(for: root) is DropboxProvider })
        let restored = try #require(RemoteFS.provider(for: root) as? DropboxProvider)
        #expect(changes.value.contains(true) && changes.value.last == true)
        #expect(RemoteFS.hasRegistration(for: root))
        let resumed = calls.value.count
        _ = try await client.listPage()
        #expect(calls.value.dropFirst(resumed).contains("list"))
        let beforeProvider = calls.value.count
        _ = try await restored.refresh(root)
        #expect(calls.value.dropFirst(beforeProvider).contains("list"))
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!calls.value.dropFirst(paused.count).contains("explicitRefresh"))
        let beforeExplicitRefresh = calls.value.count
        backend.checkForChanges(nil)
        try #require(await poll { calls.value.dropFirst(beforeExplicitRefresh).contains("explicitRefresh") })
        coordinator.restore(restored.client)
        coordinator.retryUnsent()
        await coordinator.waitForRecovery()
        #expect(coordinator.contains(editID) && !CloudEditCoordinator.shared.contains(editID))
        try await verifyPending(restored.client)
        try await verifyPending(client)
        coordinator.restoresAtLaunch = false
        let fresh = CloudEditCoordinator()
        fresh.restoresAtLaunch = true
        defer { fresh.restoresAtLaunch = false }
        let relaunched = try ProviderReleaseTests.savedDropbox(
            id: id, directory: scratch.url, editing: fresh, existingRegistration: true, prepare: { _ in }
        ) { calls.append($0) }
        let reloaded = try #require(relaunched.store.client(for: id))
        try #require(reloaded !== client && reloaded !== restored.client)
        #expect(DropboxEditEngine(client: reloaded).directory == DropboxEditEngine(client: client).directory)
        try #require(!reloaded.isOffline)
        fresh.restore(reloaded)
        await fresh.waitForRecovery()
        fresh.retryUnsent()
        await fresh.waitForRecovery()
        #expect(fresh.contains(editID))
        try await verifyPending(reloaded)
    }

    @Test func unchangedDropboxAccountRetriesOneUnsentEdit() async throws {
        try await checkAutomaticRetry()
    }
    #endif

    @Test func blockedProductionDispatchHasNoEffects() throws {
        final class Spy: CloudBackend {
            var accounts: [CloudAccount]
            var onChange: (() -> Void)?
            var calls = [String]()
            let target = URL(string: "gdrive://fixture/my-drive/")!
            init(_ saved: [CloudAccount]) { accounts = saved }
            func connect(
                _ provider: CloudProvider, openBrowser: @escaping (URL) -> Void,
                done: @escaping (Result<CloudAccount, CloudConnectError>) -> Void
            ) -> () -> Void {
                calls.append("connect:" + provider.title)
                openBrowser(target)
                if let account = accounts.first(where: { $0.provider == provider }) { done(.success(account)) }
                return {}
            }
            func resolveLink(_ text: String, done: @escaping (CloudLinkResult) -> Void) {
                calls.append("resolve:" + text)
                done(.folder(target))
            }
            func requestWriteAccess(
                _ id: String, openBrowser: @escaping (URL) -> Void,
                done: @escaping (Result<Void, CloudConnectError>) -> Void
            ) -> () -> Void {
                calls.append("write:" + id)
                openBrowser(target)
                done(.success(()))
                return {}
            }
            func signInAgain(
                _ id: String, openBrowser: @escaping (URL) -> Void,
                done: @escaping (Result<Void, CloudConnectError>) -> Void
            ) -> () -> Void {
                calls.append("reauth")
                return {}
            }
            func remove(_ id: String, done: @escaping (Error?) -> Void) { calls.append("remove") }
            func url(_ id: String, root: CloudRoot) -> URL { target }
            func accountID(for url: URL) -> String? { nil }
            func info(for url: URL) -> CloudItemInfo? { nil }
            func avatar(_ id: String, done: @escaping (Data?) -> Void) { calls.append("avatar"); done(nil) }
        }
        let effects = Locked<[String]>([])
        CloudProviderDescriptor.observeBlockedAccess = { effects.append($0) }
        defer { CloudProviderDescriptor.observeBlockedAccess = nil }
        try verifyAccessCounters(effects)
        Settings.store.set("fixture", forKey: "oneDriveClientID")
        Settings.store.removeObject(forKey: "boxClientID")
        Settings.store.removeObject(forKey: "dropboxAppKey")
        let configured = CloudProviderDescriptor.catalog(
            dropbox: .init(appKey: ""), oneDrive: .init(clientID: "fixture"),
            box: .init(clientID: "fixture", clientSecret: ""))
        let providers: [CloudProvider] = [.box, .oneDrive, .googleDrive]
        let saved = providers.map { CloudAccount(id: UUID().uuidString, provider: $0, email: "", displayName: "Fixture", canWrite: false) }
        let spy = Spy(saved)
        let accounts = CloudAccounts()
        accounts.backend = spy
        var built = [CloudProvider]()
        let composite = AppDelegate.productionCloudBackend(catalog: { configured }) { provider in
            built.append(provider)
            return spy
        }
        for (provider, link) in [
            (CloudProvider.box, "https://app.box.com/s/fixture"),
            (.oneDrive, "https://1drv.ms/f/fixture"),
            (.googleDrive, "https://drive.google.com/drive/folders/fixture"),
        ] {
            try #require(configured.contains { $0.provider == provider && $0.available == (provider != .box) })
            try #require(CloudProviderDescriptor.linkProvider(link)?.provider == provider)
            let item = try #require(accounts.accounts.first { $0.provider == provider })
            try #require(!item.canWrite)
            let released = provider == .googleDrive || provider == .oneDrive
            for direct in [true, false] {
                spy.calls.removeAll()
                var browsers = [URL](), completions = [Bool]()
                let open: (URL) -> Void = { browsers.append($0) }
                let done: (Result<CloudAccount, CloudConnectError>) -> Void = { result in
                    switch result {
                    case .success(let account):
                        #expect(account.provider == provider)
                        completions.append(true)
                    case .failure: completions.append(false)
                    }
                }
                let cancel =
                    direct
                    ? accounts.connect(provider, openBrowser: open, done: done)
                    : composite.connect(provider, openBrowser: open, done: done)
                cancel()
                #expect(completions == [released])
                #expect(browsers == (released ? [spy.target] : []))
                #expect(spy.calls == (released ? ["connect:" + provider.title] : []))
                spy.calls.removeAll()
                browsers.removeAll()
                var outcomes = [Bool]()
                let finish: (Result<Void, CloudConnectError>) -> Void = { result in
                    switch result {
                    case .success: outcomes.append(true)
                    case .failure: outcomes.append(false)
                    }
                }
                let stop =
                    direct
                    ? accounts.requestWriteAccess(item.id, openBrowser: open, done: finish)
                    : composite.requestWriteAccess(item.id, openBrowser: open, done: finish)
                stop()
                #expect(outcomes == [released])
                #expect(browsers == (released ? [spy.target] : []))
                #expect(spy.calls == (released ? ["write:" + item.id] : []))
                #expect(spy.accounts == saved)
                #expect(effects.value.isEmpty)
                spy.calls.removeAll()
                var results = [CloudLinkResult]()
                if direct { accounts.resolveLink(link) { results.append($0) } } else { composite.resolveLink(link) { results.append($0) } }
                #expect(results == (released ? [.folder(spy.target)] : [.noAccess]))
                #expect(spy.calls == (released ? ["resolve:" + link] : []))
                #expect(effects.value.isEmpty)
                #expect(built == [.googleDrive, .oneDrive])
                #expect(Settings.store.object(forKey: "boxClientSecret") == nil)
            }
        }
    }

    @Test func startupAndAccountDispatchGateUnqualifiedServices() throws {
        let catalog = CloudProviderDescriptor.catalog(
            dropbox: .init(appKey: "fixture"), oneDrive: .init(clientID: "fixture"),
            box: .init(clientID: "fixture", clientSecret: "fixture"))
        var calls = [CloudProvider]()
        let backend = AppDelegate.productionCloudBackend(catalog: { catalog }) { provider in
            calls.append(provider)
            return DemoCloudBackend()
        }
        #expect(Set(calls) == Set(CloudProvider.allCases) && calls.count == 4)
        #expect(Set(backend.backends.keys) == Set(calls))
        Settings.store.set("fixture", forKey: "oneDriveClientID")
        Settings.store.removeObject(forKey: "boxClientID")
        for provider in [CloudProvider.oneDrive, .box, .googleDrive] {
            let item = CloudAccount(id: UUID().uuidString, provider: provider, email: "", displayName: "Fixture")
            let fake = DemoCloudBackend(accounts: [item])
            let accounts = CloudAccounts()
            accounts.backend = fake
            var refused = false
            let cancel = accounts.signInAgain(item.id, openBrowser: { _ in Issue.record("Browser requested") }) {
                if case .failure = $0 { refused = true }
            }
            #expect(refused == (provider == .box))
            #expect(fake.browserRequests.count == (provider == .box ? 0 : 1))
            cancel()
        }
    }
}
#endif

#if M10_INTERFACE
@MainActor @Suite(.serialized, .isolatedSettings)
struct ConnectSheetAcceptanceTests {
    @Test func settingsNeverTouchBlockedRegistrationOrHideDropboxSetup() throws {
        _ = NSApplication.shared
        Settings.store.removeObject(forKey: "dropboxAppKey")
        Settings.store.removeObject(forKey: "boxClientID")
        Settings.store.set("fixture-drive", forKey: "oneDriveClientID")
        let accesses = Locked<[String]>([])
        CloudProviderDescriptor.observeBlockedAccess = { accesses.append($0) }
        defer { CloudProviderDescriptor.observeBlockedAccess = nil }
        try verifyAccessCounters(accesses)
        let form = FormBuilder()
        AccountsSettingsPage.build(form)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let controls = descendants(form.stack)
        let show = try #require(controls.compactMap { $0 as? NSButton }.first { $0.title == "Show Sign-in Configuration" })
        show.performClick(nil)
        let fields = descendants(form.stack).compactMap { $0 as? NSTextField }
        let label = try #require(fields.first { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "Dropbox app key:" })
        let row = try #require(form.stack.arrangedSubviews.first { label.isDescendant(of: $0) })
        let input = try #require(descendants(row).compactMap { $0 as? ClosureTextField }.first)
        #expect(!input.isHiddenOrHasHiddenAncestor && input.isEditable && input.isEnabled && input.stringValue.isEmpty)
        let blocked = ["Box client ID:", "Box client secret:"]
        #expect(controls.compactMap { $0 as? NSButton }.contains { $0.title == "Box Registration…" && $0.action != nil })
        #expect(fields.contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "OneDrive application (client) ID:" })
        #expect(fields.contains { $0.isEditable && $0.stringValue == "fixture-drive" })
        #expect(!fields.contains { blocked.contains($0.stringValue) })
        #expect(fields.compactMap { $0 as? ClosureTextField }.count == 2)
        #expect(!CloudProvider.dropbox.descriptor.canConnectInProduction)
        // AppKit sends text changes from a field editor. A detached field has none.
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = form.view
        form.view.layoutSubtreeIfNeeded()
        try #require(window.makeFirstResponder(input))
        let editor = try #require(input.currentEditor() as? NSTextView)
        editor.insertText("fixture-dropbox", replacementRange: NSRange(location: 0, length: 0))
        try #require(input.stringValue == "fixture-dropbox")
        try #require(input.sendAction(input.action, to: input.target))
        #expect(Settings.store.string(forKey: "dropboxAppKey") == "fixture-dropbox")
        #expect(CloudProvider.dropbox.descriptor.canConnectInProduction)
        #expect(accesses.value.isEmpty)
    }

    @Test func releasePolicyDrivesActualControls() async throws {
        try await checkPicker(configured: true)
    }

    @Test func blockedServicesDoNotOfferSetupWhenUnconfigured() async throws {
        try await checkPicker(configured: false)
    }

    private func checkPicker(configured: Bool) async throws {
        _ = NSApplication.shared
        let accesses = Locked<[String]>([])
        CloudProviderDescriptor.observeBlockedAccess = { accesses.append($0) }
        defer { CloudProviderDescriptor.observeBlockedAccess = nil }
        try verifyAccessCounters(accesses)
        Settings.store.removeObject(forKey: "boxClientID")
        let registration = UUID().uuidString
        if configured { try BoxApplicationSecret.configure(clientID: registration, secret: "synthetic") }
        defer { if configured { try? BoxApplicationSecret.remove(clientID: registration) } }
        for key in ["oneDriveClientID", "dropboxAppKey"] {
            if configured { Settings.store.set("fixture", forKey: key) } else { Settings.store.removeObject(forKey: key) }
        }
        _ = CloudProviderDescriptor.catalog
        #expect(accesses.value.allSatisfy { $0 == "boxRead" || $0 == "boxSave" })
        accesses.change { $0.removeAll() }
        let previous = CloudAccounts.shared.backend
        let demo = DemoCloudBackend()
        CloudAccounts.shared.backend = demo
        defer { CloudAccounts.shared.backend = previous }
        let sheet = ConnectSheet(open: { _ in Issue.record("Unexpected navigation") })
        defer { sheet.close(nil) }
        let cloud: [CloudProvider] = configured ? [.googleDrive, .dropbox, .oneDrive, .box] : [.googleDrive]
        let servers = ConnectSheet.ServerKind.allCases
        let tileIDs = cloud.map { "tile-" + $0.rawValue } + servers.map { "tile-" + $0.rawValue }
        let limits =
            [
                "Google Drive uses your email and profile to identify your account. Connecting lets Porpoise read, create, edit and delete files across your Drive.",
                "macOS mounts SMB, NFS and WebDAV shares. Reconnect a missing share before copying.",
                "Android requires adb and USB debugging on an authorized device.",
                "S3 copies cannot preserve modification dates. Compare by content or size.",
                "Remote files open as read-only copies unless editing is supported.",
            ]
            + (configured
                ? []
                : [
                    "Dropbox requires an app key in Settings.", "OneDrive requires a client ID in Settings.",
                    "Box requires a client ID and secret in Settings.",
                ])
        let captions = [
            "Connect", "Add a cloud account or a server. It appears in the sidebar.", "CLOUD ACCOUNTS",
            "SERVERS", "Tip: you can also paste a server address or a share link in the location bar.",
        ]
        for (index, provider) in cloud.enumerated() {
            sheet.show(.pick)
            await drainEvents()
            let content = try #require(sheet.window?.contentView)
            content.layoutSubtreeIfNeeded()
            let views = activityDescendants(content)
            let visible = views.compactMap { $0 as? NSControl }.filter { !$0.isHiddenOrHasHiddenAncestor }
            let links = visible.compactMap { $0 as? NSButton }.filter { $0.title == "Privacy Policy" }
            let privacy = try #require(links.first)
            #expect(links.count == 1 && privacy.isEnabled && privacy.action != nil && privacy.target === sheet)
            // AppKit can draw a borderless button with a private NSTextField. Its title
            // necessarily overlaps its own button and isn't another picker control.
            let controls = visible.filter { control in
                guard let title = control as? NSTextField, title.isDescendant(of: privacy) else { return true }
                #expect(title.stringValue == privacy.title && !title.isEditable && title.visibleRect.contains(title.bounds))
                return false
            }
            let tiles = controls.compactMap { $0 as? ConnectTile }
            let labels = controls.compactMap { $0 as? NSTextField }
            let buttons = controls.compactMap { $0 as? NSButton }
            #expect(controls.count == tiles.count + labels.count + buttons.count)
            #expect(buttons.map(\.title) == ["Privacy Policy", "Cancel"])
            #expect(labels.map(\.stringValue).sorted() == (limits + captions).sorted())
            #expect(tiles.count == tileIDs.count && tiles.compactMap { $0.identifier?.rawValue }.sorted() == tileIDs.sorted())
            #expect(views.contains { $0.identifier?.rawValue == "tile-box" } == configured)
            var frames = [CGRect]()
            for control in controls {
                try requireVisible(control, inside: content)
                let rect = control.convert(control.bounds, to: content)
                #expect(!frames.contains { $0.intersects(rect) })
                frames.append(rect)
                for text in [control.toolTip, control.accessibilityLabel(), control.accessibilityHelp()].compactMap({ $0 }) {
                    #expect(!text.contains("fixture"))
                    if (!configured && text.localizedCaseInsensitiveContains("OneDrive"))
                        || (!configured && text.range(of: #"\bbox\b"#, options: [.regularExpression, .caseInsensitive]) != nil)
                    {
                        #expect(limits.contains(text))
                    }
                }
            }
            for limit in limits {
                let label = try #require(labels.first { $0.stringValue == limit })
                try requireReadable(label, inside: content)
                #expect(label.action == nil && label.gestureRecognizers.isEmpty)
            }
            for tile in tiles {
                let key = try #require(tile.identifier?.rawValue)
                let expected = cloud.first { "tile-" + $0.rawValue == key }?.title ?? servers.first { "tile-" + $0.rawValue == key }?.title
                try #require(centerHit(tile, in: try #require(sheet.window)) === tile)
                #expect(tile.accessibilityLabel() == expected && tile.isEnabled && tile.onClick != nil)
                #expect(tile.bounds.width >= ConnectTile.size.width && tile.bounds.height >= ConnectTile.size.height)
            }
            #expect(accesses.value.isEmpty && demo.browserRequests.count == index && !demo.isSigningIn)
            #expect(sheet.window?.isVisible == false)
            let tile = try #require(tiles.first { $0.identifier?.rawValue == "tile-" + provider.rawValue })
            try #require(tile.accessibilityPerformPress())
            await drainEvents()
            #expect(sheet.page == .waiting(provider) && sheet.window?.isVisible == false)
            #expect(demo.browserRequests.count == index + 1 && demo.isSigningIn)
            sheet.close(nil)
        }
        #expect(accesses.value.isEmpty && !demo.isSigningIn)
        #expect(Settings.store.object(forKey: "boxClientSecret") == nil)
    }
}
#endif

#if M10_INTERFACE
extension ConnectSheetAcceptanceTests {
    @Test func reconnectRefreshBelongsOnlyToTheCurrentAccount() async throws {
        _ = NSApplication.shared
        let first = CloudAccount(id: UUID().uuidString.lowercased(), email: "", displayName: "A", status: .offline)
        let second = CloudAccount(id: UUID().uuidString.lowercased(), email: "", displayName: "B")
        let backend = DemoCloudBackend(accounts: [first, second])
        let old = CloudAccounts.shared.backend
        CloudAccounts.shared.backend = backend
        defer { CloudAccounts.shared.backend = old }
        let a = backend.url(first.id, root: .myDrive)
        let b = backend.url(second.id, root: .myDrive)
        let pane = ViewContainer(url: a, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        let held = HeldSource(location: b)
        pane.model.sourceFactory = { _, _ in held }
        var refreshes = [URL]()
        pane.reconnectReload = { refreshes.append($0) }
        pane.cloudAccountsChanged()
        #expect(pane.offlineNotice == first.id && !pane.messageBar.isHidden)
        backend.setStatus(first.id, .ok)
        pane.cloudAccountsChanged()
        pane.cloudAccountsChanged()
        await drainEvents()
        #expect(refreshes == [a])
        backend.setStatus(first.id, .offline)
        pane.cloudAccountsChanged()
        pane.model.setLocation(b)
        backend.setStatus(first.id, .ok)
        pane.cloudAccountsChanged()
        await drainEvents()
        #expect(refreshes == [a] && pane.model.location == b)
        backend.setStatus(second.id, .signInNeeded)
        pane.showCloudState(retry: false)
        await drainEvents()
        #expect(pane.messageBar.text.localizedCaseInsensitiveContains("sign in"))
        #expect(backend.browserRequests.isEmpty && !pane.messageBar.isHidden)
        #expect(pane.offlineNotice == nil)
    }
}
#endif

#if M10_INTERFACE
@MainActor private func activityDescendants(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(activityDescendants)
}

@MainActor private func requireVisible(_ view: NSView, inside root: NSView) throws {
    try #require(view.window != nil && view.window === root.window && !view.isHiddenOrHasHiddenAncestor)
    try #require(!view.bounds.isEmpty && view.visibleRect.contains(view.bounds))
    var ancestor: NSView? = view
    var opacity: CGFloat = 1
    while let parent = ancestor {
        opacity *= min(parent.alphaValue, CGFloat(parent.layer?.opacity ?? 1))
        #expect(opacity >= 0.9 && parent.layer?.isHidden != true)
        #expect(parent.bounds.contains(view.convert(view.bounds, to: parent)))
        if parent === root { return }
        ancestor = parent.superview
    }
    Issue.record("Control detached from its intended container")
}

@MainActor private func requireReadable(_ label: NSTextField, inside root: NSView) throws {
    try requireVisible(label, inside: root)
    let font = try #require(label.font)
    let cell = try #require(label.cell)
    try #require(font.pointSize >= 10 && !label.isEditable && label.isEnabled)
    #expect((label.textColor?.alphaComponent ?? 0) >= 0.5)
    // An unrestricted rectangle alone does not detect a truncating cell or a hidden line cap.
    #expect(label.lineBreakMode == .byWordWrapping && cell.wraps && !cell.truncatesLastVisibleLine)
    #expect(label.maximumNumberOfLines == 0 && !label.usesSingleLineMode)
    let text = NSMutableAttributedString(attributedString: label.attributedStringValue)
    try #require(text.length > 0 && text.string == label.stringValue)
    let range = NSRange(location: 0, length: text.length)
    text.enumerateAttributes(in: range) { attributes, _, _ in
        if let color = attributes[.foregroundColor] as? NSColor { #expect(color.alphaComponent >= 0.5) }
        if let font = attributes[.font] as? NSFont { #expect(font.pointSize >= 10) }
        if let style = attributes[.paragraphStyle] as? NSParagraphStyle { #expect(style.lineBreakMode == .byWordWrapping) }
        #expect(attributes[.link] == nil)
    }
    if text.attribute(.font, at: 0, effectiveRange: nil) == nil { text.addAttribute(.font, value: font, range: range) }
    let width = label.bounds.width
    let needed = text.boundingRect(
        with: NSSize(width: width, height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading])
    let actual = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10000))
    #expect(ceil(max(needed.width, actual.width)) <= width + 1)
    #expect(ceil(max(needed.height, actual.height)) <= label.bounds.height + 1)
}

@MainActor private func centerHit(_ control: NSControl, in window: NSWindow) -> NSView? {
    guard control.window === window, let host = window.contentView?.superview else { return nil }
    let center = CGPoint(x: control.bounds.midX, y: control.bounds.midY)
    guard control.visibleRect.contains(center) else { return nil }
    // NSView.hitTest takes coordinates in the receiver's superview, including for a flipped document.
    return host.hitTest(control.convert(center, to: host.superview))
}

@MainActor private func separateRows<Row: NSView>(_ rows: [Row]) -> [Row]? {
    guard let document = rows.first?.enclosingScrollView?.documentView else { return nil }
    var placed = [(row: Row, rect: CGRect)]()
    for row in rows {
        guard row.enclosingScrollView?.documentView === document else { return nil }
        let rect = row.convert(row.bounds, to: document)
        guard !rect.isEmpty, document.bounds.contains(rect),
            !placed.contains(where: { $0.rect.intersects(rect) })
        else { return nil }
        placed.append((row, rect))
    }
    return placed.sorted {
        document.isFlipped ? $0.rect.midY < $1.rect.midY : $0.rect.midY > $1.rect.midY
    }.map(\.row)
}

@MainActor private func inspectEditRow(_ entry: CloudEditEntry, in window: NSWindow, detail: String, email: String? = nil) throws -> [NSButton] {
    let root = try #require(window.contentView)
    root.layoutSubtreeIfNeeded()
    let changing = entry.mark == .conflict
    let heading: String
    switch entry.mark {
    case .saving: heading = "Editing “\(entry.name)”"
    case .conflict: heading = "“\(entry.name)” changed in \(entry.provider.title) while you edited it"
    default: heading = "1 unsent edit to “\(entry.name)”"
    }
    let rows = activityDescendants(root).compactMap { $0 as? EditActivityRowView }
    let matches = rows.filter { $0.editID == entry.id }
    try #require(matches.count == 1)
    let row = try #require(matches.first)
    try #require(separateRows(rows) != nil)
    row.scrollToVisible(row.bounds)
    root.layoutSubtreeIfNeeded()
    try #require(separateRows(rows) != nil && row.visibleRect.contains(row.bounds))
    let visible = activityDescendants(row).filter { !$0.isHiddenOrHasHiddenAncestor }
    let labels = visible.compactMap { $0 as? NSTextField }
    let buttons = visible.compactMap { $0 as? NSButton }
    let account = email.map { "\(entry.provider.title) · \($0)" } ?? entry.provider.title
    #expect(labels.map(\.stringValue).sorted() == [heading, detail, account].sorted())
    let wanted = changing ? ["Keep Both", "Open Both", "Replace with Mine"] : entry.mark == .saving ? ["Show in Folder"] : ["Send Now"]
    #expect(buttons.map(\.title).sorted() == wanted.sorted())
    for button in buttons {
        try #require(centerHit(button, in: window) === button)
        #expect(button.isEnabled && button.target != nil && button.action != nil)
        #expect(button.toolTip?.contains(entry.provider.title) == true)
        let size = button.intrinsicContentSize
        #expect(button.bounds.width >= max(size.width, button.attributedTitle.size().width))
        #expect(button.bounds.height >= max(size.height, button.attributedTitle.size().height))
        #expect(button.imagePosition != .imageOnly)
    }
    for label in labels { try requireReadable(label, inside: row) }
    var frames = [CGRect]()
    for view in visible where view is NSTextField || view is NSButton {
        try #require(view.window === window)
        let rect = view.convert(view.bounds, to: row)
        #expect(view.visibleRect.width >= 32 && view.visibleRect.height >= 12)
        #expect(view.visibleRect.contains(view.bounds))
        #expect(row.bounds.contains(rect))
        #expect(!frames.contains { $0.intersects(rect) })
        frames.append(rect)
        var ancestor: NSView? = view
        var opacity: CGFloat = 1
        while let parent = ancestor {
            opacity *= min(parent.alphaValue, CGFloat(parent.layer?.opacity ?? 1))
            #expect(opacity >= 0.5 && parent.layer?.isHidden != true)
            ancestor = parent.superview
        }
    }
    return buttons
}

private enum DraftRecovery {
    case automatic, configurationChanged, completedCopyChanged
}

@MainActor private func checkRestoredActivity(
    _ coordinator: CloudEditCoordinator, edit: UUID, account: UUID, recovery: DraftRecovery,
    send: Bool, dispatches: () -> [String]
) async throws {
    _ = NSApplication.shared
    let entry = try #require(coordinator.entries.first { $0.id == edit })
    try #require(entry.account == account && entry.provider == .dropbox)
    guard case .unsent = entry.mark else { Issue.record("Missing restored unsent draft"); return }
    let detail: String
    switch recovery {
    case .automatic:
        try #require(entry.explicitSaveReason == nil && !send)
        #expect(entry.fileID == "id:pending" && entry.name == "draft.txt")
        detail = "Saved before Porpoise quit, not in Dropbox yet. Your changes are kept on this Mac and sent when they can be."
    case .configurationChanged:
        #expect(entry.fileID == "id:pending" && entry.name == "draft.txt")
        #expect(entry.explicitSaveReason == .configurationChanged)
        detail = "Dropbox settings changed. Your edits are on this Mac. Choose Send Now to upload them."
    case .completedCopyChanged:
        #expect(entry.fileID == "id:completed" && entry.name == "draft (2).txt")
        #expect(entry.explicitSaveReason == .completedCopyChanged)
        detail = "This copy changed after upload. Your edits are on this Mac. Choose Send Now to upload them."
    }
    try #require(entry.detail == detail && dispatches().isEmpty)
    let frame = CGRect(x: 0, y: 0, width: 440, height: 320)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let controller = ActivityWindowController(
        controller: makeController(ScriptedUI()), cloudEditing: coordinator, progressWindow: window,
        showFolder: { _ in Issue.record("Unexpected navigation") })
    defer { withExtendedLifetime(controller) {} }
    for width: CGFloat in [640, 440] {
        window.setContentSize(NSSize(width: width, height: 320))
        controller.reload()
        let buttons = try inspectEditRow(entry, in: window, detail: detail)
        try #require(buttons.count == 1 && !window.isVisible)
    }
    await coordinator.waitForRecovery()
    try #require(dispatches().isEmpty)
    if send {
        let buttons = try inspectEditRow(entry, in: window, detail: detail)
        let action = try #require(buttons.first { $0.title == "Send Now" })
        try #require(centerHit(action, in: window) === action)
        action.performClick(nil)
        await coordinator.waitForRecovery()
        let preflight = ["rotation", "copy-doneEdited"].contains(ProcessInfo.processInfo.environment["M10_TRANSITION"] ?? "")
        #expect(dispatches() == (preflight ? ["metadata", "start", "append", "upload"] : ["start", "append", "upload"]))
        #expect(coordinator.entries.first { $0.id == edit }?.explicitSaveReason == nil)
        #expect(!window.isVisible)
    }
}

private final class HeldSource: LocationContentSource {
    let location: URL
    let row: FileItem
    var deliver: ((LocationListing) -> Void)?
    private(set) var loads = 0
    init(location: URL) {
        self.location = location
        row = FileItem(url: location.appendingPathComponent("row"), name: "row", isDirectory: false)
    }
    var traits: LocationTraits { .init(prunesSelection: true, paintsCache: true) }
    func cached(_ folder: URL) -> [FileItem]? { [row] }
    func load(_ folder: URL, expanded: Set<URL>, deliver: @escaping (LocationListing) -> Void) -> LocationLoad {
        loads += 1
        self.deliver = deliver
        return LocationLoad()
    }
}

extension ConnectSheetAcceptanceTests {
    private func drainEvents() async {
        for _ in 0..<4 {
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox])
    func signInNotificationDefersReconnect(_ provider: CloudProvider) async throws {
        try await checkSignInTransition(provider, activate: false, otherFirst: false)
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox], [false, true])
    func signInActionTargetsCurrentAccount(_ provider: CloudProvider, _ otherFirst: Bool) async throws {
        try await checkSignInTransition(provider, activate: true, otherFirst: otherFirst)
    }

    private func checkSignInTransition(_ provider: CloudProvider, activate: Bool, otherFirst: Bool) async throws {
        _ = NSApplication.shared
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let id = UUID()
        let current = CloudAccount(
            id: id.uuidString.lowercased(), provider: provider,
            email: "pane@example.invalid", displayName: "Pane")
        let other = CloudAccount(
            id: UUID().uuidString.lowercased(), provider: provider,
            email: "other@example.invalid", displayName: "Other")
        let backend = DemoCloudBackend(accounts: otherFirst ? [other, current] : [current, other])
        let old = CloudAccounts.shared.backend
        CloudAccounts.shared.backend = backend
        defer { CloudAccounts.shared.backend = old }
        let folder = provider == .dropbox ? DropboxLocation(accountID: id).url : backend.url(current.id, root: .myDrive)
        try #require(CloudAccounts.shared.account(for: folder)?.id == current.id)
        let source = HeldSource(location: folder)
        let pane = ViewContainer(url: folder, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.model.sourceFactory = { _, _ in source }
        var refreshes = [URL]()
        pane.reconnectReload = { [weak pane] url in
            refreshes.append(url)
            pane?.reload()
        }
        let frame = CGRect(x: 0, y: 0, width: 540, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        pane.frame = frame
        await drainEvents()
        let initial = try #require(source.deliver)
        initial(.init(part: .end))
        await drainEvents()
        try #require(source.loads == 1 && pane.model.items.map(\.url) == [source.row.url])
        pane.model.selection = [source.row.url]

        let posted = Counter()
        let observer = NotificationCenter.default.addObserver(forName: CloudAccounts.changed, object: nil, queue: .main) { _ in
            posted.add()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func notify(_ account: String, _ state: CloudAccount.Status) async throws {
            let before = posted.value
            backend.setStatus(account, state)
            try #require(posted.value > before && CloudAccounts.shared.account(account)?.status == state)
            await drainEvents()
            pane.layoutSubtreeIfNeeded()
            #expect(!window.isVisible && pane.model.location == folder)
            #expect(pane.model.rows.map { $0.item.url } == [source.row.url])
            #expect(pane.model.selection == [source.row.url])
            #expect(!backend.isSigningIn && backend.browserRequests.isEmpty)
        }

        try await notify(current.id, .offline)
        try #require(pane.offlineNotice == current.id && !pane.messageBar.isHiddenOrHasHiddenAncestor)
        #expect(pane.messageBar.text.localizedCaseInsensitiveContains("offline"))
        #expect(refreshes.isEmpty && source.loads == 1)
        let bar = pane.messageBar
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func checkGuidance() throws {
            try #require(refreshes.isEmpty && source.loads == 1)
            try #require(bar.text.localizedCaseInsensitiveContains("sign in") && bar.text.contains(current.email))
            let children = descendants(bar)
            let label = try #require(children.compactMap { $0 as? NSTextField }.first { $0.stringValue == bar.text })
            let action = try #require(children.compactMap { $0 as? NSButton }.first { $0.title.localizedCaseInsensitiveContains("sign in") })
            #expect(action.isEnabled && action.action != nil && action.target != nil)
            try #require(centerHit(action, in: window) === action)
            #expect(action.frame == bar.actionFrame && action.bounds.width >= action.intrinsicContentSize.width)
            let needed = try #require(label.cell).cellSize(forBounds: CGRect(x: 0, y: 0, width: label.bounds.width, height: 1000))
            #expect(label.visibleRect.height + 1 >= needed.height && label.visibleRect.width + 1 >= needed.width)
            #expect(!label.convert(label.bounds, to: bar).intersects(action.convert(action.bounds, to: bar)))
            for view: NSView in [label, action] {
                try #require(view.window === window && !view.isHiddenOrHasHiddenAncestor)
                #expect(view.visibleRect.width >= 40 && view.visibleRect.height >= 14)
                var opacity: CGFloat = 1
                var ancestor: NSView? = view
                while let parent = ancestor {
                    opacity *= min(parent.alphaValue, CGFloat(parent.layer?.opacity ?? 1))
                    #expect(opacity >= 0.5 && parent.layer?.isHidden != true)
                    #expect(parent.bounds.contains(view.convert(view.bounds, to: parent)))
                    if parent === pane { break }
                    ancestor = parent.superview
                }
            }
        }
        // No listing completion or manual cloud-state call can provide the missing transition.
        try await notify(current.id, .signInNeeded)
        try checkGuidance()
        try await notify(other.id, .ok)
        try checkGuidance()
        try await notify(current.id, .signInNeeded)
        try checkGuidance()
        if activate {
            bar.performAction()
            await drainEvents()
            try #require(backend.isSigningIn && backend.browserRequests.count == 1)
            let request = try #require(backend.browserRequests.first)
            let query = try #require(URLComponents(url: request, resolvingAgainstBaseURL: false)?.queryItems)
            #expect(query == [URLQueryItem(name: "demo", value: "1"), URLQueryItem(name: "login_hint", value: current.id)])
            #expect(refreshes.isEmpty && source.loads == 1)
            #expect(!window.isVisible && pane.model.location == folder)
            #expect(pane.model.rows.map { $0.item.url } == [source.row.url])
            #expect(pane.model.selection == [source.row.url])
            return
        }
        try await notify(current.id, .ok)
        try #require(refreshes == [folder] && source.loads == 2)
        #expect(pane.offlineNotice == nil && bar.isHidden)
        let refreshed = try #require(source.deliver)
        refreshed(.init(part: .end))
        try await notify(current.id, .ok)
        try await notify(other.id, .offline)
        #expect(refreshes == [folder] && source.loads == 2)
        #expect(pane.offlineNotice == nil && bar.isHidden)
    }

    @MainActor private final class EditCommands: EditActivityCommands {
        var entries = [CloudEditEntry]()
        var calls = [String]()
        func save(_ id: UUID) { calls.append("save:\(id)") }
        func keepBoth(_ id: UUID) { calls.append("keepBoth:\(id)") }
        func openBoth(_ id: UUID) { calls.append("openBoth:\(id)") }
        func replaceWithMine(_ id: UUID) { calls.append("replaceWithMine:\(id)") }
        func dismiss(_ id: UUID) { calls.append("dismiss:\(id)") }
    }

    // Production Drive uses a plain account UUID. Dropbox prefixes the UUID and appends the root
    // namespace, which can differ from the home namespace in the selected file's location.
    private final class ActivityCatalog: CloudBackend {
        typealias Record = (account: CloudAccount, uuid: UUID)
        let records: [Record]
        let parents: [URL: [URL]]
        var accounts: [CloudAccount] { records.map { $0.account } }
        var onChange: (() -> Void)?
        init(_ records: [Record], parents: [URL: [URL]]) {
            self.records = records
            self.parents = parents
        }
        func url(_ id: String, root: CloudRoot) -> URL {
            guard let item = records.first(where: { $0.account.id == id }) else { preconditionFailure("Unknown synthetic account") }
            if item.account.provider == .dropbox {
                return DropboxLocation(accountID: item.uuid, namespaceID: root == .sharedDrives ? "900" : "901").url
            }
            return DriveLocation(accountID: item.uuid).url
        }
        func accountID(for url: URL) -> String? {
            records.first { record in
                switch record.account.provider {
                case .dropbox: return DropboxLocation(url: url)?.accountID == record.uuid
                case .googleDrive: return DriveLocation(url: url)?.accountID == record.uuid
                default: return false
                }
            }?.account.id
        }
        func ancestors(of url: URL) -> [URL] { parents[url] ?? [] }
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
            Issue.record("Unexpected authentication"); return {}
        }
        func remove(_ id: String, done: @escaping (Error?) -> Void) { Issue.record("Unexpected removal") }
    }

    @Test(
        arguments: [
            "driveFirst", "dropboxFirst", "driveOnly", "dropboxOnly", "plainDropboxOnly", "unrelated", "empty", "demoDriveOnly", "demoDropboxOnly",
        ],
        ["save", "keepBoth", "openBoth", "replaceWithMine", "show"])
    func editIdentitySurvivesAccountCollision(_ scenario: String, _ command: String) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), editing = EditCommands()
        let shared = UUID()
        func saved(_ provider: CloudProvider, _ uuid: UUID, _ email: String, bare: Bool = false) -> ActivityCatalog.Record {
            let raw = uuid.uuidString.lowercased()
            let key = provider == .dropbox && !bare ? "dropbox:\(raw):900" : raw
            return (CloudAccount(id: key, provider: provider, email: email, displayName: "Same Name"), uuid)
        }
        let drive = saved(.googleDrive, shared, "drive@example.invalid")
        let dropbox = saved(.dropbox, shared, "dropbox@example.invalid", bare: scenario == "plainDropboxOnly" || scenario == "demoDropboxOnly")
        let decoys = [saved(.dropbox, UUID(), "other-box@example.invalid"), saved(.googleDrive, UUID(), "other-drive@example.invalid")]
        let records: [ActivityCatalog.Record]
        switch scenario {
        case "driveFirst": records = [drive, dropbox] + decoys
        case "dropboxFirst": records = decoys + [dropbox, drive]
        case "driveOnly": records = [drive] + decoys
        case "demoDriveOnly": records = [drive]
        case "demoDropboxOnly": records = [dropbox]
        case "dropboxOnly", "plainDropboxOnly": records = [dropbox] + decoys
        case "unrelated": records = decoys
        case "empty": records = []
        default: Issue.record("Unknown account scenario"); return
        }
        let titles = [
            "save": "Send Now", "keepBoth": "Keep Both", "openBoth": "Open Both",
            "replaceWithMine": "Replace with Mine", "show": "Show in Folder",
        ]
        let title = try #require(titles[command])
        let mark: CloudEditMark = command == "show" ? .saving : command == "save" ? .unsent("Offline.") : .conflict
        let driveFolder = DriveLocation(accountID: shared, collection: .folder("drive-parent")).url
        let dropboxFolder = DropboxLocation(accountID: shared, itemID: "id:dropbox-parent", namespaceID: "901").url
        let driveFile = DriveLocation(accountID: shared, collection: .folder("report")).url
        let dropboxFile = DropboxLocation(accountID: shared, itemID: "report", namespaceID: "901").url
        let parents = [
            driveFile: [DriveLocation(accountID: shared).url, driveFolder],
            dropboxFile: [DropboxLocation(accountID: shared, namespaceID: "901").url, dropboxFolder],
        ]
        let backend: any CloudBackend
        if scenario.hasPrefix("demo") {
            let demo = DemoCloudBackend(accounts: records.map { $0.account })
            demo.ancestry = parents
            backend = demo
        } else {
            backend = ActivityCatalog(records, parents: parents)
        }
        let old = CloudAccounts.shared.backend
        CloudAccounts.shared.backend = backend
        defer { CloudAccounts.shared.backend = old }
        if let demo = backend as? DemoCloudBackend {
            let only = try #require(demo.accounts.first)
            try #require(demo.accounts.count == 1 && only.id == shared.uuidString.lowercased())
            // The real demo lookup aliases both schemes to the same host. The UI must reject the wrong provider.
            for file in [driveFile, dropboxFile] {
                try #require(CloudAccounts.shared.account(for: file) == only)
            }
        }
        func draft(_ provider: CloudProvider, _ url: URL) throws -> CloudEditEntry {
            let local = try scratch.file(provider.rawValue + "/report.txt", "local")
            let remote = try scratch.file(provider.rawValue + "/remote/report.txt", "remote")
            return CloudEditEntry(
                id: UUID(), account: shared, fileID: "report", name: "report.txt", localURL: local,
                conflictURL: mark == .conflict ? remote : nil, mark: mark, location: url, provider: provider)
        }
        let a = try draft(.googleDrive, driveFile), b = try draft(.dropbox, dropboxFile)
        try #require(a.id != b.id && a.account == b.account && a.fileID == b.fileID && a.name == b.name)
        let frame = CGRect(x: 0, y: 0, width: 640, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView)
        var opened = [URL](), expectedFolders = [URL](), expectedCalls = [String]()
        editing.entries = [a, b]
        let controller = ActivityWindowController(
            controller: makeController(ScriptedUI()), cloudEditing: editing,
            progressWindow: window, showFolder: { opened.append($0) })
        for order in [[a, b], [b, a]] {
            editing.entries = order
            controller.reload()
            for width: CGFloat in [640, 440] {
                window.setContentSize(NSSize(width: width, height: 320))
                root.layoutSubtreeIfNeeded()
                let rows = activityDescendants(root).compactMap { $0 as? EditActivityRowView }
                let ordered = try #require(separateRows(rows))
                try #require(rows.count == 2 && ordered.compactMap(\.editID) == order.map(\.id))
                for item in order {
                    let match = records.first { $0.account.provider == item.provider && $0.uuid == shared }
                    let detail: String
                    switch item.mark {
                    case .saving: detail = "Saving to \(item.provider.title)…"
                    case .unsent: detail = "Offline. Your changes are kept on this Mac and sent when they can be."
                    default: detail = "Both versions are kept. Keep both as separate files, compare them, or make yours the current version."
                    }
                    let buttons = try inspectEditRow(item, in: window, detail: detail, email: match?.account.email)
                    let button = try #require(buttons.first { $0.title == title })
                    try #require(editing.calls == expectedCalls && opened == expectedFolders)
                    try #require(centerHit(button, in: window) === button)
                    button.performClick(nil)
                    if command == "show" {
                        expectedFolders.append(item.provider == .dropbox ? dropboxFolder : driveFolder)
                    } else {
                        expectedCalls.append("\(command):\(item.id)")
                    }
                    await Task.yield()
                    try #require(editing.calls == expectedCalls && opened == expectedFolders)
                    #expect(!window.isVisible)
                }
            }
        }
        await drainEvents()
        #expect(editing.calls == expectedCalls && opened == expectedFolders)
        if let demo = backend as? DemoCloudBackend {
            #expect(demo.browserRequests.isEmpty && !demo.isSigningIn && demo.accounts.count == 1)
        }
    }

    @Test func activityHitTestingRejectsOcclusion() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 440, height: 160)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: frame)
        let document = FlippedView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
        scroll.documentView = document
        window.contentView = scroll
        let top = NSView(frame: CGRect(x: 0, y: 10, width: 400, height: 90))
        let bottom = NSView(frame: CGRect(x: 0, y: 390, width: 400, height: 90))
        let target = NSButton(title: "Send Now", target: nil, action: nil)
        let decoy = NSButton(title: "Send Now", target: nil, action: nil)
        target.frame = CGRect(x: 30, y: 20, width: 120, height: 32)
        decoy.frame = target.frame
        document.addSubview(top)
        document.addSubview(bottom)
        top.addSubview(target)
        bottom.addSubview(decoy)
        scroll.layoutSubtreeIfNeeded()
        try #require(separateRows([bottom, top])?.first === top)
        for (row, action) in [(bottom, decoy), (top, target)] {
            row.scrollToVisible(row.bounds)
            scroll.layoutSubtreeIfNeeded()
            try #require(centerHit(action, in: window) === action)
        }
        bottom.frame = top.frame
        scroll.layoutSubtreeIfNeeded()
        #expect(separateRows([top, bottom]) == nil)
        #expect(centerHit(target, in: window) === decoy)
        #expect(!window.isVisible)
    }

    @Test func restoredOfflineDraftExplainsAutomaticRetry() async throws {
        try await checkAutomaticRetry()
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox], ["save", "keepBoth", "openBoth", "replaceWithMine", "show"])
    func editRowDispatches(_ provider: CloudProvider, _ command: String) async throws {
        try await exerciseEditRow(provider, command, first: false)
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox], ["save", "keepBoth", "openBoth", "replaceWithMine", "show"])
    func editRowDispatchesFirst(_ provider: CloudProvider, _ command: String) async throws {
        try await exerciseEditRow(provider, command, first: true)
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox], ["save", "keepBoth", "openBoth", "replaceWithMine", "show"])
    func editSameNameDispatches(_ provider: CloudProvider, _ command: String) async throws {
        for first in [false, true] {
            try await exerciseEditRow(provider, command, first: first, identical: true)
        }
    }

    private func exerciseEditRow(_ provider: CloudProvider, _ command: String, first: Bool, identical: Bool = false) async throws {
        for accountFirst in [false, true] {
            try await exerciseEditOrder(provider, command, first: first, identical: identical, accountFirst: accountFirst)
        }
    }

    private func exerciseEditOrder(
        _ provider: CloudProvider, _ command: String, first: Bool, identical: Bool, accountFirst: Bool
    ) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), editing = EditCommands()
        let why =
            identical
            ? "\(provider.title) is offline.\nThe connection was interrupted.\nNo changes have reached the server." : "\(provider.title) offline."
        let unsent = CloudEditMark.unsent(why)
        let showing = command == "show"
        let conflict = command != "save" && !showing
        var parents = [URL: URL]()
        func entry(_ name: String) throws -> CloudEditEntry {
            let account = UUID()
            let location =
                provider == .dropbox
                ? DropboxLocation(accountID: account, itemID: "id:report", namespaceID: "901").url
                : DriveLocation(accountID: account, collection: .folder("report")).url
            let parent = UUID().uuidString
            parents[location] =
                provider == .dropbox
                ? DropboxLocation(accountID: account, itemID: "id:" + parent, namespaceID: "901").url
                : DriveLocation(accountID: account, collection: .folder(parent)).url
            let remote = try scratch.file(account.uuidString + "/remote/" + name, "remote")
            return CloudEditEntry(
                id: UUID(), account: account, fileID: "id:report", name: name,
                localURL: try scratch.file(account.uuidString + "/" + name, "local"),
                conflictURL: conflict ? remote : nil,
                mark: showing ? .saving : conflict ? .conflict : unsent, location: location, provider: provider)
        }
        let other = try entry(identical ? "report.txt" : "other.txt")
        var selected = try entry("report.txt")
        try #require(selected.account != other.account && selected.id != other.id && selected.localURL != other.localURL)
        if identical { try #require(selected.name == other.name && selected.fileID == other.fileID) }
        let emails = [selected.account: "personal@example.invalid", other.account: "work@example.invalid"]
        let accountOrder = accountFirst ? [selected, other] : [other, selected]
        let accounts = try accountOrder.map { item in
            CloudAccount(
                id: item.account.uuidString.lowercased(), provider: provider,
                email: try #require(emails[item.account]), displayName: "Same Name")
        }
        let old = CloudAccounts.shared.backend
        let backend = DemoCloudBackend(accounts: accounts)
        backend.ancestry = parents.mapValues { [$0] }
        CloudAccounts.shared.backend = backend
        defer { CloudAccounts.shared.backend = old }
        let commands = [
            "save": "Send Now", "keepBoth": "Keep Both", "openBoth": "Open Both", "replaceWithMine": "Replace with Mine", "show": "Show in Folder",
        ]
        let title = try #require(commands[command])
        let frame = CGRect(x: 0, y: 0, width: 640, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView)
        var opened = [URL](), expectedFolders = [URL]()
        editing.entries = [other]
        let controller = ActivityWindowController(
            controller: makeController(ScriptedUI()), cloudEditing: editing, progressWindow: window,
            showFolder: { opened.append($0) })
        func rows() -> [EditActivityRowView] { activityDescendants(root).compactMap { $0 as? EditActivityRowView } }
        func inspect(_ entry: CloudEditEntry) throws -> [NSButton] {
            let ids = CloudAccounts.shared.accounts.map(\.id)
            try #require(ids == accountOrder.map { $0.account.uuidString.lowercased() })
            let ordered = try #require(separateRows(rows()))
            let expected = editing.entries.filter { $0.mark.needsAttention || $0.mark == .saving }.map(\.id)
            try #require(ordered.compactMap(\.editID) == expected)
            let changing = entry.mark == .conflict
            let detail =
                entry.mark == .saving
                ? "Saving to \(provider.title)…"
                : changing
                    ? "Both versions are kept. Keep both as separate files, compare them, or make yours the current version."
                    : "\(why) Your changes are kept on this Mac and sent when they can be."
            if identical && !changing && entry.mark != .saving { try #require(detail.components(separatedBy: "\n").count >= 3) }
            let email = try #require(emails[entry.account])
            return try inspectEditRow(entry, in: window, detail: detail, email: email)
        }
        // Exercise the same card ID across both decisions, with another account offering the same actions.
        for mark in [conflict ? unsent : .conflict, selected.mark] {
            selected.mark = mark
            selected.conflictURL = mark == .conflict ? scratch.path(selected.account.uuidString + "/remote/" + selected.name) : nil
            editing.entries = first ? [selected, other] : [other, selected]
            controller.reload()
            await drainEvents()
            root.layoutSubtreeIfNeeded()
            try #require(!window.isVisible && rows().count == 2)
            for width: CGFloat in [640, 440] {
                window.setContentSize(NSSize(width: width, height: 320))
                root.layoutSubtreeIfNeeded()
                _ = try inspect(other)
                _ = try inspect(selected)
            }
            try #require(editing.calls.isEmpty && opened.isEmpty)
        }
        // A programmatic click alone would succeed even if a different account covered the button.
        var expected = [String]()
        for width: CGFloat in [640, 440] {
            window.setContentSize(NSSize(width: width, height: 320))
            root.layoutSubtreeIfNeeded()
            for item in [selected, other] {
                let button = try #require(try inspect(item).first { $0.title == title })
                try #require(centerHit(button, in: window) === button)
                button.performClick(nil)
                await drainEvents()
                if showing { expectedFolders.append(try #require(parents[item.location])) } else { expected.append("\(command):\(item.id)") }
                try #require(editing.calls == expected && opened == expectedFolders)
                #expect(!window.isVisible && backend.browserRequests.isEmpty)
            }
        }
        selected.mark = .saved
        selected.conflictURL = nil
        editing.entries = first ? [selected, other] : [other, selected]
        controller.reload()
        root.layoutSubtreeIfNeeded()
        #expect(rows().count == 1)
        _ = try inspect(other)
        #expect(editing.calls == expected && opened == expectedFolders)
    }

    @Test func staleReplyCannotClearTheNewSelection() async throws {
        _ = NSApplication.shared
        let first = HeldSource(location: DriveLocation(accountID: UUID()).url)
        let second = HeldSource(location: DriveLocation(accountID: UUID()).url)
        let pane = ViewContainer(url: DriveLocation(accountID: UUID()).url, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.model.sourceFactory = { url, _ in url == first.location ? first : second }
        pane.model.setLocation(first.location)
        await drainEvents()
        let late = try #require(first.deliver)
        pane.model.setLocation(second.location)
        await drainEvents()
        let current = try #require(second.deliver)
        #expect(pane.model.items.map(\.url) == [second.row.url])
        pane.model.selection = [second.row.url]
        current(.init(part: .end, error: .provider("Offline")))
        late(.init(part: .page, items: [first.row]))
        late(.init(part: .end, items: [first.row]))
        await drainEvents()
        #expect(pane.model.items.map(\.url) == [second.row.url])
        #expect(pane.model.selection == [second.row.url])
    }

    private func verifyPartialLayout(_ card: TransferProgressView, pending: String) throws {
        let compact = CGRect(x: 0, y: 0, width: 400, height: card.preferredHeight)
        let window = NSWindow(contentRect: compact, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = card
        card.frame = compact
        card.layoutSubtreeIfNeeded()
        try #require(!window.isVisible && card.bounds.size == compact.size)

        func fields(_ view: NSView) -> [NSTextField] {
            if let label = view as? NSTextField { return [label] }
            return view.subviews.flatMap(fields)
        }
        func readable(_ label: NSTextField) -> Bool {
            guard label.window === window, !label.isHiddenOrHasHiddenAncestor,
                let cell = label.cell, let font = label.font, font.pointSize >= 10,
                let color = label.textColor, color.alphaComponent >= 0.5
            else { return false }
            let size = cell.cellSize
            let text = label.attributedStringValue.size()
            guard label.bounds.width >= max(size.width, text.width),
                label.bounds.height >= max(size.height, text.height),
                !label.bounds.isEmpty, label.visibleRect.contains(label.bounds)
            else { return false }
            var ancestor: NSView? = label
            var opacity: CGFloat = 1
            while let view = ancestor {
                opacity *= min(view.alphaValue, CGFloat(view.layer?.opacity ?? 1))
                guard opacity >= 0.5, view.layer?.isHidden != true,
                    view.bounds.contains(label.convert(label.bounds, to: view))
                else { return false }
                if view === card { return true }
                ancestor = view.superview
            }
            return false
        }

        let visible = fields(card).filter(readable)
        let phrases = ["1 completed", "1 remaining", pending]
        var contributing = [NSTextField]()
        for phrase in phrases {
            let pattern = #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: phrase) + #"(?![\w.-])"#
            let label = try #require(visible.first { $0.stringValue.range(of: pattern, options: .regularExpression) != nil })
            if !contributing.contains(where: { $0 === label }) { contributing.append(label) }
        }
        for (index, label) in contributing.enumerated() {
            let frame = label.convert(label.bounds, to: card)
            for other in contributing.dropFirst(index + 1) {
                #expect(!frame.intersects(other.convert(other.bounds, to: card)))
            }
        }
    }

    @Test func partialFailureHasVisibleRemainingWork() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), ui = ScriptedUI()
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let sources = try ["sent", "pending-47.txt"].map { try scratch.file("src/" + $0, $0 + " bytes") }
        let target = URL(string: "sftp://sample.invalid/dst")!
        let server = CountingTransferProvider(root: scratch.url)
        _ = try scratch.file("dst/sent", "already published")
        RemoteFS.use(server, for: target)
        defer { RemoteFS.use(nil, for: target) }
        let activity = Activity(kind: .copy, sources: sources, destination: target, job: nil)
        activity.progress?.doneItems = 1
        activity.failedSources = [sources[1]]
        activity.errors = ["pending-47.txt could not be copied"]
        activity.state = .failed
        let card = TransferProgressView(window: nil)
        card.operations = controller
        card.update(activity)
        await drainEvents()
        try verifyPartialLayout(card, pending: sources[1].lastPathComponent)
        let view = ActivityPresentation(activity)
        #expect(view.hasFailures && view.actions.contains(.retry))
        card.run(.retry)
        try #require(await poll { controller.activities.last?.state.isEnded == true })
        let retried = try #require(controller.activities.last)
        #expect(retried.sources == [sources[1]] && retried.state == .completed)
        #expect(scratch.read("dst/sent") == "already published")
        #expect(scratch.read("dst/pending-47.txt") == "pending-47.txt bytes")
        #expect(ui.conflicts.isEmpty)
    }
}
#endif

#if M10_INTERFACE
/// The synthetic child must survive from its asynchronous publication until the next
/// collage draw. NSCache may evict it immediately. Keep only this fixture's child
/// images, keyed by the production path, generation and size. Folder caching is real.
private final class CollageChildCache: NSCache<NSString, NSImage>, @unchecked Sendable {
    private let images = Locked<[String: NSImage]>([:])
    override func setObject(_ image: NSImage, forKey key: NSString, cost: Int) {
        images.change { $0[key as String] = image }
    }
    override func object(forKey key: NSString) -> NSImage? { images.value[key as String] }
    override func removeObject(forKey key: NSString) { images.change { $0[key as String] = nil } }
    override func removeAllObjects() { images.change { $0.removeAll() } }
}

extension ConnectSheetAcceptanceTests {
    @Test(arguments: ["folderOpen", "folderEntry", "folderChild", "folderCandidates", "folderPublish"], ["replacement", "symlink"])
    func folderCollagesValidateEachRead(_ interruption: String, _ swap: String) async throws {
        try await checkFolderCollage(interruption, swap)
    }

    @Test(arguments: ["folderChild", "folderCandidates", "folderPublish"])
    func folderChildChangesInvalidateCollage(_ interruption: String) async throws {
        try await checkFolderCollage(interruption, "child")
    }

    @Test(arguments: [128, 256, 512])
    func folderCacheHitChecksChildBeforeAnyScan(_ firstSize: Int) async throws {
        try await checkFolderCollage("cache", "child", firstSize: CGFloat(firstSize))
    }

    private func checkFolderCollage(_ interruption: String, _ swap: String, firstSize: CGFloat = 128) async throws {
        let symlink = swap != "replacement"
        _ = NSApplication.shared
        let scratch = try Scratch(), controller = makeController(ScriptedUI())
        let root = try scratch.folder("share"), local = try scratch.folder("share/tree")
        let inside = try scratch.folder("share/tree/inside"), warm = try scratch.folder("share/tree/warm")
        let photo = try scratch.file("share/tree/inside/photo.png", "original")
        let warmPhoto = try scratch.file("share/tree/warm/photo.png", "original")
        let warmSaved = scratch.path("original-warm")
        let outside = try scratch.folder("other"), saved = scratch.path("original")
        let other = try scratch.file("other/inside/photo.png", "replaced")
        let otherWarm = try scratch.file("other/warm/photo.png", "replaced")
        let parentStamp = Date(timeIntervalSince1970: 1700000000)
        try FileManager.default.setAttributes([.modificationDate: parentStamp], ofItemAtPath: warm.path)
        let target = try #require(FileItem.load(inside)), cached = try #require(FileItem.load(warm))
        let settings = Settings.shared, thumbs = Thumbnails(cache: CollageChildCache())
        let folders = settings.previewFolders, images = settings.previewImages
        let published = Locked<[NSImage]>([]), warmPublished = Locked<[NSImage]>([])
        let warmReady = Locked(0), warmChildReady = Locked(0), insideChildReady = Locked(0)
        settings.previewFolders = true
        settings.previewImages = true
        let lost = Locked(false), recovered = Locked(false), ready = Locked(0)
        let replacing = Locked(false)
        let reads = Locked<[String]>([]), rendered = Locked<[String]>([])
        let observer = NotificationCenter.default.addObserver(forName: Thumbnails.ready, object: nil, queue: .main) { note in
            let path = (note.object as? URL)?.path
            if [inside.path, photo.path, warm.path, warmPhoto.path].contains(path ?? "") {
                #expect(!replacing.value || recovered.value)
            }
            if path == inside.path { ready.change { $0 += 1 } }
            if path == photo.path { insideChildReady.change { $0 += 1 } }
            if path == warm.path { warmReady.change { $0 += 1 } }
            if path == warmPhoto.path { warmChildReady.change { $0 += 1 } }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            settings.previewImages = images
            settings.previewFolders = folders
        }
        let identity = Locked<String?>("A")
        controller.volumeRoots = { [] }
        controller.mountIdentity = { folder in folder.path == root.path ? identity.value : nil }
        controller.observeShareRead = { kind, url in
            if url.path.hasPrefix(local.path) || url.path.hasPrefix(outside.path) {
                #expect(!url.path.hasPrefix(outside.path))
                if swap != "child" || kind == "folderChild" {
                    #expect(!lost.value || recovered.value)
                }
                if url.path.hasPrefix(inside.path) { reads.append(kind) }
            }
        }
        controller.rememberShare(URL(string: "smb://test.invalid/share")!, at: root)
        thumbs.willStoreCollage = { folder, image in
            if folder.path == warm.path {
                #expect(!lost.value || recovered.value)
                warmPublished.append(image)
            }
            if folder.path == inside.path {
                #expect(!lost.value || recovered.value)
                published.append(image)
            }
        }
        func freshPixels(_ image: NSImage) throws -> Bool {
            let bytes = try #require(image.tiffRepresentation)
            let bitmap = try #require(NSBitmapImageRep(data: bytes))
            let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
            return color.greenComponent > 0.8 && color.redComponent < 0.2
        }
        thumbs.localRenderer = { url, done in
            #expect(!lost.value || recovered.value)
            let bytes = try? Data(contentsOf: url)
            #expect(bytes == Data((recovered.value ? "returned-current" : "original").utf8))
            rendered.append(url.path)
            let fresh = bytes == Data("returned-current".utf8)
            done(
                NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
                    (fresh ? NSColor.green : NSColor.red).setFill()
                    NSBezierPath(rect: rect).fill()
                    return true
                })
        }
        let fm = FileManager.default
        thumbs.beforeMediaCheck = { stage, input in
            guard stage == interruption && input.path.hasPrefix(inside.path) && !lost.value else { return }
            replacing.change { $0 = true }
            #expect(insideChildReady.value == (interruption == "folderPublish" ? 1 : 0))
            #expect(ready.value == (interruption == "folderPublish" ? 1 : 0))
            do {
                if !symlink { identity.change { $0 = "B" } }
                let displaced = swap == "child" ? photo : local
                try fm.moveItem(at: displaced, to: saved)
                if symlink {
                    try fm.createSymbolicLink(at: displaced, withDestinationURL: swap == "child" ? other : outside)
                } else {
                    try fm.copyItem(at: outside, to: displaced)
                }
                if swap == "child" {
                    try fm.moveItem(at: warmPhoto, to: warmSaved)
                    try fm.createSymbolicLink(at: warmPhoto, withDestinationURL: otherWarm)
                }
                lost.change { $0 = true }
            } catch { Issue.record(error) }
        }
        func exactPreview(_ folder: FileItem, size: CGFloat) async throws -> NSImage {
            var image: NSImage?
            try #require(
                await poll {
                    image = thumbs.folderPreview(for: folder, size: size)
                    return image?.size.width == size
                })
            return try #require(image)
        }
        for size: CGFloat in [128, 256] {
            let image = try await exactPreview(cached, size: size)
            #expect(try !freshPixels(image))
        }
        try #require(rendered.value.contains(warmPhoto.path))
        try #require(await poll { thumbs.scheduler.runningCount(.folder) == 0 && thumbs.scheduler.pendingCount == 0 && thumbs.outstanding == 0 })
        await drainEvents()
        try #require(warmPublished.value.count == 2 && warmReady.value > 0 && warmChildReady.value > 0)
        warmPublished.change { $0.removeAll() }
        warmReady.change { $0 = 0 }
        warmChildReady.change { $0 = 0 }
        if interruption == "cache" {
            try #require(thumbs.scheduler.runningCount(.folder) == 0 && thumbs.outstanding == 0)
            replacing.change { $0 = true }
            #expect(insideChildReady.value == 0 && ready.value == 0)
            try fm.moveItem(at: warmPhoto, to: warmSaved)
            try fm.createSymbolicLink(at: warmPhoto, withDestinationURL: otherWarm)
            try fm.setAttributes([.modificationDate: parentStamp], ofItemAtPath: warm.path)
            lost.change { $0 = true }
            let stamp = try fm.attributesOfItem(atPath: warm.path)[.modificationDate] as? Date
            try #require(stamp == parentStamp && cached.modificationDate == parentStamp)
            #expect(thumbs.folderPreview(for: cached, size: firstSize) == nil)
        } else {
            #expect(thumbs.folderPreview(for: target, size: 128) == nil)
            if interruption == "folderPublish" {
                try #require(await poll { ready.value == 1 })
                #expect(thumbs.folderPreview(for: target, size: 128) == nil)
                try #require(await poll { thumbs.outstanding == 0 })
                if !lost.value { #expect(thumbs.folderPreview(for: target, size: 128) == nil) }
            }
            try #require(await poll { lost.value && thumbs.scheduler.runningCount(.folder) == 0 && thumbs.outstanding == 0 })
            #expect(published.value.isEmpty)
            #expect(ready.value == (interruption == "folderPublish" ? 1 : 0))
        }
        for size: CGFloat in [128, 256, 512] {
            #expect(thumbs.folderPreview(for: cached, size: size) == nil)
        }
        try #require(await poll { thumbs.scheduler.runningCount(.folder) == 0 && thumbs.outstanding == 0 })
        try #require(await poll { thumbs.scheduler.runningCount(.folder) == 0 && thumbs.scheduler.pendingCount == 0 && thumbs.outstanding == 0 })
        await drainEvents()
        #expect(thumbs.scheduler.runningCount(.folder) == 0 && thumbs.scheduler.pendingCount == 0 && thumbs.outstanding == 0)
        #expect(warmPublished.value.isEmpty && warmReady.value == 0 && warmChildReady.value == 0)
        #expect(published.value.isEmpty && ready.value == (interruption == "folderPublish" ? 1 : 0))
        #expect(insideChildReady.value == (interruption == "folderPublish" ? 1 : 0))
        insideChildReady.change { $0 = 0 }
        if interruption == "folderOpen" { #expect(reads.value.isEmpty) }
        if swap == "child" {
            try fm.removeItem(at: warmPhoto)
            try fm.moveItem(at: warmSaved, to: warmPhoto)
        }
        if interruption != "cache" {
            let displaced = swap == "child" ? photo : local
            if symlink { try fm.removeItem(at: displaced) } else { try fm.moveItem(at: displaced, to: scratch.path("displaced")) }
            try fm.moveItem(at: saved, to: displaced)
        }
        #expect(try Data(contentsOf: other) == Data("replaced".utf8))
        #expect(published.value.isEmpty)
        for path in [photo, warmPhoto] { try Data("returned-current".utf8).write(to: path, options: .atomic) }
        try fm.setAttributes([.modificationDate: parentStamp], ofItemAtPath: warm.path)
        reads.change { $0.removeAll() }
        rendered.change { $0.removeAll() }
        recovered.change { $0 = true }
        identity.change { $0 = "A" }
        let rebuilt = try await exactPreview(target, size: 128)
        #expect(published.value.count == 1 && published.value.first === rebuilt)
        #expect(try freshPixels(rebuilt))
        for size: CGFloat in [128, 256] {
            let current = try await exactPreview(cached, size: size)
            #expect(try freshPixels(current))
            #expect(warmPublished.value.contains { $0 === current })
        }
        #expect(rendered.value.contains(warmPhoto.path))
        if interruption != "folderPublish" {
            #expect(reads.value.contains("folderOpen") && reads.value.contains("folderEntry") && reads.value.contains("folderChild"))
        }
        #expect(rendered.value.contains(inside.appendingPathComponent("photo.png").path))
        #expect(insideChildReady.value > 0)
    }

    @Test(arguments: ["audio", "frame", "quickLook"], ["read", "publish"])
    func mountedThumbnailWorkersDiscardStaleResults(_ kind: String, _ interruption: String) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), ui = ScriptedUI(), identity = Locked<String?>("A")
        let root = try scratch.folder("share"), saved = scratch.path("original")
        let outside = try scratch.folder("other")
        let name = kind == "audio" ? "example.mp3" : kind == "frame" ? "example.mkv" : "example.png"
        let file = try scratch.file("share/" + name, "original")
        _ = try scratch.file("other/" + name, "replaced")
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let rootPath = root.standardizedFileURL.path
        controller.mountIdentity = { folder in folder.standardizedFileURL.path == rootPath ? identity.value : nil }
        controller.rememberShare(URL(string: "smb://test.invalid/share")!, at: root)
        let item = try #require(FileItem.load(file))
        let thumbnails = Thumbnails.shared
        let previous = thumbnails.localRenderer, worker = thumbnails.mediaRenderer, barrier = thumbnails.beforeMediaCheck
        let reads = Locked<[String]>([]), lost = Locked(false), recovered = Locked(false), ready = Locked(0)
        let observer = NotificationCenter.default.addObserver(forName: Thumbnails.ready, object: nil, queue: .main) { note in
            if (note.object as? URL) == file { ready.change { $0 += 1 } }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            thumbnails.localRenderer = previous
            thumbnails.mediaRenderer = worker
            thumbnails.beforeMediaCheck = barrier
        }
        let fm = FileManager.default
        let replacement: @Sendable () -> Void = {
            guard !lost.value && !recovered.value else { return }
            do {
                identity.change { $0 = "B" }
                try fm.moveItem(at: root, to: saved)
                try fm.copyItem(at: outside, to: root)
                lost.change { $0 = true }
            } catch { Issue.record(error) }
        }
        func rendered(_ width: Int) throws -> Data {
            let bitmap = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: width,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                ))
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        let stale = try rendered(8), fresh = try rendered(16)
        thumbnails.beforeMediaCheck = { stage, input in
            guard input == file else { return }
            if stage == (interruption == "read" ? kind : "publish") { replacement() }
        }
        let render: @Sendable (String, URL) -> Data = { step, input in
            reads.append(step)
            #expect(input == file && identity.value == "A")
            #expect((try? Data(contentsOf: input)) == Data("original".utf8))
            return recovered.value ? fresh : stale
        }
        thumbnails.mediaRenderer = render
        thumbnails.localRenderer = { url, done in
            if kind == "frame" { done(nil); return }
            done(NSImage(data: render("quickLook", url)))
        }
        #expect(thumbnails.thumbnail(for: item, size: 128, exact: true) == nil)
        try #require(await poll { lost.value && thumbnails.outstanding == 0 })
        #expect(reads.value == (interruption == "read" ? [] : [kind]))
        #expect(ready.value == 0 && thumbnails.thumbnail(for: item, size: 128, exact: true) == nil)
        #expect(thumbnails.thumbnail(for: item, size: 64) == nil)
        try #require(await poll { thumbnails.outstanding == 0 })
        try fm.moveItem(at: root, to: scratch.path("displaced"))
        try fm.moveItem(at: saved, to: root)
        reads.change { $0.removeAll() }
        recovered.change { $0 = true }
        identity.change { $0 = "A" }
        #expect(thumbnails.thumbnail(for: item, size: 128, exact: true) == nil)
        try #require(await poll { thumbnails.outstanding == 0 && ready.value == 1 })
        let image = try #require(thumbnails.thumbnail(for: item, size: 128, exact: true))
        #expect(image.representations.first?.pixelsWide == 16 && reads.value == [kind])
    }

    @Test(arguments: ["asset", "tracks", "probe", "convert", "retry", "player"])
    func mountedVideoChecksEveryDelayedRead(_ interrupted: String) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), ui = ScriptedUI(), identity = Locked<String?>("A")
        let root = try scratch.folder("share"), saved = scratch.path("original")
        let outside = try scratch.folder("other")
        let file = try scratch.file("share/movie.mp4", "original")
        _ = try scratch.file("other/movie.mp4", "replaced")
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let rootPath = root.standardizedFileURL.path
        controller.mountIdentity = { folder in folder.standardizedFileURL.path == rootPath ? identity.value : nil }
        let pane = ViewContainer(url: DriveLocation(accountID: UUID()).url, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.shareOperations = controller
        let remote = try #require(URL(string: "smb://test.invalid/share"))
        pane.mountEffects = NetworkMounts.Effects(
            volumes: { [(root, remote)] },
            attach: { _, reply in
                Issue.record("Unexpected attachment")
                reply(.failure(URLError(.cannotConnectToHost)))
            })
        let info = InformationPanel(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let video = VideoPreview.shared
        let previous = video.mediaEffects, renderer = Thumbnails.shared.localRenderer
        let pref = Settings.shared.infoShowPreview
        Settings.shared.infoShowPreview = true
        Thumbnails.shared.localRenderer = { _, done in done(NSImage(size: NSSize(width: 8, height: 8))) }
        defer {
            info.clearContent()
            video.stop(for: info)
            video.mediaEffects = previous
            Thumbnails.shared.localRenderer = renderer
            Settings.shared.infoShowPreview = pref
        }
        let order = interrupted == "player" ? ["asset", "tracks", "player"] : ["asset", "tracks", "probe", "convert", "retry", "player"]
        let calls = Locked<[String]>([]), lost = Locked(false), recovered = Locked(false)
        let fm = FileManager.default
        video.mediaEffects = VideoPreview.MediaEffects(
            beforeRead: { step in
                guard step == interrupted && !lost.value && !recovered.value else { return }
                do {
                    identity.change { $0 = "B" }
                    try fm.moveItem(at: root, to: saved)
                    try fm.copyItem(at: outside, to: root)
                    lost.change { $0 = true }
                } catch { Issue.record(error) }
            },
            perform: { step, input in
                calls.append(step)
                #expect(input == file)
                #expect(identity.value == "A" && (try? Data(contentsOf: input)) == Data("original".utf8))
                return step == "asset" ? interrupted == "player" : step != "convert"
            })
        pane.setURL(remote)
        try #require(await poll { pane.model.items.map(\.url) == [file] })
        pane.model.selection = [file]
        info.show(hovered: nil, container: pane)
        try #require(
            await poll(timeout: 8) {
                lost.value && !info.previewStatus.isHidden && info.previewStatus.stringValue.localizedCaseInsensitiveContains("offline")
            })
        #expect(calls.value == Array(order.prefix(while: { $0 != interrupted })))
        #expect(scratch.read("share/movie.mp4") == "replaced")
        try fm.moveItem(at: root, to: scratch.path("displaced"))
        try fm.moveItem(at: saved, to: root)
        calls.change { $0.removeAll() }
        recovered.change { $0 = true }
        identity.change { $0 = "A" }
        pane.reload()
        try #require(await poll { !pane.model.isLoading && pane.model.items.map(\.url) == [file] })
        pane.model.selection = [file]
        info.show(hovered: nil, container: pane)
        try #require(await poll(timeout: 8) { calls.value.last == "player" })
        #expect(calls.value == order)
        #expect(info.previewStatus.isHidden || !info.previewStatus.stringValue.localizedCaseInsensitiveContains("offline"))
    }

    @Test(arguments: ["smb", "nfs", "webdavs"], ["offline", "different", "symlink"])
    func mountedLocalListingAndPreviewVerifyShare(_ scheme: String, _ replacement: String) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), ui = ScriptedUI(), identity = Locked<String?>("A")
        let root = try scratch.folder("share"), inside = try scratch.folder("share/inside")
        let saved = scratch.path("original"), outside = try scratch.folder("replacement")
        let file = try scratch.file("share/inside/preview.txt", "original")
        let pdf = try scratch.file("share/inside/document.pdf", "fixture")
        _ = try scratch.file("replacement/document.pdf", "outside")
        _ = try scratch.file("replacement/preview.txt", "replaced")
        _ = try scratch.file("replacement/unrelated.txt", "wrong")
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let checks = Locked<[String]>([]), listings = Locked<[String]>([]), previews = Locked<[String]>([])
        let rootPath = root.standardizedFileURL.path
        controller.mountIdentity = { folder in
            checks.append(folder.standardizedFileURL.path)
            return folder.standardizedFileURL.path == rootPath ? identity.value : nil
        }
        let reads = Locked<[String]>([])
        controller.observeShareRead = { kind, url in
            if kind == "list" { listings.append(url.standardizedFileURL.path) } else { reads.append(kind + ":" + url.lastPathComponent) }
        }
        let pane = ViewContainer(url: DriveLocation(accountID: UUID()).url, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.shareOperations = controller
        let address = try #require(URL(string: scheme + "://fixture@test.invalid:14000/export"))
        let remote = NetworkMounts.mountURL(address)
        pane.mountEffects = NetworkMounts.Effects(
            volumes: { [(root, remote)] },
            attach: { _, reply in
                Issue.record("Existing export should be reused")
                reply(.failure(URLError(.cannotConnectToHost)))
            })
        let thumbnails = Thumbnails.shared
        let previous = thumbnails.localRenderer
        thumbnails.localRenderer = { url, done in
            previews.append(url.standardizedFileURL.path)
            #expect(url.standardizedFileURL.path == file.standardizedFileURL.path)
            #expect((try? Data(contentsOf: url)) == Data("original".utf8))
            done(NSImage(size: NSSize(width: 8, height: 8)))
        }
        defer { thumbnails.localRenderer = previous }
        pane.setURL(address.appendingPathComponent("inside"))
        try #require(await poll { !pane.model.isLoading && pane.model.items.map(\.name).sorted() == ["document.pdf", "preview.txt"] })
        let original = try #require(pane.model.items.first { $0.url == file })
        let document = try #require(pane.model.items.first { $0.url == pdf })
        let oldPreference = Settings.shared.infoShowPreview
        Settings.shared.infoShowPreview = true
        defer { Settings.shared.infoShowPreview = oldPreference }
        let space = SpacePreviewPanel(), binary = SpacePreviewPanel()
        let info = InformationPanel(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let column = ColumnPreviewView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        defer { space.close(); binary.close(); info.clearContent(); column.information.clearContent() }
        let rendered = Locked<[URL]>([])
        binary.localQuickLook = { url in rendered.append(url) }
        space.localQuickLook = { _ in Issue.record("Unexpected code preview fallback") }
        func exercisePanels(offline: Bool) async throws {
            pane.model.selection = [file]
            try #require(pane.model.selectedItems.map(\.url) == [file])
            reads.change { $0.removeAll() }
            rendered.change { $0.removeAll() }
            space.setPreviewItems([original])
            binary.setPreviewItems([document])
            info.show(hovered: nil, container: pane)
            column.show(file, container: pane)
            if offline {
                try #require(
                    await poll {
                        [space.status, binary.status, info.previewStatus, column.information.previewStatus].allSatisfy {
                            !$0.isHidden && $0.stringValue.localizedCaseInsensitiveContains("offline")
                        }
                    })
                await drainEvents()
                #expect(reads.value.isEmpty && rendered.value.isEmpty)
                #expect([space.code, info.codePreview, column.information.codePreview].allSatisfy { $0.document == nil && !$0.isLoading })
            } else {
                try #require(
                    await poll {
                        [space.code, info.codePreview, column.information.codePreview].allSatisfy {
                            $0.document?.text == "original" && !$0.isLoading
                        } && rendered.value == [pdf] && reads.value.contains("details:preview.txt")
                    })
                #expect(reads.value.filter { $0 == "code:preview.txt" }.count >= 3)
                #expect(reads.value.contains("quickLook:document.pdf"))
            }
        }
        try await exercisePanels(offline: false)
        try #require(listings.value.contains(inside.standardizedFileURL.path))
        _ = thumbnails.thumbnail(for: original, size: 32, exact: true)
        try #require(await poll { thumbnails.outstanding == 0 && !previews.value.isEmpty })
        #expect(thumbnails.thumbnail(for: original, size: 32, exact: true) != nil)
        let fm = FileManager.default
        if replacement == "symlink" {
            try fm.moveItem(at: inside, to: saved)
            try fm.createSymbolicLink(at: inside, withDestinationURL: outside)
        } else {
            identity.change { $0 = replacement == "offline" ? nil : "B" }
            try fm.moveItem(at: root, to: saved)
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            try fm.copyItem(at: outside, to: inside)
        }
        checks.change { $0.removeAll() }
        listings.change { $0.removeAll() }
        previews.change { $0.removeAll() }
        var opener = LocalFileOpening()
        var completed = false
        opener.open = { _ in Issue.record("Opened an unavailable share") }
        opener.applications = { _ in
            Issue.record("Looked up apps for an unavailable share"); return []
        }
        opener.open(original, secondApplication: true, window: nil) { completed = true }
        #expect(completed)
        try await exercisePanels(offline: true)
        checks.change { $0.removeAll() }
        #expect(thumbnails.thumbnail(for: original, size: 32, exact: true) == nil)
        #expect(thumbnails.thumbnail(for: original, size: 128) == nil)
        #expect(thumbnails.thumbnail(for: original, size: 256, exact: true) == nil)
        try #require(await poll { thumbnails.outstanding == 0 && !checks.value.isEmpty })
        #expect(previews.value.isEmpty)
        pane.reload()
        try #require(
            await poll {
                !pane.model.isLoading && !pane.model.isRefreshing && !pane.messageBar.isHidden
                    && pane.messageBar.text.localizedCaseInsensitiveContains("offline")
            })
        #expect(!pane.model.items.map(\.name).contains("unrelated.txt"))
        #expect(!pane.model.rows.contains { $0.item.name == "unrelated.txt" })
        #expect(listings.value.isEmpty && previews.value.isEmpty)
        #expect(checks.value.allSatisfy { $0 == rootPath })
        if replacement == "symlink" {
            try fm.removeItem(at: inside)
            try fm.moveItem(at: saved, to: inside)
        } else {
            try fm.moveItem(at: root, to: scratch.path("displaced"))
            try fm.moveItem(at: saved, to: root)
        }
        identity.change { $0 = "A" }
        _ = try scratch.file("share/inside/returned.txt", "new")
        pane.reload()
        try #require(
            await poll { !pane.model.isLoading && pane.model.items.map(\.name).sorted() == ["document.pdf", "preview.txt", "returned.txt"] })
        #expect(listings.value.contains(inside.standardizedFileURL.path) && pane.model.loadError == nil)
        #expect(pane.messageBar.isHidden || !pane.messageBar.text.localizedCaseInsensitiveContains("offline"))
        try await exercisePanels(offline: false)
        _ = thumbnails.thumbnail(for: original, size: 32, exact: true)
        try #require(await poll { thumbnails.outstanding == 0 && thumbnails.thumbnail(for: original, size: 32, exact: true) != nil })
        previews.change { $0.removeAll() }
        _ = thumbnails.thumbnail(for: original, size: 256, exact: true)
        try #require(await poll { thumbnails.outstanding == 0 && previews.value.contains(file.standardizedFileURL.path) })
        #expect(thumbnails.thumbnail(for: original, size: 256, exact: true) != nil)
    }

    @Test(arguments: ["smb", "nfs", "webdavs"], [true, false])
    func mountSuffixMustStayWithinExport(_ scheme: String, _ existing: Bool) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), ui = ScriptedUI()
        let root = try scratch.folder("share"), outside = try scratch.folder("share-other")
        _ = try scratch.folder("share/inside")
        _ = try scratch.folder("share-other/inner")
        _ = try scratch.folder("share/inside/child")
        try FileManager.default.createSymbolicLink(at: scratch.path("share/link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(atPath: scratch.path("share/inside/relative").path, withDestinationPath: "../../share-other")
        let text = scheme + "://fixture@test.invalid:14000/export"
        let remote = NetworkMounts.mountURL(try #require(URL(string: text)))
        for suffix in [
            "../share-other", "%2E%2e/share-other", "inside/%2e%2E/../share-other",
            "..%2fshare-other", "%2e%2e%2Fshare-other", "inside%2Fchild", "inside%2fchild", "inside%5Cchild", "link", "link/inner",
            "inside/relative/inner",
        ] {
            let request = try #require(URL(string: text + "/" + suffix))
            #expect(NetworkMounts.path(of: NetworkMounts.mountURL(request), onVolume: root, mountedFrom: remote) == nil)
            let original = DriveLocation(accountID: UUID()).url
            let pane = ViewContainer(url: original, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
            let controller = makeController(ui)
            controller.volumeRoots = { [] }
            let registrations = Locked<[URL]>([])
            controller.mountIdentity = { url in
                registrations.append(url); return "A"
            }
            pane.shareOperations = controller
            pane.model.sourceFactory = { url, _ in
                if url.isFileURL { Issue.record("Escaping URL became local navigation") }
                return HeldSource(location: url)
            }
            var attached = 0
            pane.mountEffects = NetworkMounts.Effects(
                volumes: { existing ? [(root, remote)] : [] },
                attach: { _, reply in
                    attached += 1
                    reply(.success((root, remote)))
                })
            pane.setURL(request)
            await drainEvents()
            let needsRoot = suffix == "link" || suffix.hasPrefix("link/") || suffix.hasPrefix("inside/relative/")
            #expect(attached == (!existing && needsRoot ? 1 : 0))
            #expect(pane.model.location == original && registrations.value.isEmpty)
            #expect(!pane.messageBar.isHidden && pane.messageBar.isError)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["inner"])
        }
    }

    @Test(arguments: ["new", "parentFirst", "nestedFirst"], ["smb", "nfs", "webdavs"])
    func nestedNavigationProtectsSiblings(order: String, scheme: String) async throws {
        _ = NSApplication.shared
        let existing = order != "new"
        let scratch = try Scratch(), ui = ScriptedUI()
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let root = try scratch.folder("share")
        let nested = try scratch.folder("share/inside")
        let sibling = try scratch.folder("share/sibling")
        let file = try scratch.file("src/file", "original")
        let prefix = scheme == "smb" ? "/share" : (scheme == "nfs" ? "/exports/B" : "/dav/groups/B")
        let requested = try #require(URL(string: scheme + "://fixture@test.invalid:14000" + prefix))
        let remote = NetworkMounts.mountURL(requested)
        let wrong = remote.deletingLastPathComponent().appendingPathComponent("A")
        let decoy = try scratch.folder("decoy")
        let request = requested.appendingPathComponent("inside")
        let parent = try scratch.folder("parent")
        let wrongUser = try #require(URL(string: remote.absoluteString.replacingOccurrences(of: "fixture@", with: "other@")))
        let wrongPort = try #require(URL(string: remote.absoluteString.replacingOccurrences(of: ":14000", with: ":14001")))
        let wrongHost = try #require(URL(string: remote.absoluteString.replacingOccurrences(of: "test.invalid", with: "other.invalid")))
        var wrongProtocol = try #require(URLComponents(url: remote, resolvingAgainstBaseURL: false))
        wrongProtocol.scheme = scheme == "smb" ? "nfs" : "smb"
        let wrongScheme = try #require(wrongProtocol.url)
        let mismatches = [
            wrong, wrongUser, wrongPort, wrongHost, wrongScheme,
            remote.appendingPathComponent("in"), remote.appendingPathComponent("inside-other"),
        ]
        for candidate in mismatches {
            #expect(NetworkMounts.path(of: NetworkMounts.mountURL(request), onVolume: decoy, mountedFrom: candidate) == nil)
        }
        let invalid = mismatches.map { (decoy, $0) }
        var valid: [(URL, URL)] = [(root, remote)]
        if existing && scheme != "smb" {
            let outer = remote.deletingLastPathComponent()
            let longer = try #require(NetworkMounts.path(of: NetworkMounts.mountURL(request), onVolume: parent, mountedFrom: outer))
            try #require(longer.standardizedFileURL.path == parent.appendingPathComponent("B/inside").standardizedFileURL.path)
            valid.insert((parent, outer), at: order == "parentFirst" ? 0 : 1)
        }
        let pane = ViewContainer(url: DriveLocation(accountID: UUID()).url, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.model.sourceFactory = { url, _ in HeldSource(location: url) }
        var lookups = 0, mounts = 0
        let identity = Locked<String?>("A")
        let paths = Locked<[String]>([])
        let expected = root.standardizedFileURL.path
        controller.mountIdentity = { url in
            let path = url.standardizedFileURL.path
            paths.append(path)
            return path == expected ? identity.value : nil
        }
        defer {
            #expect(paths.value.count >= 2)
            #expect(Set(paths.value) == [expected])
        }
        pane.shareOperations = controller
        pane.mountEffects = NetworkMounts.Effects(
            volumes: {
                lookups += 1
                return existing ? invalid + valid : invalid
            },
            attach: { _, reply in
                mounts += 1
                reply(.success((root, remote)))
            })
        pane.setURL(request)
        await drainEvents()
        #expect(lookups == 1 && mounts == (existing ? 0 : 1))
        try #require(pane.model.location.standardizedFileURL.path == nested.standardizedFileURL.path)
        let prior = paths.value.count
        try #require(prior > 0)
        identity.change { $0 = "B" }
        let receipts = try await controller.perform(.move, [file], to: sibling)
        #expect(paths.value.count > prior)
        #expect(receipts.isEmpty && scratch.read("src/file") == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: sibling.path).isEmpty)
    }
}
#endif

#if M10_INTERFACE
extension ConnectSheetAcceptanceTests {
    @Test(
        arguments: [
            "nfs://fixture@test.invalid:14000/exports/B", "webdavs://fixture@test.invalid:14000/dav/groups/B",
            "smb://fixture@test.invalid:14000/share",
        ],
        ["sibling", "partial", "scheme", "user", "port", "host"])
    func wrongExportNeverBecomesLocalNavigation(_ text: String, mismatch: String) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch(), wrong = try scratch.folder("other")
        let requested = try #require(URL(string: text))
        let root = NetworkMounts.mountURL(requested)
        var wrongParts = try #require(URLComponents(url: root, resolvingAgainstBaseURL: false))
        switch mismatch {
        case "sibling": wrongParts.path = root.deletingLastPathComponent().appendingPathComponent("A").path
        case "partial": wrongParts.path += "/in"
        case "scheme": wrongParts.scheme = root.scheme == "smb" ? "nfs" : "smb"
        case "user": wrongParts.user = "other"
        case "port": wrongParts.port = 14001
        default: wrongParts.host = "other.invalid"
        }
        let sibling = try #require(wrongParts.url)
        let request = requested.appendingPathComponent("inside")
        #expect(NetworkMounts.path(of: NetworkMounts.mountURL(request), onVolume: wrong, mountedFrom: sibling) == nil)
        let original = DriveLocation(accountID: UUID()).url
        let pane = ViewContainer(url: original, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        pane.model.sourceFactory = { url, _ in HeldSource(location: url) }
        let ui = ScriptedUI(), controller = makeController(ui)
        controller.volumeRoots = { [] }
        let registrations = Locked<[URL]>([])
        controller.mountIdentity = { url in
            registrations.append(url); return nil
        }
        pane.shareOperations = controller
        var attempted = false
        pane.mountEffects = NetworkMounts.Effects(
            volumes: { [(wrong, sibling)] },
            attach: { _, reply in
                #expect(pane.model.location == original && registrations.value.isEmpty)
                attempted = true
                reply(.success((wrong, sibling)))
            })
        pane.setURL(request)
        await drainEvents()
        #expect(attempted && pane.model.location == original)
        #expect(registrations.value.isEmpty)
        #expect(!pane.messageBar.isHidden && pane.messageBar.isError)
    }
}
#endif

#if M10_CONNECTED
@MainActor @Suite(.serialized, .isolatedSettings)
struct DropboxRestartAcceptanceTests {
    @Test func persistedHoldSurvivesProcessExit() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: try #require(env["M10_RESTART_DIRECTORY"]), isDirectory: true)
        let id = try #require(env["M10_ACCOUNT"].flatMap(UUID.init(uuidString:)))
        let edit = try #require(env["M10_EDIT"].flatMap(UUID.init(uuidString:)))
        let operation = try #require(env["M10_UPLOAD"].flatMap(UUID.init(uuidString:)))
        let snapshot = Data(try #require(env["M10_MARKER"]).utf8)
        var marker = snapshot
        let otherID = try #require(env["M10_OTHER_EDIT"].flatMap(UUID.init(uuidString:)))
        let otherOperation = try #require(env["M10_OTHER_UPLOAD"].flatMap(UUID.init(uuidString:)))
        var otherBytes = Data(marker.reversed())
        let uploads = Locked<[(String, String?, UUID, Data)]>([])
        let watchEvents = Locked<[UUID]>([])
        let seed = env["M10_STAGE"] == "seed", rotate = env["M10_TRANSITION"] == "rotation"
        let replaced = env["M10_STAGE"] == "replacement"
        let phase = try #require(env["M10_TRANSITION"])
        let registration = try SavedRegistration(id)
        let checkpoint = folder.appendingPathComponent("account-records")
        if seed {
            try #require(!FileManager.default.fileExists(atPath: checkpoint.path))
            try registration.seed()
        } else {
            try registration.restore(from: checkpoint)
        }
        let initialRegistration = try registration.checkedBytes()
        defer {
            // Capture the final production state, including the replacement-key process.
            do {
                let current = try registration.checkedBytes()
                try #require(current == initialRegistration)
                try current.write(to: checkpoint, options: seed ? .withoutOverwriting : .atomic)
            } catch { Issue.record(error) }
        }
        if phase == "legacyConflict" {
            try await legacyConflict(directory: folder, account: id, edit: edit, operation: operation, snapshot: snapshot, seed: seed)
            return
        }
        if phase == "cleanup" || phase == "afterReplace" {
            let coordinator = CloudEditCoordinator()
            let root = DropboxLocation(accountID: id).url
            defer { coordinator.restoresAtLaunch = false; RemoteFS.use(nil, for: root) }
            Settings.store.set("fixture", forKey: "dropboxAppKey")
            let removed = Locked<[UUID]>([])
            let replacements = Locked<[UUID]>([])
            let replacedBytes = Locked<[Data]>([])
            let calls = Locked<[String]>([])
            let uploaded = Locked<[UUID]>([])
            let backend = try ProviderReleaseTests.savedDropbox(
                id: id, directory: folder, editing: coordinator, existingRegistration: true,
                expectedUpload: { seed ? .init(path: "/cleanup.txt", revision: nil, bytes: snapshot, operation: operation) : nil },
                observeUpload: { _, _, request, _ in uploaded.append(request) },
                removeSession: { request in
                    removed.append(request)
                    if seed && phase == "cleanup" { throw URLError(.cannotRemoveFile) }
                },
                afterReplace: { job, url in
                    replacements.append(job.operationID)
                    if phase == "afterReplace" && job.phase == "done" {
                        replacedBytes.append(try Data(contentsOf: url))
                        throw POSIXError(.EIO)
                    }
                }, prepare: { _ in }
            ) { calls.append($0) }
            let client = try #require(backend.store.client(for: id))
            let local = folder.appendingPathComponent("cleanup.txt")
            let journal = client.journal.folder.appendingPathComponent(operation.uuidString + ".json")
            let baseline = folder.appendingPathComponent("confirmed-result")
            // The transport invents a fresh UUID on session start. Rehydrate only that
            // synthetic identifier in the next process, never an actual provider token.
            let evidence = folder.appendingPathComponent("synthetic-session")
            let unrelated = otherOperation.uuidString
            try #require(operation != otherOperation)
            try await client.tokens.saveSecret(unrelated, id: otherOperation)
            func retainSession() async throws {
                #expect(calls.value == ["start", "append", "upload"])
                #expect(try await client.tokens.secret(otherOperation) == unrelated)
                let stored = try #require(try await client.tokens.secret(operation))
                let session = try #require(UUID(uuidString: stored))
                try #require(stored == session.uuidString && session != operation && session != otherOperation)
                try JSONEncoder().encode(session).write(to: evidence, options: .withoutOverwriting)
            }
            if seed {
                try marker.write(to: local)
            } else {
                #expect(try Data(contentsOf: journal) == Data(contentsOf: baseline))
                let session = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: evidence))
                try #require(try await client.tokens.secret(operation) == nil)
                try await client.tokens.saveSecret(session.uuidString, id: operation)
                try #require(try await client.tokens.secret(operation) == session.uuidString)
                try #require(removed.value.isEmpty && replacements.value.isEmpty)
            }
            if seed && phase == "afterReplace" {
                await #expect(throws: (any Error).self) {
                    _ = try await client.upload(local, to: "/cleanup.txt", operationID: operation)
                }
                try #require(replacedBytes.value.count == 1)
                let persisted = replacedBytes.value[0]
                #expect(try Data(contentsOf: journal) == persisted)
                let done = try JSONDecoder().decode(DropboxOperation.self, from: persisted)
                #expect(done.phase == "done" && done.operationID == operation)
                #expect(done.result?.tag == "file" && done.result?.contentHash == DropboxContentHash.hash(marker))
                #expect(removed.value.isEmpty && uploaded.value == [operation])
                try await retainSession()
                try persisted.write(to: baseline, options: .withoutOverwriting)
                return
            }
            let result = try await client.upload(local, to: "/cleanup.txt", operationID: operation)
            try #require(result.tag == "file" && result.contentHash == DropboxContentHash.hash(marker))
            let saved = try #require(try client.journal.load(operation))
            #expect(saved.phase == "done" && saved.result?.id == result.id && saved.result?.rev == result.rev)
            if seed {
                #expect(removed.value == [operation] && uploaded.value == [operation])
                try await retainSession()
                try Data(contentsOf: journal).write(to: baseline, options: .withoutOverwriting)
            } else {
                #expect(calls.value.isEmpty && uploaded.value.isEmpty)
                #expect(removed.value == [operation])
                #expect(try await client.tokens.secret(operation) == nil)
                #expect(try await client.tokens.secret(otherOperation) == unrelated)
                #expect(replacements.value.isEmpty)
                #expect(try Data(contentsOf: journal) == Data(contentsOf: baseline))
            }
            #expect(try Data(contentsOf: local) == marker)
            return
        }
        if phase.hasPrefix("copy-") {
            try await interruptedCopy(
                directory: folder, account: id, edit: edit, marker: phase.hasPrefix("copy-doneZero") ? Data() : marker,
                phase: String(phase.dropFirst(5)), seed: seed)
            return
        }
        let uncertain = ["uncertain", "committing"].contains(phase)
        let journaled = uncertain || ["prepared", "late", "corrupt", "inaccessible", "inconsistent", "inconsistentSame"].contains(phase)
        var expectedPhase = uncertain ? phase : "prepared"
        let damaged = Data("invalid fixture journal".utf8)
        let active = CloudEditCoordinator()
        active.saveDelay = 0.02
        active.observedWatcherSave = { watchEvents.append($0) }
        let calls = Locked<[String]>([])
        let root = DropboxLocation(accountID: id).url
        let state = CloudEditState.unsent("Saved changes have not reached the cloud.")
        defer { active.restoresAtLaunch = false; RemoteFS.use(nil, for: root) }
        Settings.store.set(replaced ? "replacement" : "fixture", forKey: "dropboxAppKey")
        let permitted = Locked<ConnectedUploadIntent?>(nil)
        let backend = try ProviderReleaseTests.savedDropbox(
            id: id, directory: folder, editing: active, existingRegistration: true,
            expectedUpload: { permitted.value },
            observeUpload: { path, rev, op, bytes in uploads.append((path, rev, op, bytes)) },
            prepare: { client in
                guard seed else { return }
                let directory = DropboxEditEngine(client: client).directory
                try #require(directory.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/"))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let local = directory.appendingPathComponent("draft.txt")
                try marker.write(to: local)
                let upload = directory.appendingPathComponent(operation.uuidString + ".upload")
                try snapshot.write(to: upload)
                if journaled {
                    var job = DropboxOperation(operationID: operation, kind: "upload", path: "/draft.txt")
                    job.phase = expectedPhase
                    job.localURL = upload
                    job.total = Int64(snapshot.count)
                    job.offset = uncertain ? job.total : 0
                    job.hasSession = uncertain
                    job.revision = "old"
                    job.hash = try DropboxContentHash.hash(upload)
                    job.fingerprint = try #require(JobJournal.Fingerprint(upload))
                    try client.journal.save(job)
                }
                var record = DropboxEditStore.Session(
                    id: edit, localURL: local,
                    file: DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "old"), sentHash: "old")
                record.uploadOperation = operation
                record.state = state
                try JSONEncoder().encode(record).write(to: directory.appendingPathComponent(edit.uuidString + ".json"))
                let other = directory.appendingPathComponent("second.txt")
                try otherBytes.write(to: other)
                var remaining = DropboxEditStore.Session(
                    id: otherID, localURL: other,
                    file: DropboxItem(id: "id:other", name: "second.txt", path: "/second.txt", rev: "old"), sentHash: "old")
                remaining.uploadOperation = otherOperation
                remaining.state = state
                try JSONEncoder().encode(remaining).write(to: directory.appendingPathComponent(otherID.uuidString + ".json"))
            }
        ) { calls.append($0) }
        let accounts = CloudAccounts()
        accounts.backend = AppDelegate.productionCloudBackend(catalog: { CloudProviderDescriptor.catalog }) {
            if $0 == .dropbox { return backend }
            return DemoCloudBackend()
        }
        let client = try #require(backend.store.client(for: id))
        try #require(!client.isOffline || replaced)
        let directory = DropboxEditEngine(client: client).directory
        let priorUpload = directory.appendingPathComponent(operation.uuidString + ".upload")
        let priorRecord = client.journal.folder.appendingPathComponent(operation.uuidString + ".json")
        let initialRecord = journaled ? try Data(contentsOf: priorRecord) : nil
        var expectedRecord = initialRecord
        func verifyJournal() throws {
            if let expectedRecord { #expect(try Data(contentsOf: priorRecord) == expectedRecord) }
        }
        let path = directory.appendingPathComponent(edit.uuidString + ".json")
        func verifyOther() async throws {
            let path = directory.appendingPathComponent(otherID.uuidString + ".json")
            let durable = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: path))
            let pending = await client.edits.pending()
            let other = try #require(pending.first { $0.id == otherID })
            for record in [durable, other] {
                #expect(record.state == state && record.id == otherID && record.uploadOperation == otherOperation)
                #expect(record.file.id == "id:other" && record.file.rev == "old")
                #expect(try Data(contentsOf: record.localURL) == otherBytes)
            }
        }
        var listed = false
        func checkEdit() async throws {
            try #require(try registration.checkedBytes() == initialRegistration)
            try await verifyOther()
            try verifyJournal()
            #expect(uploads.value.isEmpty)
            #expect(try Data(contentsOf: priorUpload) == snapshot)
            if expectedPhase == "corrupt" {
                #expect(try Data(contentsOf: client.journal.folder.appendingPathComponent(operation.uuidString + ".json")) == damaged)
            } else if journaled {
                let job = try #require(try client.journal.load(operation))
                #expect(job.phase == expectedPhase && job.operationID == operation && job.kind == "upload")
                #expect(job.path == "/draft.txt" && job.revision == "old" && job.localURL == priorUpload)
                #expect(job.total == Int64(snapshot.count))
                #expect(job.hasSession == (expectedPhase != "prepared"))
                #expect(job.offset == (job.hasSession ? job.total : 0))
                #expect(job.fingerprint == JobJournal.Fingerprint(priorUpload))
                #expect(try job.hash == DropboxContentHash.hash(priorUpload))
            }
            let persisted = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: path))
            let pending = await client.edits.pending()
            let current = try #require(pending.first { $0.id == edit })
            for record in [persisted, current] {
                #expect(record.id == edit && record.uploadOperation == operation && record.state == state)
                #expect(record.file.id == "id:pending" && record.file.rev == "old")
                #expect(try Data(contentsOf: record.localURL) == marker)
            }
            #expect(calls.value == (seed && listed ? ["list"] : []))
        }
        try await checkEdit()
        if replaced {
            try #require(!RemoteFS.hasRegistration(for: root))
            await #expect(throws: (any Error).self) { try await client.listPage() }
            active.restoresAtLaunch = true
            active.restore(client)
            NotificationCenter.default.post(name: CloudAccounts.changed, object: nil)
            backend.checkForChanges(nil)
            await active.waitForRecovery()
            active.retryUnsent()
            await active.waitForRecovery()
            #expect(calls.value.isEmpty && !RemoteFS.hasRegistration(for: root))
            try await checkEdit()
            return
        }
        if seed {
            _ = try await client.listPage()
            listed = true
            let before = calls.value.count
            if rotate { Settings.store.set("replacement", forKey: "dropboxAppKey") } else { Settings.store.removeObject(forKey: "dropboxAppKey") }
            await #expect(throws: (any Error).self) { try await client.listPage() }
            try #require(await poll { !RemoteFS.hasRegistration(for: root) })
            #expect(calls.value.count == before)
            try await checkEdit()
            if rotate { return }
            Settings.store.set("fixture", forKey: "dropboxAppKey")
            try #require(await poll { RemoteFS.hasRegistration(for: root) })
        }
        active.restoresAtLaunch = true
        active.restore(client)
        await active.waitForRecovery()
        active.retryUnsent()
        await active.waitForRecovery()
        try #require(active.contains(edit) && active.contains(otherID))
        try await checkEdit()
        if !seed {
            func reconnect() async throws {
                client.reached(URLError(.notConnectedToInternet))
                try #require(client.isOffline)
                NotificationCenter.default.post(name: CloudAccounts.changed, object: nil)
                await active.waitForRecovery()
                client.reached(nil)
                try #require(!client.isOffline)
                NotificationCenter.default.post(name: CloudAccounts.changed, object: nil)
                await active.waitForRecovery()
            }
            try await reconnect()
            try await checkEdit()
            let baseline = watchEvents.value.count
            otherBytes.append(Data("-watcher".utf8))
            try otherBytes.write(to: directory.appendingPathComponent("second.txt"))
            try #require(await poll { watchEvents.value.dropFirst(baseline).contains(otherID) })
            await active.waitForRecovery()
            try await checkEdit()
            if rotate || (journaled && phase != "inconsistentSame") {
                let priorCount = watchEvents.value.count
                marker.append(Data("-latest".utf8))
                try marker.write(to: directory.appendingPathComponent("draft.txt"))
                try #require(await poll { watchEvents.value.dropFirst(priorCount).contains(edit) })
                await active.waitForRecovery()
                try await checkEdit()
            }
            if phase == "late" {
                var job = try #require(try client.journal.load(operation))
                try #require(job.phase == "prepared")
                job.phase = "uncertain"
                job.offset = job.total
                job.hasSession = true
                try client.journal.save(job)
                expectedPhase = job.phase
                expectedRecord = try Data(contentsOf: priorRecord)
            } else if phase == "corrupt" {
                try damaged.write(to: client.journal.folder.appendingPathComponent(operation.uuidString + ".json"))
                expectedPhase = "corrupt"
                expectedRecord = damaged
            }
            let target = DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "new")
            func refuseResolutions() async throws {
                let effectsBefore = calls.value
                defer { #expect(calls.value == effectsBefore) }
                let before = try Data(contentsOf: path)
                try #require(active.contains(edit))
                active.keepBoth(edit)
                await active.waitForRecovery()
                #expect(calls.value == effectsBefore && uploads.value.isEmpty)
                #expect(try Data(contentsOf: path) == before)
                let held = try #require(await client.edits.session(edit))
                #expect(held.uploadOperation == operation && held.file.rev == "old")
                #expect(try Data(contentsOf: held.localURL) == marker)
                #expect(try Data(contentsOf: priorUpload) == snapshot)
                if phase != "inaccessible" { try verifyJournal() }
                for update in [false, true] {
                    if update {
                        await #expect(throws: (any Error).self) { try await client.edits.replace(edit, expectedCurrent: target) }
                    } else {
                        await #expect(throws: (any Error).self) { try await client.edits.replaceSession(edit) }
                    }
                    #expect(try Data(contentsOf: path) == before)
                    if phase != "inaccessible" { try verifyJournal() }
                }
                #expect(try Data(contentsOf: path) == before)
                let afterReplace = try #require(await client.edits.session(edit))
                #expect(afterReplace.file.rev == "old" && afterReplace.uploadOperation == operation)
                #expect(uploads.value.isEmpty && !calls.value.contains("upload"))
                await #expect(throws: (any Error).self) { try await client.edits.saveAsCopy(edit, to: "/separate.txt") }
                #expect(try Data(contentsOf: path) == before)
                if phase != "inaccessible" { try verifyJournal() }
                let afterCopy = try #require(await client.edits.session(edit))
                #expect(afterCopy.file.rev == "old" && afterCopy.uploadOperation == operation)
                #expect(uploads.value.isEmpty && !calls.value.contains("upload"))
                #expect(try Data(contentsOf: afterCopy.localURL) == marker)
                #expect(try Data(contentsOf: priorUpload) == snapshot)
            }
            if phase == "inconsistent" || phase == "inconsistentSame" {
                let prepared = try #require(try client.journal.load(operation))
                let original = try Data(contentsOf: path)
                let substitute = priorUpload.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".upload")
                try snapshot.write(to: substitute, options: .withoutOverwriting)
                let substituteIdentity = try #require(JobJournal.Fingerprint(substitute))
                let outside = folder.appendingPathComponent(priorUpload.lastPathComponent)
                try #require(outside.deletingLastPathComponent().standardizedFileURL != directory.standardizedFileURL)
                try snapshot.write(to: outside, options: .withoutOverwriting)
                let outsideIdentity = try #require(JobJournal.Fingerprint(outside))
                for field in [
                    "phase", "kind", "path", "revision", "operation", "version", "snapshot", "outside", "hash", "offset", "negative",
                    "noSessionOffset", "noSessionAppend", "preparedProposal", "conflictWithoutSession", "conflictIncomplete", "conflictProposal",
                    "size", "negativeSize",
                    "proposedNegative", "proposedExcess", "proposedBackwards", "proposedEqual", "proposedMissing", "inode", "modified",
                    "fingerprintSize", "missingFingerprint",
                ] {
                    var invalid = prepared
                    switch field {
                    case "phase": invalid.phase = "unsupported"
                    case "kind": invalid.kind = "download"
                    case "path": invalid.path = "/second.txt"
                    case "revision": invalid.revision = "different"
                    case "operation": invalid.operationID = otherOperation
                    case "version": invalid.version = 99
                    case "outside": invalid.localURL = outside; invalid.fingerprint = outsideIdentity
                    case "snapshot": invalid.localURL = substitute; invalid.fingerprint = substituteIdentity
                    case "hash": invalid.hash = DropboxContentHash.hash(Data(snapshot.map { $0 ^ 1 }))
                    case "offset": invalid.offset = invalid.total + 1
                    case "negative": invalid.offset = -1
                    case "noSessionOffset":
                        try #require(!invalid.hasSession && invalid.total > 1)
                        invalid.offset = 1
                    case "noSessionAppend":
                        invalid.phase = "appending"
                        invalid.proposedOffset = 1
                    case "preparedProposal":
                        invalid.hasSession = true
                        invalid.proposedOffset = 1
                    case "conflictWithoutSession", "conflictIncomplete", "conflictProposal":
                        invalid.phase = "conflict"
                        invalid.rejectionEvidence = "409:path:conflict:file"
                        invalid.hasSession = field != "conflictWithoutSession"
                        invalid.offset = field == "conflictIncomplete" ? invalid.total - 1 : invalid.total
                        if field == "conflictProposal" { invalid.proposedOffset = invalid.total }
                    case "negativeSize": invalid.total = -1
                    case "inode": invalid.fingerprint?.inode ^= 1
                    case "modified": invalid.fingerprint?.modified -= 1
                    case "fingerprintSize": invalid.fingerprint?.size += 1
                    case "missingFingerprint": invalid.fingerprint = nil
                    case "proposedNegative", "proposedExcess", "proposedBackwards", "proposedEqual", "proposedMissing":
                        invalid.phase = "appending"
                        invalid.hasSession = true
                        invalid.offset = 2
                        if field == "proposedNegative" { invalid.proposedOffset = -1 }
                        if field == "proposedExcess" { invalid.proposedOffset = invalid.total + 1 }
                        if field == "proposedBackwards" { invalid.proposedOffset = 1 }
                        if field == "proposedEqual" { invalid.proposedOffset = invalid.offset }
                    default: invalid.total += 1
                    }
                    let data = try JSONEncoder().encode(invalid)
                    try data.write(to: priorRecord, options: .atomic)
                    expectedRecord = data
                    let effectsBefore = calls.value
                    active.save(edit)
                    await active.waitForRecovery()
                    try verifyJournal()
                    #expect(try Data(contentsOf: path) == original)
                    await #expect(throws: (any Error).self) { try await client.edits.save(edit) }
                    try verifyJournal()
                    #expect(try Data(contentsOf: path) == original)
                    try await refuseResolutions()
                    #expect(calls.value == effectsBefore)
                    try await reconnect()
                    try verifyJournal()
                    #expect(try Data(contentsOf: path) == original)
                    #expect(uploads.value.isEmpty && !calls.value.contains("upload"))
                    #expect(calls.value == effectsBefore)
                    #expect(try Data(contentsOf: outside) == snapshot)
                    #expect(JobJournal.Fingerprint(outside) == outsideIdentity)
                    #expect(try Data(contentsOf: substitute) == snapshot)
                    #expect(JobJournal.Fingerprint(substitute) == substituteIdentity)
                    try await verifyOther()
                }
                return
            }
            if phase == "inaccessible" {
                let folder = client.journal.folder
                let record = folder.appendingPathComponent(operation.uuidString + ".json")
                let original = try Data(contentsOf: record)
                let fm = FileManager.default
                let attrs = try fm.attributesOfItem(atPath: folder.path)
                let permissions = try #require(attrs[.posixPermissions] as? NSNumber)
                try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
                defer { try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path) }
                try #require(!fm.fileExists(atPath: record.path))
                #expect(throws: (any Error).self) { try Data(contentsOf: record) }
                let effectsBefore = calls.value
                active.save(edit)
                await active.waitForRecovery()
                #expect(calls.value == effectsBefore)
                #expect(uploads.value.isEmpty && !calls.value.contains("upload"))
                try await refuseResolutions()
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path)
                #expect(try Data(contentsOf: record) == original)
                try await checkEdit()
                return
            }
            let effectsBefore = calls.value
            if rotate || phase == "prepared" || phase == "removal" {
                permitted.change {
                    $0 = .init(
                        path: "/draft.txt", revision: "old", bytes: marker,
                        operation: phase == "removal" ? operation : nil,
                        excluding: phase == "removal" ? [otherOperation] : [operation, otherOperation])
                }
            }
            #if M10_INTERFACE
            try #require(phase == "rotation" || phase == "removal")
            try await checkRestoredActivity(active, edit: edit, account: id, recovery: .configurationChanged, send: true) {
                calls.value
            }
            #else
            active.save(edit)
            #endif
            await active.waitForRecovery()
            if uncertain || phase == "late" || phase == "corrupt" {
                #expect(calls.value == effectsBefore)
                try await checkEdit()
                try await refuseResolutions()
                try await checkEdit()
                try await reconnect()
                try verifyJournal()
                active.save(edit)
                await active.waitForRecovery()
                try await checkEdit()
                return
            }
            if let initialRecord { #expect(try Data(contentsOf: priorRecord) == initialRecord) }
            try #require(uploads.value.count == 1)
            let (path, revision, requestID, sent) = uploads.value[0]
            #expect(path == "/draft.txt" && revision == "old")
            #expect(sent == marker)
            if rotate || journaled {
                #expect(requestID != operation && requestID != otherOperation)
                #expect(try Data(contentsOf: priorUpload) == snapshot)
            } else {
                #expect(requestID == operation)
            }
            let saved = try #require(await client.edits.session(edit))
            #expect(saved.state == .saved && saved.uploadOperation == nil)
            #expect(try Data(contentsOf: saved.localURL) == marker)
            #expect(calls.value == (rotate || journaled ? ["metadata", "start", "append", "upload"] : ["start", "append", "upload"]))
            try await verifyOther()
            try await reconnect()
            if let initialRecord { #expect(try Data(contentsOf: priorRecord) == initialRecord) }
            if journaled { #expect(try Data(contentsOf: priorUpload) == snapshot) }
            #expect(uploads.value.count == 1)
            #expect(calls.value == (rotate || journaled ? ["metadata", "start", "append", "upload"] : ["start", "append", "upload"]))
            try await verifyOther()
        }
    }
}
#endif

#if M10_CONNECTED && !M10_INTERFACE
extension StartupReleaseAcceptanceTests {
    @Test(
        arguments: ["copy", "replace", "explicit"],
        ["prepared", "preparedSame", "conflict", "conflictSame", "late", "uncertain", "committing", "invalid", "wrongTarget", "zero", "zeroInvalid"])
    func conflictResolutionChecksAfterMetadata(action: String, scenario: String) async throws {
        let copying = action == "copy"
        let blocked = ["uncertain", "committing", "invalid", "wrongTarget", "zeroInvalid"].contains(scenario)
        let phase =
            scenario.hasPrefix("zero")
            ? "conflict" : (blocked && scenario != "wrongTarget" ? scenario : (scenario.hasPrefix("conflict") ? "conflict" : "prepared"))
        let effects = Locked<[String]>([])
        let scratch = try Scratch(), account = UUID(), id = UUID(), op = UUID()
        let root = DropboxLocation(accountID: account).url
        let coordinator = CloudEditCoordinator()
        let initial = scenario.hasPrefix("zero") ? Data() : Data(UUID().uuidString.utf8)
        let latest = scenario.hasSuffix("Same") || scenario.hasPrefix("zero") ? initial : Data(UUID().uuidString.utf8)
        let uploads = Locked<[(String, String?, UUID, Data)]>([])
        let fetches = Locked<[String]>([])
        let retainedJournal = Locked<Data?>(nil)
        let enabled = Locked(false)
        let store = Locked<CloudJournal<DropboxOperation>?>(nil)
        let previous = CloudEditCoordinator.shared.restoresAtLaunch
        CloudEditCoordinator.shared.restoresAtLaunch = false
        defer {
            coordinator.restoresAtLaunch = false
            CloudEditCoordinator.shared.restoresAtLaunch = previous
            RemoteFS.use(nil, for: root)
        }
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let backend = try ProviderReleaseTests.savedDropbox(
            id: account, directory: scratch.url, editing: coordinator,
            expectedUpload: {
                guard enabled.value && !blocked && scenario != "late" else { return nil }
                return .init(
                    path: copying ? "/draft (2).txt" : "/draft.txt", revision: copying ? nil : "new",
                    bytes: latest, excluding: [op])
            },
            observeUpload: { uploads.append(($0, $1, $2, $3)) },
            metadata: { requested in
                try #require(enabled.value && requested == "id:pending")
                fetches.append(requested)
                let journal = try #require(store.value)
                var job = try #require(try journal.load(op))
                try #require(job.phase == phase)
                if scenario == "late" {
                    job.phase = "uncertain"
                    job.hasSession = true
                    job.offset = job.total
                    try journal.save(job)
                    let encoded = try Data(contentsOf: journal.folder.appendingPathComponent(op.uuidString + ".json"))
                    retainedJournal.change { $0 = encoded }
                }
                return DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "new")
            },
            listing: { parent in
                try #require(enabled.value && parent.isEmpty && copying)
                fetches.append("list")
                let journal = try #require(store.value)
                var job = try #require(try journal.load(op))
                try #require(job.phase == phase)
                if scenario == "late" {
                    job.phase = "uncertain"
                    job.hasSession = true
                    job.offset = job.total
                    try journal.save(job)
                    let encoded = try Data(contentsOf: journal.folder.appendingPathComponent(op.uuidString + ".json"))
                    retainedJournal.change { $0 = encoded }
                }
                return ["draft.txt", "draft (1).txt"].map { DropboxItem(id: "id:" + $0, name: $0, path: "/" + $0, rev: "new") }
            },
            prepare: { client in
                let folder = DropboxEditEngine(client: client).directory
                try #require(folder.standardizedFileURL.path.hasPrefix(scratch.url.standardizedFileURL.path + "/"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let local = folder.appendingPathComponent("draft.txt")
                let old = folder.appendingPathComponent(op.uuidString + ".upload")
                try initial.write(to: old)
                try latest.write(to: local)
                var record = DropboxEditStore.Session(
                    id: id, localURL: local,
                    file: DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "old"), sentHash: "old")
                record.uploadOperation = op
                record.state = .conflict
                try JSONEncoder().encode(record).write(to: folder.appendingPathComponent(id.uuidString + ".json"))
                var job = DropboxOperation(operationID: op, kind: "upload", path: "/draft.txt")
                job.phase = phase
                if phase == "conflict" { job.rejectionEvidence = "409:path:conflict:file" }
                if scenario == "wrongTarget" { job.path = "/different.txt" }
                job.localURL = old
                job.total = Int64(initial.count)
                if ["uncertain", "committing", "conflict"].contains(phase) {
                    job.offset = job.total
                    job.hasSession = scenario != "zeroInvalid"
                }
                job.hash = try DropboxContentHash.hash(old)
                job.revision = "old"
                job.fingerprint = try #require(JobJournal.Fingerprint(old))
                try client.journal.save(job)
                store.change { $0 = client.journal }
            }
        ) { effects.append($0) }
        let client = try #require(backend.store.client(for: account))
        let directory = DropboxEditEngine(client: client).directory
        let path = directory.appendingPathComponent(id.uuidString + ".json")
        let original = try Data(contentsOf: path)
        let originalJournal = client.journal.folder.appendingPathComponent(op.uuidString + ".json")
        let previousJournal = try Data(contentsOf: originalJournal)
        let retained = directory.appendingPathComponent(op.uuidString + ".upload")
        let generation = try #require(JobJournal.Fingerprint(retained))
        coordinator.restoresAtLaunch = true
        coordinator.restore(client)
        await coordinator.waitForRecovery()
        try #require(coordinator.entries.contains { $0.id == id && $0.mark == .conflict })
        try #require(effects.value.isEmpty && uploads.value.isEmpty && fetches.value.isEmpty)
        let before = effects.value
        if blocked { retainedJournal.change { $0 = previousJournal } }
        enabled.change { $0 = true }
        if action == "explicit" {
            let current = DropboxItem(id: "id:pending", name: "draft.txt", path: "/draft.txt", rev: "new")
            if blocked {
                await #expect(throws: (any Error).self) { try await client.edits.replace(id, expectedCurrent: current) }
            } else if scenario == "late" {
                var job = try #require(try client.journal.load(op))
                job.phase = "uncertain"
                job.hasSession = true
                job.offset = job.total
                try client.journal.save(job)
                let bytes = try Data(contentsOf: originalJournal)
                retainedJournal.change { $0 = bytes }
                await #expect(throws: (any Error).self) { try await client.edits.replace(id, expectedCurrent: current) }
            } else {
                _ = try await client.edits.replace(id, expectedCurrent: current)
            }
        } else if copying {
            coordinator.keepBoth(id)
        } else {
            coordinator.replaceWithMine(id)
        }
        await coordinator.waitForRecovery()
        let record = try #require(await client.edits.session(id))
        #expect(try Data(contentsOf: record.localURL) == latest)
        #expect(try Data(contentsOf: retained) == initial)
        #expect(JobJournal.Fingerprint(retained) == generation)
        #expect(fetches.value == (blocked || action == "explicit" ? [] : (copying ? ["list"] : ["id:pending"])))
        let lookup = blocked || action == "explicit" ? [] : [copying ? "list" : "metadata"]
        let transfer = latest.isEmpty ? ["start", "upload"] : ["start", "append", "upload"]
        let expected = blocked || scenario == "late" ? lookup : lookup + transfer
        #expect(effects.value == expected)
        if blocked { #expect(effects.value == before && fetches.value.isEmpty) }
        if blocked || scenario == "late" {
            #expect(uploads.value.isEmpty)
            #expect(record.state == .conflict && record.uploadOperation == op && record.file.rev == "old")
            #expect(try Data(contentsOf: path) == original)
            #expect(try Data(contentsOf: directory.appendingPathComponent(op.uuidString + ".upload")) == initial)
            let bytes = try #require(retainedJournal.value)
            #expect(try Data(contentsOf: client.journal.folder.appendingPathComponent(op.uuidString + ".json")) == bytes)
            let job = try #require(try client.journal.load(op))
            #expect(job.phase == (blocked ? phase : "uncertain") && job.operationID == op && job.revision == "old")
            #expect(coordinator.entries.contains { $0.id == id && $0.mark == .conflict })
        } else {
            try #require(uploads.value.count == 1)
            let (destination, revision, request, sent) = uploads.value[0]
            #expect(request != op && sent == latest)
            #expect(try Data(contentsOf: originalJournal) == previousJournal)
            if copying {
                #expect(destination == "/draft (2).txt" && revision == nil)
            } else {
                #expect(destination == "/draft.txt" && revision == "new")
            }
            #expect(record.state == .saved && record.uploadOperation == nil)
        }
    }
}
#endif

#if M10_CONNECTED
extension DropboxRestartAcceptanceTests {
    // Freeze the pre-intent format independently of the current production encoders.
    private struct LegacyEdit: Encodable {
        let id: UUID
        let localURL: URL
        let file: DropboxItem
        let state = CloudEditState.conflict
        let sentHash: String
        let uploadOperation: UUID
    }
    private struct LegacyUpload: Encodable {
        let version = 1, kind = "upload", phase = "conflict", hasSession = true
        let path = "/draft.txt", revision = "old"
        let operationID: UUID
        let localURL: URL
        let total: Int64, offset: Int64
        let hash: String
        let fingerprint: JobJournal.Fingerprint
    }
    private func legacyConflict(directory: URL, account: UUID, edit: UUID, operation: UUID, snapshot: Data, seed: Bool) async throws {
        let coordinator = CloudEditCoordinator()
        let root = DropboxLocation(accountID: account).url
        defer { coordinator.restoresAtLaunch = false; RemoteFS.use(nil, for: root) }
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let calls = Locked<[String]>([])
        let latest = snapshot + Data("-newer".utf8)
        let sidecar = directory.appendingPathComponent("legacy-evidence")
        let backend = try ProviderReleaseTests.savedDropbox(
            id: account, directory: directory, editing: coordinator, existingRegistration: true,
            observeUpload: { _, _, _, _ in calls.append("upload") },
            prepare: { client in
                guard seed else { return }
                let folder = DropboxEditEngine(client: client).directory
                for url in [folder, client.journal.folder] {
                    try #require(url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"))
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                }
                let draft = folder.appendingPathComponent("draft.txt")
                let old = folder.appendingPathComponent(operation.uuidString + ".upload")
                try latest.write(to: draft)
                try snapshot.write(to: old)
                let file = DropboxItem(id: "id:original", name: "draft.txt", path: "/draft.txt", rev: "old")
                let session = LegacyEdit(
                    id: edit, localURL: draft, file: file,
                    sentHash: DropboxContentHash.hash(Data("original".utf8)), uploadOperation: operation)
                let total = Int64(snapshot.count)
                let job = LegacyUpload(
                    operationID: operation, localURL: old, total: total, offset: total,
                    hash: DropboxContentHash.hash(snapshot), fingerprint: try #require(JobJournal.Fingerprint(old)))
                let encoder = JSONEncoder()
                let bytes = [try encoder.encode(session), try encoder.encode(job)]
                try bytes[0].write(to: folder.appendingPathComponent(edit.uuidString + ".json"))
                try bytes[1].write(to: client.journal.folder.appendingPathComponent(operation.uuidString + ".json"))
                try encoder.encode(bytes).write(to: sidecar, options: .withoutOverwriting)
            }
        ) { calls.append($0) }
        let client = try #require(backend.store.client(for: account))
        let folder = DropboxEditEngine(client: client).directory
        let old = folder.appendingPathComponent(operation.uuidString + ".upload")
        let expected = try JSONDecoder().decode([Data].self, from: Data(contentsOf: sidecar))
        func verify() async throws {
            let session = try #require(await client.edits.session(edit))
            #expect(session.state == .conflict && session.uploadOperation == operation && session.uploadIntent == nil)
            #expect(session.file.rev == "old" && session.file.id == "id:original")
            #expect(try Data(contentsOf: folder.appendingPathComponent(edit.uuidString + ".json")) == expected[0])
            #expect(try Data(contentsOf: client.journal.folder.appendingPathComponent(operation.uuidString + ".json")) == expected[1])
            #expect(try Data(contentsOf: session.localURL) == latest)
            #expect(try Data(contentsOf: old) == snapshot)
            #expect(calls.value.isEmpty)
        }
        try await verify()
        if seed { return }
        coordinator.restoresAtLaunch = true
        coordinator.restore(client)
        await coordinator.waitForRecovery()
        try #require(coordinator.entries.contains { $0.id == edit && $0.mark == .conflict })
        try await verify()
        for action in [
            { coordinator.retryUnsent() }, { coordinator.save(edit) },
            { coordinator.replaceWithMine(edit) }, { coordinator.keepBoth(edit) },
        ] {
            action()
            await coordinator.waitForRecovery()
            try await verify()
            #expect(coordinator.entries.contains { $0.id == edit && $0.mark == .conflict })
        }
        await #expect(throws: (any Error).self) { try await client.edits.save(edit) }
        try await verify()
        await #expect(throws: (any Error).self) { try await client.edits.replaceSession(edit) }
        try await verify()
        let current = DropboxItem(id: "id:original", name: "draft.txt", path: "/draft.txt", rev: "new")
        await #expect(throws: (any Error).self) { try await client.edits.replace(edit, expectedCurrent: current) }
        try await verify()
        await #expect(throws: (any Error).self) { try await client.edits.saveAsCopy(edit, to: "/separate.txt") }
        try await verify()
        await #expect(throws: (any Error).self) {
            _ = try await client.upload(old, to: "/draft.txt", expectedRevision: "old", operationID: operation)
        }
        try await verify()
    }

    private func interruptedCopy(directory: URL, account: UUID, edit: UUID, marker: Data, phase: String, seed: Bool) async throws {
        let coordinator = CloudEditCoordinator()
        let root = DropboxLocation(accountID: account).url
        let target = "/draft (2).txt"
        let completed = phase.hasPrefix("done")
        let transport = phase.hasPrefix("finish")
        let rejected = phase == "finishConflict"
        let failures = Locked<[Int]>([])
        let misplacedEvidence = phase.hasSuffix("Evidence")
        let recordedPhase: String
        if misplacedEvidence {
            recordedPhase = String(phase.dropLast("Evidence".count))
        } else if phase.hasPrefix("legacy") {
            recordedPhase = "conflict"
        } else if transport {
            recordedPhase = rejected ? "conflict" : "uncertain"
        } else if phase.hasSuffix("Result") {
            recordedPhase = String(phase.dropLast("Result".count))
        } else {
            recordedPhase = completed ? "done" : phase
        }
        let messages = Locked<[String]>([])
        coordinator.post = { message, _ in messages.append(message) }
        let publications = Locked(0)
        let observer = NotificationCenter.default.addObserver(
            forName: FileOperationsController.foldersChanged,
            object: nil, queue: nil
        ) { note in
            guard let keys = note.userInfo?["remote"] as? Set<String>,
                keys.contains(FileOperationsController.remoteKey(root))
            else { return }
            publications.change { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let effects = Locked<[(String, String?, UUID, Data)]>([])
        let attempts = Locked<[String]>([])
        func verifyNoReplay() {
            #expect(attempts.value.isEmpty && effects.value.isEmpty)
        }
        let intercepted = Locked<[UUID]>([])
        let permitted = Locked<ConnectedUploadIntent?>(nil)
        let snapshotURL = directory.appendingPathComponent("intercepted-snapshot")
        let unrelated = directory.appendingPathComponent("unrelated.upload")
        let substituted = phase == "doneUploadURL" || phase == "doneLinkedURL"
        let blocked = !["done", "doneZero", "prepared", "doneEdited"].contains(phase)
        let origin = directory.appendingPathComponent("intercepted-operation")
        let removals = Locked<[UUID]>([])
        var expectedSessions = [UUID: String]()
        if blocked && !seed {
            let held = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: origin))
            let other = try #require(ProcessInfo.processInfo.environment["M10_OTHER_UPLOAD"].flatMap(UUID.init(uuidString:)))
            try #require(held != other)
            expectedSessions[held] = UUID().uuidString
            expectedSessions[other] = UUID().uuidString
        }
        // Prime the actual memory-only credential store before opening the client.
        let sessionMarkers = Locked(expectedSessions)
        defer { coordinator.restoresAtLaunch = false; RemoteFS.use(nil, for: root) }
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let backend = try ProviderReleaseTests.savedDropbox(
            id: account, directory: directory, editing: coordinator, existingRegistration: true,
            sessionMarkers: sessionMarkers, expectedUpload: { permitted.value },
            observeUpload: { effects.append(($0, $1, $2, $3)) },
            removeSession: { removals.append($0) },
            finishFailure: seed && transport
                ? {
                    let status = phase == "finish500" ? 500 : 409
                    let conflict =
                        #"{"error_summary":"path/conflict/file/...","error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#
                    let unrelated = #"{"error_summary":"path/conflict/file/...","error":{".tag":"other"}}"#
                    let summaryOnly = #"{"error_summary":"path/conflict/file/..."}"#
                    failures.append(status)
                    var reply = conflict
                    switch phase {
                    case "finishOther": reply = unrelated
                    case "finishSummary": reply = summaryOnly
                    case "finishNested": reply = conflict.replacingOccurrences(of: #""path":{".tag":"conflict""#, with: #""path":{".tag":"other""#)
                    case "finishUnknown": reply = conflict.replacingOccurrences(of: #"".tag":"file""#, with: #"".tag":"future_conflict""#)
                    case "finishSubtype": reply = conflict.replacingOccurrences(of: #""conflict":{".tag":"file"}"#, with: #""conflict":{}"#)
                    case "finishMissing": reply = conflict.replacingOccurrences(of: #","conflict":{".tag":"file"}"#, with: "")
                    default: break
                    }
                    return (status, Data(reply.utf8))
                } : nil,
            interruptUpload: seed
                ? { client, operation in
                    var job = try #require(try client.journal.load(operation))
                    try #require(job.phase == "prepared" && job.path == target && job.revision == nil)
                    intercepted.append(operation)
                    let snapshot = try #require(job.localURL)
                    try #require(snapshot.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"))
                    try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .withoutOverwriting)
                    if transport {
                        try #require(try Data(contentsOf: snapshot) == marker)
                        permitted.change { $0 = .init(path: target, revision: nil, bytes: marker, operation: operation) }
                        return
                    }
                    if phase != "prepared" {
                        job.phase = recordedPhase
                        if phase == "conflictResult" || misplacedEvidence { job.rejectionEvidence = "409:path:conflict:file" }
                        if phase == "legacyBad" { job.rejectionEvidence = "500:path:conflict:file" }
                        if recordedPhase != "prepared" {
                            job.hasSession = true
                            job.offset = job.total
                        }
                        if recordedPhase == "appending" {
                            job.offset = 0
                            job.proposedOffset = job.total
                        }
                        if (completed && phase != "doneMissing") || phase.hasSuffix("Result") {
                            var result = DropboxItem(
                                id: "id:completed", name: "draft (2).txt", path: target,
                                rev: "new", size: Int64(marker.count), contentHash: DropboxContentHash.hash(marker))
                            switch phase {
                            case "doneKind": job.kind = "download"
                            case "doneTarget": job.path = "/other.txt"
                            case "doneOtherDestination":
                                job.path = "/other.txt"
                                result.name = "other.txt"
                                result.pathLower = job.path
                                result.pathDisplay = job.path
                            case "doneExpectedRevision": job.revision = "old"
                            case "doneInflated", "doneShort":
                                job.total += phase == "doneInflated" ? 1 : -1
                                job.offset = job.total
                                result.size = job.total
                            case "doneUnrelatedHash":
                                job.hash = DropboxContentHash.hash(Data(marker.map { $0 ^ 1 }))
                                result.contentHash = job.hash
                            case "doneMissingHash": result.contentHash = nil
                            case "doneMissingSize": result.size = nil
                            case "doneMissingLower": result.pathLower = nil
                            case "doneMissingDisplay": result.pathDisplay = nil
                            case "doneMissingUploadHash": job.hash = nil
                            case "doneUploadURL", "doneLinkedURL":
                                if phase == "doneLinkedURL" {
                                    try FileManager.default.linkItem(at: snapshot, to: unrelated)
                                    try #require(JobJournal.Fingerprint(unrelated) == job.fingerprint)
                                } else {
                                    try FileManager.default.copyItem(at: snapshot, to: unrelated)
                                }
                                job.localURL = unrelated
                            case "doneMissingUploadURL": job.localURL = nil
                            case "doneMissingFingerprint": job.fingerprint = nil
                            case "doneUploadHash": job.hash = DropboxContentHash.hash(Data(marker.map { $0 ^ 1 }))
                            case "doneFingerprint": job.fingerprint?.inode ^= 1
                            case "donePath": result.pathLower = "/other.txt"; result.pathDisplay = "/other.txt"
                            case "doneLower": result.pathLower = "/other.txt"
                            case "doneDisplay": result.pathDisplay = "/other.txt"
                            case "doneName": result.name = "other.txt"
                            case "doneHash": result.contentHash = DropboxContentHash.hash(Data(marker.map { $0 ^ 1 }))
                            case "doneSize": result.size = job.total + 1
                            case "doneRevision": result.rev = nil
                            case "doneEmptyRevision": result.rev = ""
                            case "doneFolder": result.tag = "folder"
                            case "doneDeleted": result.tag = "deleted"
                            case "doneOriginal": result.id = "id:original"
                            case "doneIdentity": result.id = ""
                            case "doneOffset": job.offset -= 1
                            case "doneProposal": job.proposedOffset = job.total
                            case "doneSession", "doneZeroSession": job.hasSession = false
                            default: break
                            }
                            job.result = result
                        }
                        try client.journal.save(job)
                        if phase == "doneOperation" {
                            let url = client.journal.folder.appendingPathComponent(operation.uuidString + ".json")
                            job.operationID = UUID()
                            try JSONEncoder().encode(job).write(to: url, options: .atomic)
                        }
                        if phase == "doneUntagged" {
                            let url = client.journal.folder.appendingPathComponent(operation.uuidString + ".json")
                            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                            var item = try #require(object["result"] as? [String: Any])
                            let removed = item.removeValue(forKey: ".tag") as? String
                            try #require(removed == "file")
                            object["result"] = item
                            try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
                        }
                    }
                    throw URLError(.notConnectedToInternet)
                } : nil,
            prepare: { client in
                guard seed else { return }
                let folder = DropboxEditEngine(client: client).directory
                try #require(folder.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let local = folder.appendingPathComponent("draft.txt")
                try marker.write(to: local)
                var session = DropboxEditStore.Session(
                    id: edit, localURL: local,
                    file: DropboxItem(id: "id:original", name: "draft.txt", path: "/draft.txt", rev: "old"), sentHash: "old")
                session.state = .conflict
                try JSONEncoder().encode(session).write(to: folder.appendingPathComponent(edit.uuidString + ".json"))
            }
        ) { attempts.append($0) }
        let client = try #require(backend.store.client(for: account))
        if seed {
            await #expect(throws: (any Error).self) { try await client.edits.saveAsCopy(edit, to: target) }
        }
        let folder = DropboxEditEngine(client: client).directory
        let record = folder.appendingPathComponent(edit.uuidString + ".json")
        let evidence = try Data(contentsOf: record)
        let session = try JSONDecoder().decode(DropboxEditStore.Session.self, from: evidence)
        let latest = Data(marker.map { $0 ^ 1 })
        let sidecar = directory.appendingPathComponent("interrupted-copy")
        let finalLaunch = ProcessInfo.processInfo.environment["M10_STAGE"] == "explicit"
        if phase == "doneEdited" && !seed {
            let previous = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: sidecar))
            #expect(try Data(contentsOf: session.localURL) == latest)
            coordinator.restoresAtLaunch = true
            coordinator.restore(client)
            await coordinator.waitForRecovery()
            verifyNoReplay()
            coordinator.retryUnsent()
            await coordinator.waitForRecovery()
            verifyNoReplay()
            #expect(effects.value.isEmpty && attempts.value.isEmpty)
            let pending = try #require(await client.edits.session(edit))
            let persisted = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: record))
            for draft in [pending, persisted] {
                guard case .unsent = draft.state else { Issue.record("Newer copy edit lost pending state"); return }
                #expect(draft.uploadOperation == nil && draft.uploadIntent == nil)
                #expect(draft.file.pathDisplay == target && draft.file.id == "id:completed" && draft.file.rev == "new")
                #expect(draft.sentHash == DropboxContentHash.hash(marker))
                #expect(draft.localURL == session.localURL)
                #expect(try Data(contentsOf: draft.localURL) == latest)
            }
            if finalLaunch {
                permitted.change { $0 = .init(path: target, revision: "new", bytes: latest, excluding: [previous]) }
            }
            #if M10_INTERFACE
            try await checkRestoredActivity(coordinator, edit: edit, account: account, recovery: .completedCopyChanged, send: finalLaunch) {
                attempts.value
            }
            #endif
            if finalLaunch {
                #if !M10_INTERFACE
                coordinator.save(edit)
                #endif
                await coordinator.waitForRecovery()
                try #require(attempts.value == ["metadata", "start", "append", "upload"])
                try #require(effects.value.count == 1)
                let (destination, revision, request, sent) = effects.value[0]
                #expect(destination == target && revision == "new" && request != previous && sent == latest)
                let saved = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: record))
                #expect(saved.state == .saved && saved.uploadOperation == nil && saved.uploadIntent == nil)
                #expect(saved.sentHash == DropboxContentHash.hash(latest))
                #expect(saved.file.id == "id:completed" && saved.file.pathDisplay == target)
                #expect(try Data(contentsOf: saved.localURL) == latest)
            } else {
                verifyNoReplay()
            }
            return
        }
        let operation = try #require(session.uploadOperation)
        if seed {
            try #require(intercepted.value == [operation])
            try JSONEncoder().encode(intercepted.value[0]).write(to: origin, options: .withoutOverwriting)
        }
        let interceptedID = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: origin))
        try #require(operation == interceptedID)
        let intent = try #require(session.uploadIntent)
        #expect(intent.destination == target && intent.expectedRevision == nil)
        #expect(session.file.id == "id:original" && session.file.rev == "old")
        let job = client.journal.folder.appendingPathComponent(operation.uuidString + ".json")
        let prior = try Data(contentsOf: job)
        let raw = try #require(JSONSerialization.jsonObject(with: prior) as? [String: Any])
        let otherTarget = phase == "doneTarget" || phase == "doneOtherDestination"
        #expect(raw["path"] as? String == (otherTarget ? "/other.txt" : target))
        #expect(raw["revision"] as? String == (phase == "doneExpectedRevision" ? "old" : nil))
        #expect(raw["kind"] as? String == (phase == "doneKind" ? "download" : "upload"))
        if phase == "doneOperation" {
            let encoded = try #require(raw["operationID"] as? String)
            #expect(UUID(uuidString: encoded) != operation)
        }
        if phase == "doneInflated" || phase == "doneShort" {
            let stored = try JSONDecoder().decode(DropboxOperation.self, from: prior)
            #expect(stored.total == stored.offset && stored.total == stored.result?.size)
            #expect(stored.total != Int64(marker.count) && stored.fingerprint?.size == Int64(marker.count))
        }
        #expect(raw["phase"] as? String == recordedPhase)
        let old = try JSONDecoder().decode(URL.self, from: Data(contentsOf: snapshotURL))
        if phase == "doneMissingUploadURL" {
            #expect(raw["localURL"] == nil)
        } else {
            #expect((raw["localURL"] as? String).flatMap { URL(string: $0) } == (substituted ? unrelated : old))
            if substituted {
                let stored = try JSONDecoder().decode(DropboxOperation.self, from: prior)
                #expect(unrelated != old && stored.fingerprint == JobJournal.Fingerprint(old))
                #expect(stored.hash == DropboxContentHash.hash(marker))
                #expect(try Data(contentsOf: unrelated) == marker)
            }
        }
        let missingFields = [
            "doneMissingHash": "content_hash", "doneMissingSize": "size",
            "doneMissingLower": "path_lower", "doneMissingDisplay": "path_display",
        ]
        if let key = missingFields[phase] {
            let item = try #require(raw["result"] as? [String: Any])
            #expect(item[key] == nil)
        }
        try #require(old.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"))
        if rejected || phase == "conflictResult" || misplacedEvidence {
            #expect(raw["rejectionEvidence"] as? String == "409:path:conflict:file")
        } else if phase == "legacyBad" {
            #expect(raw["rejectionEvidence"] as? String == "500:path:conflict:file")
        } else {
            #expect(raw["rejectionEvidence"] == nil)
        }
        if recordedPhase == "prepared" {
            let stored = try JSONDecoder().decode(DropboxOperation.self, from: prior)
            #expect(!stored.hasSession && stored.offset == 0 && stored.proposedOffset == nil)
            if phase == "preparedResult" {
                let item = try #require(stored.result)
                #expect(item.id == "id:completed" && item.tag == "file" && item.rev == "new")
                #expect(item.pathDisplay == target && item.contentHash == DropboxContentHash.hash(marker))
                #expect(item.size == Int64(marker.count))
            } else {
                #expect(stored.result == nil)
            }
        }
        if phase.hasSuffix("Result") {
            let stored = try JSONDecoder().decode(DropboxOperation.self, from: prior)
            #expect(stored.result?.id == "id:completed")
            if recordedPhase == "appending" {
                #expect(stored.hasSession && stored.offset == 0 && stored.proposedOffset == stored.total)
            } else if recordedPhase != "prepared" {
                #expect(stored.hasSession && stored.offset == stored.total && stored.proposedOffset == nil)
            }
        }
        if phase == "doneProposal" {
            let stored = try JSONDecoder().decode(DropboxOperation.self, from: prior)
            #expect(stored.proposedOffset == stored.total && stored.offset == stored.total)
            #expect(stored.phase == "done" && stored.hasSession && stored.result?.id == "id:completed")
        }
        if phase == "doneUntagged" {
            let item = try #require(raw["result"] as? [String: Any])
            #expect(item[".tag"] == nil)
            let response = try JSONSerialization.data(withJSONObject: item)
            let decoded = try JSONDecoder().decode(DropboxItem.self, from: response)
            #expect(decoded.tag == "file" && decoded.id == "id:completed" && decoded.rev == "new")
        }
        if phase == "doneIdentity" {
            let result = try #require(raw["result"] as? [String: Any])
            #expect(result["id"] as? String == "")
            #expect(throws: (any Error).self) { _ = try client.journal.load(operation) }
        }
        #expect(try Data(contentsOf: old) == marker)
        #expect(try Data(contentsOf: session.localURL) == marker)
        func evidenceFiles() throws -> [String: Data] {
            var files = [String: Data]()
            for url in [record, job, old, session.localURL] + (substituted ? [unrelated] : []) {
                try #require(url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"))
                files[url.path] = try Data(contentsOf: url)
            }
            return files
        }
        let seeded = blocked && !seed ? try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: sidecar)) : [:]
        func verifyBlocked() async throws {
            guard blocked else { return }
            try #require(expectedSessions.count == 2 && expectedSessions[operation] != nil)
            #expect(removals.value.isEmpty && sessionMarkers.value == expectedSessions)
            for (id, value) in expectedSessions {
                #expect(try await client.tokens.secret(id) == value)
            }
            #expect(effects.value.isEmpty && attempts.value.isEmpty)
            #expect(try evidenceFiles() == seeded)
            #expect(publications.value == 0)
            #expect(!messages.value.contains { $0.hasPrefix("Saved ") || $0.hasPrefix("Kept both versions of ") })
            if coordinator.restoresAtLaunch {
                let pending = try #require(coordinator.entries.first { $0.id == edit })
                #expect(pending.lastSaved == nil && pending.localURL == session.localURL)
                #expect(pending.fileID == session.file.id && pending.account == account && pending.revision == session.file.rev)
                switch pending.mark {
                case .conflict, .unsent: break
                default: Issue.record("Rejected edit must remain pending")
                }
            }
        }
        if seed {
            #expect(intercepted.value == [operation])
            if transport {
                #expect(attempts.value == ["start", "append", "upload"])
                #expect(failures.value == [phase == "finish500" ? 500 : 409])
                try #require(effects.value.count == 1)
                let (destination, revision, request, sent) = effects.value[0]
                #expect(destination == target && revision == nil && request == operation && sent == marker)
            } else {
                #expect(effects.value.isEmpty && attempts.value.isEmpty)
            }
            if blocked {
                try JSONEncoder().encode(evidenceFiles()).write(to: sidecar, options: .withoutOverwriting)
            }
            if phase == "doneEdited" {
                try #require(session.localURL.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"))
                try JSONEncoder().encode(operation).write(to: sidecar)
                try latest.write(to: session.localURL, options: .atomic)
                #expect(try Data(contentsOf: job) == prior)
                #expect(try Data(contentsOf: record) == evidence)
            }
            return
        }
        try await verifyBlocked()
        if blocked {
            await #expect(throws: (any Error).self) {
                _ = try await client.upload(old, to: target, operationID: operation)
            }
            try await verifyBlocked()
            if substituted {
                await #expect(throws: (any Error).self) {
                    _ = try await client.upload(unrelated, to: target, operationID: operation)
                }
                try await verifyBlocked()
            }
        } else if completed {
            let result = try await client.upload(old, to: target, operationID: operation)
            #expect(result.id == "id:completed" && result.rev == "new")
            #expect(effects.value.isEmpty && attempts.value.isEmpty)
            #expect(try Data(contentsOf: job) == prior)
        }
        try await verifyBlocked()
        if phase == "prepared" {
            permitted.change { $0 = .init(path: target, revision: nil, bytes: marker, operation: interceptedID) }
        }
        coordinator.restoresAtLaunch = true
        coordinator.restore(client)
        await coordinator.waitForRecovery()
        if completed { verifyNoReplay() }
        try await verifyBlocked()
        coordinator.retryUnsent()
        await coordinator.waitForRecovery()
        if completed { verifyNoReplay() }
        try await verifyBlocked()
        if rejected {
            permitted.change { $0 = .init(path: "/separate.txt", revision: nil, bytes: marker, excluding: [interceptedID]) }
            _ = try await client.edits.saveAsCopy(edit, to: "/separate.txt")
            try #require(attempts.value == ["start", "append", "upload"])
            try #require(effects.value.count == 1)
            let (destination, revision, request, sent) = effects.value[0]
            #expect(destination == "/separate.txt" && revision == nil && request != interceptedID && sent == marker)
            let saved = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: record))
            #expect(saved.state == .saved && saved.file.pathDisplay == destination)
            #expect(saved.uploadOperation == nil && saved.uploadIntent == nil)
            #expect(try Data(contentsOf: job) == prior)
            #expect(try Data(contentsOf: old) == marker)
            return
        }
        if phase == "done" || phase == "doneZero" {
            verifyNoReplay()
            let saved = try #require(await client.edits.session(edit))
            #expect(saved.state == .saved && saved.file.pathDisplay == target && saved.uploadOperation == nil)
            #expect(saved.file.id == "id:completed" && saved.file.rev == "new" && saved.uploadIntent == nil)
            #expect(saved.file.size == Int64(marker.count) && saved.file.contentHash == DropboxContentHash.hash(marker))
            #expect(try Data(contentsOf: saved.localURL) == marker)
            let final = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: record))
            #expect(final.state == .saved && final.file.id == saved.file.id && final.file.rev == saved.file.rev)
        } else if phase == "prepared" {
            // Positive control: this nonempty prepared copy must cross all three transport boundaries.
            #expect(attempts.value == ["start", "append", "upload"])
            try #require(effects.value.count == 1)
            let (destination, revision, request, sent) = effects.value[0]
            #expect(destination == target && revision == nil && request == interceptedID && sent == marker)
            let saved = try #require(await client.edits.session(edit))
            #expect(saved.state == .saved && saved.file.pathDisplay == target && saved.uploadOperation == nil)
            #expect(saved.file.id != "id:original" && saved.uploadIntent == nil)
        }
        if !blocked {
            let saved = try #require(await client.edits.session(edit))
            let persisted = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: record))
            for result in [saved, persisted] {
                #expect(result.state == .saved && result.uploadOperation == nil && result.uploadIntent == nil)
                #expect(result.sentHash == DropboxContentHash.hash(marker))
                #expect(result.file.tag == "file")
                #expect(result.file.id == saved.file.id && result.file.rev == saved.file.rev)
                #expect(result.file.pathDisplay == target && result.file.name == "draft (2).txt")
                #expect(result.localURL == session.localURL)
                #expect(try Data(contentsOf: result.localURL) == marker)
            }
        } else {
            #expect(attempts.value.isEmpty)
            coordinator.save(edit)
            await coordinator.waitForRecovery()
            try await verifyBlocked()
            coordinator.keepBoth(edit)
            await coordinator.waitForRecovery()
            try await verifyBlocked()
            if !rejected {
                coordinator.replaceWithMine(edit)
                await coordinator.waitForRecovery()
                try await verifyBlocked()
            }
            await #expect(throws: (any Error).self) { try await client.edits.save(edit) }
            try await verifyBlocked()
            await #expect(throws: (any Error).self) { try await client.edits.replaceSession(edit) }
            try await verifyBlocked()
            let current = DropboxItem(id: "id:original", name: "draft.txt", path: "/draft.txt", rev: "new")
            await #expect(throws: (any Error).self) { try await client.edits.replace(edit, expectedCurrent: current) }
            try await verifyBlocked()
            await #expect(throws: (any Error).self) { try await client.edits.saveAsCopy(edit, to: "/separate.txt") }
            try await verifyBlocked()
            #expect(try Data(contentsOf: record) == evidence)
            #expect(try Data(contentsOf: job) == prior)
            #expect(try Data(contentsOf: old) == marker)
            #expect(try Data(contentsOf: session.localURL) == marker)
        }
    }
}
#endif

#if M10_INTERFACE
extension ConnectSheetAcceptanceTests {
    @Test(arguments: [CloudProvider.googleDrive, .dropbox])
    func actualAccountOutageRefreshesOnlyItsOwnPane(_ provider: CloudProvider) async throws {
        _ = NSApplication.shared
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let scratch = try Scratch(), first = UUID(), second = UUID()
        let calls = Locked<[UUID]>([]), down = Locked(false), returning = Locked(false)
        let updated = UUID().uuidString
        let expectedFolder = Locked("test")
        let backend = try ConnectedInterfaceTests.productionPair(provider: provider, ids: [first, second], scratch: scratch.url) { id, request in
            try #require(id == first || id == second)
            let folder = id == first ? expectedFolder.value : "test"
            let namespace = provider == .dropbox ? (id == first ? "9001" : "9002") : nil
            try #require(ConnectedCloudRequest.lists(request, provider: provider, account: id, folder: folder, expectedNamespace: namespace))
            let otherAccount = id == first ? second : first
            if let namespace {
                var missing = request
                missing.setValue(nil, forHTTPHeaderField: "Dropbox-API-Path-Root")
                #expect(!ConnectedCloudRequest.lists(missing, provider: provider, account: id, folder: folder, expectedNamespace: namespace))
                #expect(
                    !ConnectedCloudRequest.lists(
                        request, provider: provider, account: id, folder: folder, expectedNamespace: id == first ? "9002" : "9001"))
                #expect(!ConnectedCloudRequest.lists(request, provider: provider, account: id, folder: folder))
            }
            let swapped = "Bearer " + ConnectedCloudRequest.fixtureMarker(provider, otherAccount)
            for incorrect in [nil, swapped, swapped + ", " + (request.value(forHTTPHeaderField: "Authorization") ?? "")] as [String?] {
                var invalid = request
                invalid.setValue(incorrect, forHTTPHeaderField: "Authorization")
                #expect(!ConnectedCloudRequest.lists(invalid, provider: provider, account: id, folder: folder, expectedNamespace: namespace))
            }
            let scopes =
                provider == .dropbox
                ? ["Dropbox-API-Path-Root", "Dropbox-API-Select-User", "Dropbox-API-Select-Admin"] : ["X-Goog-Drive-Resource-Keys"]
            for field in scopes {
                var scoped = request
                scoped.setValue(
                    field == "Dropbox-API-Path-Root" ? #"{".tag":"namespace_id","namespace_id":"12345"}"# : "other", forHTTPHeaderField: field)
                #expect(!ConnectedCloudRequest.lists(scoped, provider: provider, account: id, folder: folder, expectedNamespace: namespace))
            }
            #expect(
                !ConnectedCloudRequest.lists(
                    request, provider: provider, account: id, folder: folder == "test" ? "uncached" : "test", expectedNamespace: namespace))
            calls.append(id)
            if id == first && down.value { throw URLError(.notConnectedToInternet) }
            if id == first && returning.value { return calls.value.count == 1 ? "probe" : updated }
            return id.uuidString
        }
        try #require(provider == .googleDrive ? backend is DriveCloudBackend : backend is DropboxCloudBackend)
        let old = CloudAccounts.shared.backend
        CloudAccounts.shared.backend = backend
        func root(_ id: UUID) -> URL {
            provider == .googleDrive
                ? DriveLocation(accountID: id, collection: .folder("test")).url
                : DropboxLocation(accountID: id, itemID: "id:test").url
        }
        let a = root(first), b = root(second)
        defer {
            CloudAccounts.shared.backend = old
            RemoteFS.use(nil, for: a)
            RemoteFS.use(nil, for: b)
        }
        let idA = try #require(backend.accountID(for: a)), idB = try #require(backend.accountID(for: b))
        try #require(idA != idB)
        let left = try #require(RemoteFS.provider(for: a) as? any CloudFileProvider)
        let right = try #require(RemoteFS.provider(for: b) as? any CloudFileProvider)
        try #require(provider == .googleDrive ? left is DriveProvider && right is DriveProvider : left is DropboxProvider && right is DropboxProvider)
        let paneA = ViewContainer(url: a, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        let paneB = ViewContainer(url: b, loadsWhenShown: true, workspaceNotifications: NotificationCenter())
        paneA.reload()
        paneB.reload()
        try #require(await poll { paneA.model.items.map(\.name) == [first.uuidString] && paneB.model.items.map(\.name) == [second.uuidString] })
        await drainEvents()
        let selected = try #require(paneA.model.items.first?.url)
        paneA.model.selection = [selected]
        down.change { $0 = true }
        calls.change { $0.removeAll() }
        for _ in 0..<2 {
            let count = calls.value.count
            paneA.reload()
            try #require(await poll(timeout: 8) { calls.value.count > count && !paneA.model.isLoading && !paneA.model.isRefreshing })
            #expect(calls.value.allSatisfy { $0 == first })
            #expect(paneA.model.rows.map { $0.item.name } == [first.uuidString])
            #expect(paneA.model.selection == [selected])
        }
        try #require(await poll(timeout: 8) { CloudAccounts.shared.account(idA)?.status == .offline && paneA.offlineNotice == idA })
        #expect(CloudAccounts.shared.account(idB)?.status == .ok && paneB.offlineNotice == nil)
        #expect(!paneA.messageBar.isHidden && paneA.model.items.map(\.name) == [first.uuidString])
        #expect(paneA.messageBar.text.hasPrefix("You’re offline. Showing "))
        #expect(left.cachedListing(a)?.map(\.name) == [first.uuidString])
        #expect(right.cachedListing(b)?.map(\.name) == [second.uuidString])
        down.change { $0 = false }
        calls.change { $0.removeAll() }
        returning.change { $0 = true }
        let probe = try await left.refresh(a)
        #expect(probe.map(\.name) == ["probe"])
        try #require(await poll(timeout: 8) { CloudAccounts.shared.account(idA)?.status == .ok && paneA.model.items.map(\.name) == [updated] })
        NotificationCenter.default.post(name: CloudAccounts.changed, object: nil)
        await drainEvents()
        #expect(paneA.offlineNotice == nil && paneB.offlineNotice == nil)
        #expect(paneB.model.items.map(\.name) == [second.uuidString])
        #expect(paneA.model.rows.map { $0.item.name } == [updated])
        #expect(calls.value == [first, first])
        #expect(CloudAccounts.shared.account(idB)?.status == .ok)
        #expect(paneA.messageBar.isHidden && paneA.model.selection.isEmpty)
        let missing =
            provider == .googleDrive
            ? DriveLocation(accountID: first, collection: .folder("uncached")).url
            : DropboxLocation(accountID: first, itemID: "id:uncached").url
        try #require(left.cachedListing(missing) == nil)
        paneA.model.selection = [try #require(paneA.model.items.first?.url)]
        down.change { $0 = true }
        calls.change { $0.removeAll() }
        expectedFolder.change { $0 = "uncached" }
        paneA.setURL(missing)
        try #require(await poll { !calls.value.isEmpty && !paneA.model.isLoading && !paneA.model.isRefreshing })
        let before = calls.value.count
        paneA.reload()
        try #require(
            await poll(timeout: 8) { calls.value.count > before && !paneA.model.isLoading && !paneA.model.isRefreshing && paneA.offlineNotice == idA }
        )
        #expect(paneA.model.location == missing && paneA.model.items.isEmpty && paneA.model.rows.isEmpty && paneA.model.selection.isEmpty)
        #expect(!paneA.messageBar.isHidden && paneA.messageBar.text == "You’re offline. This folder opens when you’re back online.")
        #expect(paneB.offlineNotice == nil && paneB.model.items.map(\.name) == [second.uuidString])
        #expect(calls.value.allSatisfy { $0 == first })
    }
}
#endif

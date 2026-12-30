#if M10_OUTAGES
import Foundation
import CryptoKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing
@testable import PorpoiseServices

struct ConnectedOutageTests {
    static func androidAdapter(serial: String, execute: @escaping ADBProvider.Execute) -> ADBProvider {
        ADBProvider(serial: serial, execute: execute)
    }

    static func androidDevices(execute: @escaping ADBProvider.Execute) -> [(serial: String, model: String)] {
        ADBProvider.devices(execute: execute)
    }

    static func adapter(
        root: URL, scratch: URL, extract: @escaping (URL, URL) throws -> Void,
        effect: @escaping (String, [String]) throws -> Data
    ) throws -> any RemoteProvider {
        switch root.scheme {
        case "sftp":
            return SSHProvider(
                url: root, isolation: .init(options: [], controlDir: scratch, transfer: effect, extract: extract),
                profiles: ConnectionProfiles(storeURL: nil))
        case "ftp", "ftps":
            let client = FTPProvider(url: root, credentialStore: MemoryCredentials())
            client.transfer = effect
            return client
        case "adb":
            return androidAdapter(serial: try #require(root.host)) { args in
                if args.count == 5 && args[2] == "pull" {
                    let bytes = try effect("download", args)
                    let target = URL(fileURLWithPath: args[4], isDirectory: true)
                    try bytes.write(to: target.appendingPathComponent((args[3] as NSString).lastPathComponent), options: .withoutOverwriting)
                    return (0, Data(), "")
                }
                return (0, try effect("list", args), "")
            }
        default: throw URLError(.unsupportedURL)
        }
    }

    static func s3Adapter(
        location: S3Location, directory: URL, multipartCopyThreshold: Int64 = 5 * 1024 * 1024 * 1024,
        transport: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)
    ) throws -> S3Provider {
        let http = CloudHTTPTransport(
            send: { try transport($0) },
            sendFile: { request, file in
                var request = request
                request.httpBody = try Data(contentsOf: file)
                return try transport(request)
            })
        return S3Provider(
            client: S3Client(
                location: location, directory: directory, transport: http,
                multipartCopyThreshold: multipartCopyThreshold, authorize: { $0 }))
    }

    typealias Reply = (Data, HTTPURLResponse)
    private static func response(_ request: URLRequest, data: Data, status: Int = 200, headers: [String: String] = [:]) throws -> Reply {
        var headers = headers
        headers["Content-Length"] = String(data.count)
        guard let url = request.url, let res = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
        else { throw URLError(.badServerResponse) }
        return (data, res)
    }

    private static func client(_ url: URL, scratch: URL, send: @escaping (URLRequest) throws -> Reply) throws -> any CloudFileProvider {
        let account = try #require(url.host.flatMap(UUID.init(uuidString:)))
        let credentials = MemoryCredentials()
        if url.scheme == "gdrive" {
            let config = DriveOAuthConfiguration(clientID: "offline", tokenURL: URL(string: "https://fixture.invalid/token")!)
            let http = DriveHTTP { request in
                if request.url == config.tokenURL {
                    return try response(
                        request,
                        data: JSONSerialization.data(withJSONObject: [
                            "access_token": ConnectedCloudRequest.fixtureMarker(.googleDrive, account), "expires_in": 3600, "token_type": "Bearer",
                        ]))
                }
                return try send(request)
            }
            try credentials.save("fixture", clientID: config.clientID, accountID: account)
            let tokens = DriveTokenManager(configuration: config, accountID: account, credentials: credentials, http: http)
            let client = DriveClient(
                accountID: account, tokens: tokens, http: http,
                mutationJournal: .init(folder: scratch.appendingPathComponent("journal")),
                metadataDirectory: scratch.appendingPathComponent("metadata"))
            return DriveProvider(accountID: account, client: client)
        }
        let config = DropboxConfiguration(appKey: "fixture")
        let http = CloudHTTPTransport(send: { try send($0) })
        let tokens = DropboxTokens.session(configuration: config, accountID: account, credentials: credentials, http: http)
        let client = DropboxClient(accountID: account, configuration: config, tokens: tokens, directory: scratch, http: http)
        client.isolatedToken = { ConnectedCloudRequest.fixtureMarker(.dropbox, account) }
        return DropboxProvider(client: client)
    }

    static func cloudAdapter(
        item: URL, scratch: URL, bytes: Data, revision: String,
        dispatch: @escaping (URLRequest, Data, HTTPURLResponse) throws -> Reply
    ) throws -> any CloudFileProvider {
        let drive = item.scheme == "gdrive"
        let id = drive ? item.lastPathComponent : try #require(DropboxLocation(url: item)?.itemID)
        var object: [String: Any] = ["id": id, "name": "sample.bin"]
        if drive {
            object["mimeType"] = "application/octet-stream"
            object["headRevisionId"] = revision
            object["version"] = revision
            object["size"] = String(bytes.count)
            object["md5Checksum"] = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            object["capabilities"] = ["canDownload": true]
        } else {
            object[".tag"] = "file"
            object["path_display"] = "/sample.bin"
            object["path_lower"] = "/sample.bin"
            object["rev"] = revision
            object["size"] = bytes.count
            object["content_hash"] = DropboxContentHash.hash(bytes)
        }
        let metadata = try JSONSerialization.data(withJSONObject: object)
        return try client(item, scratch: scratch) { request in
            let media = drive ? request.url?.query?.contains("alt=media") == true : request.url?.lastPathComponent == "download"
            let ranged = media && !drive
            let headers =
                ranged
                ? [
                    "Dropbox-API-Result": String(decoding: metadata, as: UTF8.self),
                    "Content-Range": "bytes 0-\(bytes.count - 1)/\(bytes.count)",
                ] : [:]
            let reply = try response(request, data: media ? bytes : metadata, status: ranged ? 206 : 200, headers: headers)
            return try dispatch(request, reply.0, reply.1)
        }
    }

    static func listingAdapter(root: URL, scratch: URL, nextName: @escaping (URLRequest) throws -> String) throws -> any CloudFileProvider {
        try client(root, scratch: scratch) { request in
            let object: [String: Any]
            if root.scheme == "gdrive" {
                if let id = request.url?.lastPathComponent, id != "files" {
                    object = ["id": id, "name": id, "mimeType": "application/vnd.google-apps.folder"]
                } else {
                    let name = try nextName(request)
                    object = ["files": [["id": name, "name": name, "mimeType": "text/plain", "size": "1", "version": "1"]]]
                }
            } else {
                let name = try nextName(request)
                object = [
                    "entries": [
                        [
                            ".tag": "file", "id": "id:" + name, "name": name, "rev": "1", "size": 1,
                            "path_display": "/" + name, "path_lower": "/" + name.lowercased(),
                        ]
                    ], "cursor": "fixture", "has_more": false,
                ]
            }
            return try response(request, data: JSONSerialization.data(withJSONObject: object))
        }
    }

    static func smallCopyProvider(root: URL, scratch: URL, download: @escaping (URL) throws -> Void) throws -> any CloudTransferProvider {
        SmallFiles(root: root, journal: .at(scratch.appendingPathComponent("journal")), before: download)
    }

    private func cloudOutage(_ provider: CloudProvider) async throws {
        let scratch = try Scratch(), account = UUID(), id = UUID().uuidString
        let root =
            provider == .googleDrive
            ? DriveLocation(accountID: account, collection: .folder(id)).url
            : DropboxLocation(accountID: account, itemID: "id:" + id).url
        let offline = Locked(false)
        let listing = try Self.listingAdapter(root: root, scratch: scratch.url) { _ in
            if offline.value { throw URLError(.notConnectedToInternet) }
            return "document"
        }
        let rows = try await listing.refresh(root)
        #expect(rows.map(\.name) == ["document"])
        offline.change { $0 = true }
        await #expect(throws: (any Error).self) { try await listing.refresh(root, onPage: { _, _ in }) }
        #expect(try await listing.refresh(root).map(\.name) == ["document"])
        #expect(listing.cachedListing(root)?.map(\.name) == ["document"])
        let bytes = Data("pending".utf8)
        let preview = try Self.cloudAdapter(item: root, scratch: scratch.path("transfer"), bytes: bytes, revision: "r1") {
            request, data, reply in
            if offline.value && data == bytes { throw URLError(.networkConnectionLost) }
            return (data, reply)
        }
        await #expect(throws: (any Error).self) { try await preview.preview(root) }
        offline.change { $0 = false }
        let local = try await preview.preview(root)
        #expect(try Data(contentsOf: local) == bytes)
        #expect(try await listing.refresh(root).map(\.name) == ["document"])
    }

    @Test func driveOutage() async throws {
        try await cloudOutage(.googleDrive)
        try await offThePool {
            let scratch = try Scratch(), destination = try scratch.folder("destination")
            let root = try #require(URL(string: "gdrive://" + UUID().uuidString.lowercased() + "/"))
            let source = root.appendingPathComponent("one")
            let downloads = Locked(0)
            let provider = SmallFiles(root: root, journal: .at(scratch.path("journal"))) { _ in
                downloads.change { $0 += 1 }
            }
            RemoteFS.use(provider, for: root)
            defer { RemoteFS.use(nil, for: root) }
            let job = RemoteTransferJob(
                kind: .copy, sources: [source], destination: destination,
                control: JobControl(), rule: .ask, options: .init())
            provider.metadataOffline.change { $0 = true }
            #expect(throws: (any Error).self) { _ = try job.transfer(source, into: destination) }
            #expect(job.cloudOperations.isEmpty && downloads.value == 0)
            #expect(try provider.journal.all().isEmpty)
            provider.metadataOffline.change { $0 = false }
            let result = try job.transfer(source, into: destination)
            #expect(result == destination.appendingPathComponent("one"))
            #expect(scratch.read("destination/one") == "one" && downloads.value == 1)
        }
    }
    @Test func dropboxOutage() async throws { try await cloudOutage(.dropbox) }

    private func readOnlyCopy(_ scheme: String) async throws {
        let scratch = try Scratch()
        let root = URL(string: scheme + "://example.invalid/data/")!
        let file = root.appendingPathComponent("file")
        let bytes = Data("sample".utf8)
        let offline = Locked(false)
        let client = try Self.adapter(
            root: root, scratch: scratch.url,
            extract: { input, directory in
                try Data(contentsOf: input).write(to: directory.appendingPathComponent("file"))
            }
        ) { operation, args in
            if offline.value { throw URLError(.networkConnectionLost) }
            if operation == "download" { return bytes }
            let listing =
                scheme == "sftp"
                ? "ff\t6\t1680000000.0\t644\towner\tgroup\t\tfile\0__GNU__\n"
                : "-rw-r--r-- 1 owner group 6 Jan 12 2025 file\n"
            return Data(listing.utf8)
        }
        #expect(try client.list(root).map(\.name) == ["file"])
        let store = RemoteOpenCopyStore(remote: file, root: scratch.url)
        offline.change { $0 = true }
        #expect(throws: (any Error).self) { try client.list(root) }
        await #expect(throws: (any Error).self) { try await store.open(provider: client) }
        offline.change { $0 = false }
        let local = try await store.open(provider: client)
        #expect(try Data(contentsOf: local) == bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: local.path)
        #expect(attributes[.posixPermissions] as? Int == 0o444)
    }
    @Test func sftpOutage() async throws { try await readOnlyCopy("sftp") }
    @Test func ftpOutage() async throws {
        try await readOnlyCopy("ftp")
        try await readOnlyCopy("ftps")
    }
    @Test func androidOutage() async throws { try await readOnlyCopy("adb") }

    @Test func s3Outage() async throws {
        let lost = Locked(true)
        let page: ([String: String]) async throws -> Data = { query in
            let last = query["continuation-token"] == "next"
            if last && lost.value { throw URLError(.networkConnectionLost) }
            let token = last ? "" : "<NextContinuationToken>next</NextContinuationToken>"
            return Data(
                "<ListBucketResult><IsTruncated>\(!last)</IsTruncated>\(token)<Contents><Key>docs/\(last ? "b" : "a")</Key><Size>1</Size><ETag>v1</ETag></Contents></ListBucketResult>"
                    .utf8)
        }
        await #expect(throws: (any Error).self) { try await S3Client.readListing(prefix: "docs/", recursive: false, fetch: page) }
        lost.change { $0 = false }
        let rows = try await S3Client.readListing(prefix: "docs/", recursive: false, fetch: page)
        #expect(rows.map(\.key) == ["docs/a", "docs/b"])
    }

    @Test func mountedShareOutage() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("share")
        for scheme in ["nfs", "smb", "webdavs"] {
            let url = URL(string: scheme + "://test.invalid/export/dir")!
            let mounted = NetworkMounts.mountURL(url.deletingLastPathComponent())
            var reached: URL?
            let effects = NetworkMounts.Effects(volumes: { [] }, attach: { _, reply in reply(.failure(URLError(.cannotConnectToHost))) })
            NetworkMounts.mount(url, effects: effects) { reached = try? $0.get().0 }
            #expect(reached == nil)
            let live = NetworkMounts.Effects(volumes: { [(folder, mounted)] }, attach: { _, _ in Issue.record("Already mounted") })
            NetworkMounts.mount(url, effects: live) { reached = try? $0.get().0 }
            #expect(reached?.path == folder.appendingPathComponent("dir").path)
        }
    }
}

private final class SmallFiles: CloudTransferProvider, @unchecked Sendable {
    let root: URL
    let journal: CloudTransferJournal
    let metadataOffline = Locked(false)
    let before: (URL) throws -> Void
    let descriptor = CloudProvider.googleDrive.descriptor
    let supportsNativeTransferFolders = false
    var recoveryTransferJournals: [CloudTransferJournal] { [journal] }
    init(root: URL, journal: CloudTransferJournal, before: @escaping (URL) throws -> Void) {
        self.root = root
        self.journal = journal
        self.before = before
    }
    func transferAccount(_ url: URL) throws -> String { root.host! }
    func transferJournal(_ url: URL) throws -> CloudTransferJournal { journal }
    func transferSnapshot(_ url: URL) throws -> CloudTransferSnapshot {
        let file = try transferItem(url)
        return .init(item: .init(ref: .init(account: root.host!, item: file.name), name: file.name, size: file.size, revision: "v1"))
    }
    func transferRepresentation(_ source: URL, destinationAccount: String?) throws -> CloudTransferRepresentation {
        .init(name: try transferItem(source).name)
    }
    func transferItem(_ url: URL) throws -> FileItem {
        if metadataOffline.value { throw CloudContentError.offline }
        guard let item = smallTransferItem(url) else { throw URLError(.fileDoesNotExist) }
        return item
    }
    func smallTransferItem(_ source: URL) -> FileItem? {
        guard ["one", "two"].contains(source.lastPathComponent) else { return nil }
        return FileItem(url: source, name: source.lastPathComponent, isDirectory: false, size: 3)
    }
    func list(_ folder: URL) throws -> [FileItem] { ["one", "two"].compactMap { smallTransferItem(root.appendingPathComponent($0)) } }
    func download(_ remote: URL, into localFolder: URL) throws -> URL {
        let item = try transferItem(remote)
        try before(remote)
        let file = localFolder.appendingPathComponent(item.name)
        try Data(item.name.utf8).write(to: file, options: .withoutOverwriting)
        return file
    }
    func downloadTransfer(_ source: URL, into folder: URL, operationID: UUID) throws -> URL { try download(source, into: folder) }
    func cachedListing(_ folder: URL) -> [FileItem]? { try? list(folder) }
    func refresh(_ folder: URL, onPage: @escaping @Sendable ([FileItem], Bool) async -> Void) async throws -> [FileItem] { try list(folder) }
    func displayName(for url: URL) -> String? { url.lastPathComponent }
    func rootTitle(_ url: URL) -> String { "Fixture" }
    func prefetch(_ folders: [URL]) async {}
    func preview(_ remote: URL, thumbnail: Bool) async throws -> URL { throw URLError(.unsupportedURL) }
    func playback(_ url: URL) async throws -> CloudPlayback { throw URLError(.unsupportedURL) }
    func createTransferFolder(named name: String, in folder: URL, operationID: UUID) throws -> CloudTransferReceipt {
        throw URLError(.unsupportedURL)
    }
    func uploadTransfer(_ local: URL, in folder: URL, named name: String, replacing: URL?, expectedRevision: String?, operationID: UUID) throws
        -> CloudTransferReceipt
    { throw URLError(.unsupportedURL) }
    func nativeTransfer(_ source: URL, into folder: URL, named name: String, move: Bool, operationID: UUID) throws -> CloudTransferReceipt? { nil }
    func recoverTransfer(_ operation: UUID, in folder: URL) throws -> CloudTransferReceipt? { nil }
    func verifyTransfer(_ receipt: CloudTransferReceipt) throws { throw URLError(.unsupportedURL) }
    func cancelTransferredOperation(_ operation: UUID, at url: URL) throws {}
    func removeTransferredSource(_ source: URL, snapshot: CloudTransferSnapshot?, revision: String?) throws { throw URLError(.unsupportedURL) }
    func upload(_ local: URL, into folder: URL) throws { throw URLError(.unsupportedURL) }
    func delete(_ urls: [URL]) throws { throw URLError(.unsupportedURL) }
    func makeFolder(_ url: URL) throws { throw URLError(.unsupportedURL) }
    func rename(_ url: URL, to name: String) throws { throw URLError(.unsupportedURL) }
    func move(_ urls: [URL], into folder: URL) throws { throw URLError(.unsupportedURL) }
    func copy(_ urls: [URL], into folder: URL) throws { throw URLError(.unsupportedURL) }
}
#endif

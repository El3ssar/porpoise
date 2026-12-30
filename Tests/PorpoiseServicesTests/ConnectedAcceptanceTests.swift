import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct ConnectedAcceptanceTests {
    @Test func reconnectNeverConfusesRefusalWithAHandshakeFailure() throws {
        #expect(!ReconnectPolicy.isConnectionLoss(sshStatus: 255, stderr: "permission denied"))
        #expect(!ReconnectPolicy.isConnectFailure(sshStatus: 255, stderr: "broken pipe"))
        #expect(ReconnectPolicy.isConnectFailure(curlStatus: 7))
        #expect(!ReconnectPolicy.isConnectFailure(curlStatus: 28))
        var attempts = 0, reconnects = 0
        var waits = [TimeInterval]()
        let policy = ReconnectPolicy(delays: [1, 2])
        let answer = try policy.run(
            connectedBefore: { true }, isLoss: { _ in true },
            wait: { waits.append($0) }, reconnect: { reconnects += 1 }
        ) {
            attempts += 1
            if attempts < 3 { throw URLError(.networkConnectionLost) }
            return 42
        }
        #expect(answer == 42 && attempts == 3 && waits == [1, 2] && reconnects == 2)
    }

    @Test func shortOutageDoesNotOscillate() {
        var policy = OfflineHysteresis()
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let changed30 = policy.record(reached: false, at: start)
        #expect(!changed30)
        let changed31 = policy.record(reached: false, at: start.addingTimeInterval(0.1))
        #expect(changed31)
        #expect(policy.isOffline)
        let changed33 = policy.record(reached: true, at: start.addingTimeInterval(0.2))
        #expect(!changed33)
        let changed34 = policy.update(at: start.addingTimeInterval(2))
        #expect(!changed34)
        let changed35 = policy.update(at: start.addingTimeInterval(4))
        #expect(changed35)
        #expect(!policy.isOffline)
    }
}

#if M10_CONNECTED
struct ConnectedAvailabilityTests {
    @Test(arguments: [true, false])
    func configurationAloneCannotReleaseAnUnqualifiedProvider(configured: Bool) throws {
        let marker = configured ? "fixture" : ""
        let entries = CloudProviderDescriptor.catalog(
            dropbox: .init(appKey: marker), oneDrive: .init(clientID: marker),
            box: .init(clientID: marker, clientSecret: marker))
        let box = try #require(entries.first { $0.provider == .box })
        #expect(!box.canConnectInProduction)
        #expect(box.connectionLimit?.isEmpty == false)
        let oneDrive = try #require(entries.first { $0.provider == .oneDrive })
        #expect(oneDrive.canConnectInProduction == configured)
        #expect((oneDrive.connectionLimit == nil) == configured)
        let drive = try #require(entries.first { $0.provider == .googleDrive })
        let dropbox = try #require(entries.first { $0.provider == .dropbox })
        #expect(drive.canConnectInProduction && drive.connectionLimit == nil)
        #expect(dropbox.canConnectInProduction == configured)
    }
}
#endif

private class InterruptedPreview: RemoteProvider {
    let payload: String
    let drop: Bool
    init(_ payload: String, drop: Bool) { self.payload = payload; self.drop = drop }
    private(set) var listed = [URL]()
    func list(_ folder: URL) throws -> [FileItem] {
        listed.append(folder)
        if drop { throw URLError(.networkConnectionLost) }
        return [FileItem(url: folder.appendingPathComponent(payload), name: payload, isDirectory: false)]
    }
    func download(_ remote: URL, into folder: URL) throws -> URL {
        let local = folder.appendingPathComponent(remote.lastPathComponent)
        try Data(payload.utf8).write(to: local)
        if drop { throw URLError(.networkConnectionLost) }
        return local
    }
    func upload(_ local: URL, into folder: URL) throws { Issue.record("Unexpected upload") }
    func delete(_ urls: [URL]) throws { Issue.record("Unexpected delete") }
    func makeFolder(_ url: URL) throws { Issue.record("Unexpected create") }
    func rename(_ url: URL, to name: String) throws { Issue.record("Unexpected rename") }
    func move(_ urls: [URL], into folder: URL) throws { Issue.record("Unexpected move") }
    func copy(_ urls: [URL], into folder: URL) throws { Issue.record("Unexpected copy") }
    func rootTitle(_ url: URL) -> String { "Fixture" }
}

extension ConnectedAcceptanceTests {
    @Test(arguments: ["sftp", "ftp", "ftps", "adb", "s3"])
    func interruptedPreviewNeverReplacesThePreviousCopy(_ scheme: String) async throws {
        let scratch = try Scratch()
        let url = try #require(URL(string: scheme + "://preview.invalid/sample.txt"))
        RemoteFS.use(InterruptedPreview("old", drop: false), for: url)
        defer { RemoteFS.use(nil, for: url) }
        let actual = try #require(RemoteFS.provider(for: url))
        let store = RemoteOpenCopyStore(remote: url, root: scratch.url)
        let first = try await store.open(provider: actual)
        await #expect(throws: URLError.self) {
            try await store.open(provider: InterruptedPreview("incomplete", drop: true))
        }
        #expect(try String(contentsOf: first, encoding: .utf8) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder.path).count == 1)
        let next = try await store.open(provider: InterruptedPreview("new", drop: false))
        #expect(try String(contentsOf: next, encoding: .utf8) == "new")
    }
}

#if M10_CONNECTED
extension ConnectedAvailabilityTests {
    @Test func productionDispatchDoesNotCallBlockedFactories() throws {
        for entry in CloudProviderDescriptor.catalog(
            dropbox: .init(appKey: "fixture"), oneDrive: .init(clientID: "fixture"),
            box: .init(clientID: "fixture", clientSecret: "fixture"))
        {
            var calls = 0
            let result = entry.ifReleased {
                calls += 1; return 42
            }
            let allowed = entry.provider == .googleDrive || entry.provider == .dropbox || entry.provider == .oneDrive
            #expect(calls == (allowed ? 1 : 0))
            #expect(result == (allowed ? 42 : nil))
        }
    }
}
#endif

#if M10_OUTAGES
@MainActor @Suite(.serialized, .isolatedSettings)
struct ConnectedMatrixTests {
    @Test(arguments: ["smb", "nfs", "webdavs"])
    func replacedMountCannotReceiveMove(_ scheme: String) async throws {
        let scratch = try Scratch()
        let root = try scratch.folder("share")
        let source = try scratch.file("src/original.txt", "keep")
        let ui = ScriptedUI(), controller = makeController(ui)
        controller.volumeRoots = { [] }
        let remote = try #require(URL(string: scheme + "://example.invalid/share"))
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
        controller.rememberShare(remote, at: root)
        for replacement: String? in [nil, "B"] {
            identity.change { $0 = replacement }
            let results = try await controller.perform(.move, [source], to: root)
            #expect(results.isEmpty)
            #expect(scratch.read("src/original.txt") == "keep")
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
        identity.change { $0 = "A" }
        let results = try await controller.perform(.copy, [source], to: root)
        #expect(results.count == 1)
        #expect(scratch.read("share/original.txt") == "keep")

        // A newly registered export at the very same path must not inherit either a retry or a persisted move.
        let cloud = try #require(URL(string: "dropbox://example.invalid/original.txt"))
        let activity = Activity(kind: .move, sources: [cloud], destination: root, job: nil)
        activity.state = .failed
        var attempted = false
        activity.retryTransfer = { attempted = true }
        controller.enqueue(activity)
        let journal = CloudTransferJournal.at(scratch.path("cloud"))
        var parent = CloudTransferRecord(operationID: UUID(), kind: "move", source: cloud, destinationFolder: root)
        parent.topLevel = true
        parent.batchID = UUID()
        parent.shares = controller.shareBindings([root])
        try journal.save(parent)
        #expect(CloudTransferJournal.at(scratch.path("cloud")) === journal)
        let reopened = makeController(ui)
        reopened.journals = JournalStore(folder: scratch.path("local-jobs"))
        reopened.cloudTransferJournals = [journal]
        reopened.mountIdentity = controller.mountIdentity
        let plan = try #require(reopened.recoveryPlans().first)
        #expect(plan.canResume && plan.destinationAvailable)
        identity.change { $0 = "B" }
        #expect(reopened.rememberShare(remote, at: root))
        controller.retry(activity, window: nil)
        #expect(!attempted && !plan.destinationAvailable)
        let deferred = try #require(reopened.recoveryPlans().first)
        #expect(deferred.isDeferred && !deferred.canResume)
        reopened.recover(plan, window: nil)
        #expect(reopened.activities.isEmpty)
        #expect(scratch.read("share/original.txt") == "keep")
        #expect(try journal.load(parent.operationID)?.shares == parent.shares)

        // The second removal must independently validate its mount after the first succeeds.
        let first = try scratch.file("share/first", "first")
        let second = try scratch.file("share/second", "keep")
        let count = Locked(0)
        reopened.beforeShareCheck = { stage in
            if stage == "removal",
                count.change({
                    $0 += 1; return $0
                }) == 2
            {
                identity.change { $0 = "C" }
            }
        }
        _ = try await reopened.perform(.delete, [first, second])
        #expect(count.value == 2)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(scratch.read("share/second") == "keep")
    }

    @Test(arguments: ["dispatch", "queued", "publication", "removal", "recovery"])
    func lostSourceMustNotBeRemoved(_ phase: String) async throws {
        let scratch = try Scratch(), ui = ScriptedUI()
        let root = try scratch.folder("share")
        let source = try scratch.file("share/sub/keep", "important")
        let destination = try scratch.folder("destination")
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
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
        controller.journals = JournalStore(folder: scratch.path("isolated-jobs"))
        controller.rememberShare(URL(string: "smb://test.invalid/share")!, at: root)
        if phase == "recovery" {
            let job = controller.shareJournal(.move, sources: [source], destination: destination)
            controller.journals = JournalStore(folder: scratch.path("job-records"))
            controller.journals.save(job)
            let live = try #require(controller.shareRecoveryPlan(job))
            try #require(live.canResume)
            identity.change { $0 = "B" }
            let plan = try #require(controller.shareRecoveryPlan(job))
            #expect(!plan.canResume && plan.isDeferred)
            let receipts: [URL] = await withCheckedContinuation { c in
                controller.recover(live, window: nil) { c.resume(returning: $0) }
            }
            #expect(receipts.isEmpty)
            #expect(controller.journals.all().contains { $0.id == job.id })
        } else {
            let fired = Locked(false)
            if phase == "dispatch" { identity.change { $0 = "B" } }
            controller.beforeShareCheck = { stage in
                if phase == stage { fired.change { $0 = true }; identity.change { $0 = "B" } }
            }
            let receipts = try await controller.perform(.move, [source], to: destination)
            #expect(receipts.isEmpty)
            #expect(fired.value || phase == "dispatch")
        }
        #expect(scratch.read("share/sub/keep") == "important")
        if phase == "removal" {
            #expect(scratch.read("destination/keep") == "important")
            let original = try #require(controller.journals.all().first)
            #expect(original.items.map(\.source) == [source] && original.destination == destination)
            let reopened = makeController(ui)
            reopened.volumeRoots = { [] }
            reopened.journals = JournalStore(folder: scratch.path("isolated-jobs"))
            reopened.transferStages = TransferStageJournal(folder: scratch.path("isolated-stages"))
            reopened.driveJournals = DriveMutationJournal(folder: scratch.path("isolated-drive"))
            reopened.mountIdentity = controller.mountIdentity
            let before = paths.value.count
            let reloaded = try #require(reopened.journals.all().first)
            try #require(reloaded == original)
            let replaced = try #require(reopened.shareRecoveryPlan(reloaded))
            #expect(paths.value.count > before)
            #expect(!replaced.canResume && replaced.isDeferred)
            identity.change { $0 = "A" }
            let plan = try #require(reopened.shareRecoveryPlan(reloaded))
            try #require(plan.canResume && !plan.isDeferred)
            let checks = paths.value.count
            identity.change { $0 = "B" }
            let receipts: [URL] = await withCheckedContinuation { c in
                reopened.recover(plan, window: nil) { c.resume(returning: $0) }
            }
            #expect(receipts.isEmpty)
            #expect(paths.value.count > checks)
            let finalStore = JournalStore(folder: scratch.path("isolated-jobs"))
            #expect(finalStore.all() == [original])
            #expect(scratch.read("destination/keep") == "important")
            #expect(scratch.read("share/sub/keep") == "important")
        } else {
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }
}
#endif

extension ConnectedAcceptanceTests {
    @MainActor @Test(arguments: ["sftp", "ftp", "ftps", "adb", "s3"])
    func listedFolderIsScopedAndFailureIsVisible(_ scheme: String) async throws {
        let folder = try #require(URL(string: scheme + "://" + UUID().uuidString + "/folder"))
        for drop in [false, true, false] {
            let name = UUID().uuidString
            let fake = InterruptedPreview(name, drop: drop)
            RemoteFS.use(fake, for: folder)
            defer { RemoteFS.use(nil, for: folder) }
            let provider = try #require(RemoteFS.provider(for: folder))
            let source = ProviderSource(location: folder, provider: provider)
            let listing: LocationListing = await withCheckedContinuation { c in
                _ = source.load(folder, expanded: []) { c.resume(returning: $0) }
            }
            #expect(fake.listed == [folder])
            #expect(listing.items.map(\.name) == (drop ? [] : [name]))
            #expect((listing.error != nil) == drop)
        }
    }

    @Test func retriesAndPaginationAreBounded() async throws {
        let control = JobControl(policy: .init(retries: 2, backoff: 0.01))
        var attempts = 0
        #expect(throws: URLError.self) {
            try TransferRetry.run(control: control, notice: { _ in }) { () throws -> Void in
                attempts += 1
                throw URLError(.timedOut)
            }
        }
        #expect(attempts == 3)
        var pages = [String?]()
        await #expect(throws: URLError.self) {
            try await CloudPager.each(repeated: URLError(.badServerResponse)) { (token: String?) in
                pages.append(token)
                return "duplicate"
            }
        }
        #expect(pages == [nil, "duplicate"])
    }

    @Test func unsentAndConflictSurviveRelaunch() async throws {
        let scratch = try Scratch(), engine = ConflictEngine(directory: scratch.url)
        let store = CloudEditSessionStore(engine: engine)
        let session = try await store.openSession("v1")
        try Data("unsent".utf8).write(to: session.localURL)
        await #expect(throws: URLError.self) { try await store.saveSession(session.id) }
        let fresh = CloudEditSessionStore(engine: engine)
        let pending = await fresh.pending()
        let item = try #require(pending.first)
        #expect(item.id == session.id && item.state == .conflict)
        #expect(try String(contentsOf: item.localURL, encoding: .utf8) == "unsent")
        let other = try #require(item.conflictURL)
        #expect(try String(contentsOf: other, encoding: .utf8) == "remote")
    }
}

private struct ConflictEngine: CloudEditEngine {
    typealias File = String
    let directory: URL
    var unavailable: Error { URLError(.notConnectedToInternet) }
    var sourceChanged: Error { URLError(.badServerResponse) }
    func checkConnection() throws {}
    func canUseCached(after error: Error) -> Bool { false }
    func identity(_ file: String) -> String { "doc" }
    func revision(_ file: String) -> String? { file }
    func hash(_ url: URL) throws -> String { try Data(contentsOf: url).base64EncodedString() }
    func uploadSource(_ operation: UUID) -> URL? { nil }
    func prepare(_ file: String, id: UUID, directory: URL, context: CloudTransferContext) async throws -> (String, URL) {
        let local = directory.appendingPathComponent("doc")
        try Data("initial".utf8).write(to: local)
        return (file, local)
    }
    func validate(_ file: String) async throws { throw sourceChanged }
    func publish(_ local: URL, file: String, operation: UUID, copyPath: String?, context: CloudTransferContext) async throws -> String {
        Issue.record("Published after revision conflict")
        throw unavailable
    }
    func prepareReplacement(_ file: String) async throws -> String { throw unavailable }
    func conflict(_ error: Error) -> Bool { (error as? URLError)?.code == .badServerResponse }
    func remoteCopy(_ file: String, beside: URL) async -> URL? {
        let other = directory.appendingPathComponent("remote")
        do { try Data("remote".utf8).write(to: other); return other } catch { return nil }
    }
}

private final class SavedCloudFolder: InterruptedPreview, CloudFileProvider, @unchecked Sendable {
    let descriptor: CloudProviderDescriptor
    let folder, local: URL
    var requests = [URL]()
    init(service: CloudProvider, folder: URL, local: URL, offline: Bool) {
        descriptor = service.descriptor
        self.folder = folder
        self.local = local
        super.init("new", drop: offline)
    }
    func cachedListing(_ url: URL) -> [FileItem]? {
        guard url == folder else { return nil }
        return [FileItem(url: url.appendingPathComponent("cached"), name: "cached", isDirectory: false)]
    }
    func refresh(_ url: URL, onPage: @escaping @Sendable ([FileItem], Bool) async -> Void) async throws -> [FileItem] {
        requests.append(url)
        let items = try list(url)
        await onPage(items, true)
        return items
    }
    func prefetch(_ folders: [URL]) async {}
    func displayName(for url: URL) -> String? { nil }
    func preview(_ remote: URL, thumbnail: Bool) async throws -> URL {
        if drop { throw URLError(.notConnectedToInternet) }
        return local
    }
    func playback(_ url: URL) async throws -> CloudPlayback { throw URLError(.unsupportedURL) }
    func transferItem(_ url: URL) throws -> FileItem { throw URLError(.unsupportedURL) }
}

extension ConnectedAcceptanceTests {
    @MainActor @Test(arguments: [CloudProvider.googleDrive, .dropbox])
    func savedAndUnknownFoldersAreDifferent(_ provider: CloudProvider) async throws {
        let scratch = try Scratch(), local = try scratch.file("preview", "current bytes")
        let scheme = try #require(provider.descriptor.scheme)
        let root = try #require(URL(string: scheme + "://" + UUID().uuidString.lowercased() + "/"))
        for offline in [true, false] {
            let client = SavedCloudFolder(service: provider, folder: root, local: local, offline: offline)
            let source = CloudSource(location: root, provider: client)
            #expect(source.cached(root)?.first?.name == "cached")
            #expect(source.cached(root.appendingPathComponent("unknown")) == nil)
            let end: LocationListing = await withCheckedContinuation { c in
                _ = source.load(root, expanded: []) { if case .end = $0.part { c.resume(returning: $0) } }
            }
            #expect(client.requests == [root])
            #expect((end.error != nil) == offline)
            let item = root.appendingPathComponent("new")
            if offline {
                #expect(source.cached(root)?.first?.name == "cached")
                await #expect(throws: URLError.self) {
                    try await client.progressivePreview(item, context: .init()) { _ in Issue.record("Stale preview") }
                }
            } else {
                #expect(end.items.first?.name == "new")
                var delivered: URL?
                _ = try await client.progressivePreview(item, context: .init()) { delivered = $0 }
                #expect(delivered == local)
            }
        }
    }

    @Test func cancelStopsTheFirstRetry() {
        let control = JobControl(policy: .init(retries: 3, backoff: 0.01))
        var attempts = 0
        #expect(throws: (any Error).self) {
            try TransferRetry.run(control: control, notice: { _ in control.cancel() }) { () throws -> Void in
                attempts += 1
                throw URLError(.networkConnectionLost)
            }
        }
        #expect(attempts == 1 && control.isCancelled)
    }

    @Test func replacedHoldingUnderRemountedDirectoryIsPreserved() throws {
        let scratch = try Scratch()
        let journal = TransferStageJournal(folder: scratch.path("records"))
        let parent = try scratch.folder("root")
        let path = "root/.porpoise-transfer-" + UUID().uuidString
        let holding = try scratch.folder(path)
        try journal.stage(holding)
        journal.release(holding)
        try FileManager.default.moveItem(at: parent, to: scratch.path("unmounted"))
        _ = try scratch.file(path + "/new", "replacement")
        _ = journal.recover()
        #expect(scratch.read(path + "/new") == "replacement")
    }
}

#if M10_OUTAGES
extension ConnectedMatrixTests {
    @Test func productionS3PagesRejectLoopsAndTruncation() async throws {
        for token in ["same", ""] {
            var queries = [[String: String]]()
            await #expect(throws: S3Error.self) {
                try await S3Client.readListing(prefix: "docs/", recursive: false) { query in
                    queries.append(query)
                    if queries.count > 2 { throw URLError(.badServerResponse) }
                    return Data(
                        "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>\(token)</NextContinuationToken></ListBucketResult>"
                            .utf8)
                }
            }
            #expect(queries.map { $0["continuation-token"] } == (token.isEmpty ? [nil] : [nil, token]))
        }
        var tokens = [String?]()
        let rows = try await S3Client.readListing(prefix: "docs/", recursive: false) { query in
            #expect(query["prefix"] == "docs/" && query["delimiter"] == "/")
            tokens.append(query["continuation-token"])
            if tokens.count == 1 {
                return Data(
                    "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>next</NextContinuationToken><Contents><Key>docs/start.txt</Key><Size>2</Size><ETag>a</ETag></Contents></ListBucketResult>"
                        .utf8)
            }
            return Data(
                "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>docs/file.txt</Key><Size>5</Size><ETag>a</ETag></Contents></ListBucketResult>"
                    .utf8)
        }
        #expect(tokens == [nil, "next"])
        #expect(rows.map(\.key) == ["docs/start.txt", "docs/file.txt"])
    }

    @Test(arguments: ["queued", "child", "publication"])
    func replacedDestinationNeverReceivesQueuedWork(_ phase: String) async throws {
        let scratch = try Scratch(), ui = ScriptedUI()
        let root = try scratch.folder("share")
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let identity = Locked<String?>("A"), fired = Locked(false)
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
        controller.rememberShare(URL(string: "smb://test.invalid/share")!, at: root)
        controller.beforeShareCheck = { stage in
            if phase == stage { fired.change { $0 = true }; identity.change { $0 = "B" } }
        }
        let target = try scratch.folder("share/sub")
        if phase == "child" {
            let remote = try #require(URL(string: "gdrive://" + UUID().uuidString.lowercased() + "/"))
            let provider = try ConnectedOutageTests.smallCopyProvider(
                root: remote, scratch: scratch.url, download: { _ in Issue.record("Unexpected child download") })
            RemoteFS.use(provider, for: remote)
            defer { RemoteFS.use(nil, for: remote) }
            let sources = ["one", "two"].map { remote.appendingPathComponent($0) }
            let receipts = try await controller.perform(.copy, sources, to: target)
            #expect(receipts.isEmpty)
        } else {
            let src = try scratch.file("src/file", "original")
            let receipts = try await controller.perform(.move, [src], to: target)
            #expect(receipts.isEmpty && scratch.read("src/file") == "original")
        }
        #expect(fired.value)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }
}
#endif

#if M10_OUTAGES
private final class ReplyLost: InterruptedPreview, RemoteTransferPublishing {
    var published: Data?
    var attempts = 0
    var stage: URL?
    var bytes: Data?
    var replacing = false
    let calls = Locked<[String]>([])
    var replacementAttempts = 0
    var reconciliationAttempts = 0
    override func list(_ folder: URL) throws -> [FileItem] {
        calls.append("list")
        guard replacing else { return [] }
        if replacementAttempts > 0 {
            reconciliationAttempts += 1
            throw URLError(.notConnectedToInternet)
        }
        if folder == stage { return [] }
        return [FileItem(url: folder.appendingPathComponent("file"), name: "file", isDirectory: false, size: 3)]
    }
    func publishTransferFile(_ staged: URL, to target: URL, modified: Date?) throws {
        calls.append("replace")
        replacementAttempts += 1
        #expect(target.lastPathComponent == "file")
        published = bytes
        throw TransferConnectionError(message: "lost reply after replacement")
    }
    override func makeFolder(_ url: URL) throws { calls.append("stage"); stage = url }
    override func download(_ remote: URL, into folder: URL) throws -> URL {
        calls.append("download")
        return try super.download(remote, into: folder)
    }
    override func upload(_ local: URL, into folder: URL) throws {
        calls.append("upload")
        #expect(folder == stage)
        bytes = try Data(contentsOf: local)
    }
    override func move(_ urls: [URL], into folder: URL) throws {
        calls.append("move")
        attempts += 1
        published = bytes
        throw TransferConnectionError(message: "lost reply")
    }
    override func delete(_ urls: [URL]) throws {
        calls.append("delete")
        #expect(urls.allSatisfy { $0 == stage || $0.deletingLastPathComponent().path == stage?.path })
    }
}

@MainActor @Suite(.isolatedSettings) struct ConnectedPublicationTests {
    @Test(arguments: [false, true])
    func aLostPublicationReplyIsNotRetried(_ replacing: Bool) async throws {
        let scratch = try Scratch(), ui = ScriptedUI(conflicts: replacing ? [.init(.overwrite)] : [])
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let source = try scratch.file("src/file", "original")
        let folder = try #require(URL(string: "sftp://fixture.invalid/folder"))
        let provider = ReplyLost("", drop: false)
        provider.replacing = replacing
        RemoteFS.use(provider, for: folder)
        defer { RemoteFS.use(nil, for: folder) }
        let receipts = try await controller.perform(.move, [source], to: folder)
        #expect(receipts.isEmpty)
        #expect(provider.attempts == (replacing ? 0 : 1))
        #expect(provider.replacementAttempts == (replacing ? 1 : 0))
        if replacing { #expect(provider.reconciliationAttempts > 0) }
        #expect(provider.published == Data("original".utf8))
        #expect(scratch.read("src/file") == "original")
        let failed = try #require(controller.activities.last)
        try #require(failed.state == .failed)
        #expect(!ActivityPresentation(failed).actions.contains(.retry))
        let calls = provider.calls.value
        let identities = controller.activities.map(ObjectIdentifier.init)
        controller.retry(failed, window: nil)
        #expect(controller.activities.map(ObjectIdentifier.init) == identities)
        try await Task.sleep(nanoseconds: 500_000_000)
        try #require(await poll { controller.activities.allSatisfy { $0.state.isEnded } })
        #expect(provider.attempts == (replacing ? 0 : 1))
        #expect(provider.replacementAttempts == (replacing ? 1 : 0))
        #expect(provider.published == Data("original".utf8))
        #expect(scratch.read("src/file") == "original")
        #expect(controller.activities.map(ObjectIdentifier.init) == identities)
        #expect(provider.calls.value == calls)
        #expect(controller.activities.contains { $0 === failed })
    }

    @Test(arguments: ["valid", "child", "retry", "retryValid"])
    func containedCloudChildrenAndPendingRetries(_ phase: String) async throws {
        let scratch = try Scratch(), ui = ScriptedUI()
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let root = try scratch.folder("share"), inside = try scratch.folder("share/inside")
        let outside = try scratch.folder("share-other"), saved = scratch.path("share/saved")
        let marker = try scratch.file("share-other/marker", "untouched")
        let fingerprint = try #require(JobJournal.Fingerprint(marker))
        let remote = try #require(URL(string: "gdrive://" + UUID().uuidString.lowercased() + "/"))
        let share = try #require(URL(string: "smb://test.invalid/share"))
        let calls = Locked<[String]>([]), effects = Locked<[String]>([]), stages = Locked<[String]>([])
        let retrying = Locked(false), swapped = Locked(false)
        let provider = try ConnectedOutageTests.smallCopyProvider(root: remote, scratch: scratch.url) { source in
            calls.append(source.lastPathComponent)
            if phase.hasPrefix("retry") && source.lastPathComponent == "two" && !retrying.value {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        RemoteFS.use(provider, for: remote)
        defer { RemoteFS.use(nil, for: remote) }
        controller.mountIdentity = { path in path.standardizedFileURL.path == root.standardizedFileURL.path ? "A" : nil }
        controller.rememberShare(share, at: root)
        controller.observeShareEffect = { effect, from, to in
            effects.append(effect + ":" + from.lastPathComponent)
            #expect(to.path == inside.appendingPathComponent(from.lastPathComponent).path)
        }
        let swapLock = NSLock()
        controller.beforeShareCheck = { stage in
            stages.append(stage)
            guard stage == phase else { return }
            swapLock.lock()
            defer { swapLock.unlock() }
            guard !swapped.value else { return }
            do {
                try FileManager.default.moveItem(at: inside, to: saved)
                try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: outside)
                swapped.change { $0 = true }
            } catch { Issue.record(error) }
        }
        let sources = ["one", "two"].map { remote.appendingPathComponent($0) }
        let first = try await controller.perform(.copy, sources, to: inside)
        try #require(stages.value.contains("child"))
        if phase == "child" {
            #expect(first.isEmpty && swapped.value && calls.value.isEmpty && effects.value.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path).isEmpty)
        } else {
            try #require(calls.value.sorted() == ["one", "two"])
            let copy = try #require(JobJournal.Fingerprint(inside.appendingPathComponent("one")))
            if phase.hasPrefix("retry") {
                try #require(first.map(\.lastPathComponent) == ["one"])
                let failed = try #require(controller.activities.last)
                try #require(failed.failedSources == [sources[1]] && ActivityPresentation(failed).actions.contains(.retry))
                let before = effects.value
                #expect(before.sorted() == ["publication:one", "transfer:one", "transfer:two"])
                retrying.change { $0 = true }
                controller.retry(failed, window: nil)
                try #require(await poll { stages.value.contains("retry") && controller.activities.allSatisfy { $0.state.isEnded } })
                if phase == "retry" {
                    #expect(swapped.value && effects.value == before && calls.value.count == 2)
                    #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path) == ["one"])
                } else {
                    #expect(controller.activities.last?.state == .completed)
                    #expect(calls.value.count == 3 && calls.value.last == "two")
                    #expect(effects.value == before + ["transfer:two", "publication:two"])
                }
                #expect(JobJournal.Fingerprint((swapped.value ? saved : inside).appendingPathComponent("one")) == copy)
            } else {
                #expect(first.map(\.lastPathComponent).sorted() == ["one", "two"])
                #expect(effects.value.sorted() == ["publication:one", "publication:two", "transfer:one", "transfer:two"])
            }
            if !swapped.value {
                #expect(scratch.read("share/inside/one") == "one" && scratch.read("share/inside/two") == "two")
            }
        }
        #expect(JobJournal.Fingerprint(marker) == fingerprint && scratch.read("share-other/marker") == "untouched")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["marker"])
    }

    @Test(arguments: [true, false]) func knownPrePublicationFailureRetriesOnlyThePendingSource(_ escape: Bool) async throws {
        let scratch = try Scratch(), ui = ScriptedUI()
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
        let source = try scratch.file("share/src/sent", "first")
        let pending = try scratch.file("share/src/pending", "second")
        let root = scratch.path("share"), outside = try scratch.folder("share-other")
        let marker = try scratch.file("share-other/pending", "untouched")
        let prior = try #require(JobJournal.Fingerprint(marker))
        let fired = Locked(false), effects = Locked<[String]>([])
        controller.mountIdentity = { path in path.standardizedFileURL.path == root.standardizedFileURL.path ? "A" : nil }
        controller.rememberShare(URL(string: "smb://test.invalid/share")!, at: root)
        controller.observeShareEffect = { effect, from, _ in effects.append(effect + ":" + from.lastPathComponent) }
        controller.beforeShareCheck = { stage in
            guard stage == "retry", !fired.value else { return }
            do {
                if escape {
                    try FileManager.default.moveItem(at: scratch.path("share/src"), to: scratch.path("share/saved"))
                    try FileManager.default.createSymbolicLink(at: scratch.path("share/src"), withDestinationURL: outside)
                }
                fired.change { $0 = true }
            } catch { Issue.record(error) }
        }
        let target = URL(string: "sftp://sample.invalid/destination")!
        _ = try scratch.folder("destination")
        let server = CountingTransferProvider(root: scratch.url)
        let uploads = Locked<[String]>([])
        let publications = Locked<[String]>([])
        server.onPublished = { publications.append($0.lastPathComponent) }
        server.onUploadSource = { local in
            uploads.append(local.lastPathComponent)
            if local.lastPathComponent == "pending" && uploads.value.filter({ $0 == "pending" }).count == 1 {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        RemoteFS.use(server, for: target)
        defer { RemoteFS.use(nil, for: target) }
        let first = try await controller.perform(.copy, [source, pending], to: target)
        try #require(first.map(\.lastPathComponent) == ["sent"])
        let failed = try #require(controller.activities.last)
        try #require(failed.failedSources == [pending])
        #expect(uploads.value == ["sent", "pending"])
        #expect(publications.value == ["sent"])
        let firstCopy = try #require(JobJournal.Fingerprint(scratch.path("destination/sent")))
        #expect(scratch.read("destination/sent") == "first")
        #expect(ActivityPresentation(failed).actions.contains(.retry))
        let before = effects.value
        #expect(before == ["transfer:sent", "publication:sent", "transfer:pending"])
        controller.retry(failed, window: nil)
        try #require(await poll { fired.value && controller.activities.allSatisfy { $0.state.isEnded } })
        #expect(JobJournal.Fingerprint(marker) == prior && scratch.read("share-other/pending") == "untouched")
        if escape {
            #expect(effects.value == before && uploads.value == ["sent", "pending"] && publications.value == ["sent"])
            #expect(JobJournal.Fingerprint(scratch.path("destination/sent")) == firstCopy)
            #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path("destination").path) == ["sent"])
            #expect(scratch.read("share/saved/sent") == "first" && scratch.read("share/saved/pending") == "second")
            return
        }
        #expect(effects.value == before + ["transfer:pending", "publication:pending"])
        #expect(controller.activities.last?.state == .completed)
        #expect(controller.activities.last?.sources == [pending])
        #expect(scratch.read("destination/sent") == "first")
        #expect(uploads.value == ["sent", "pending", "pending"])
        #expect(publications.value == ["sent", "pending"])
        #expect(JobJournal.Fingerprint(scratch.path("destination/sent")) == firstCopy)
        #expect(scratch.read("share/src/sent") == "first" && scratch.read("share/src/pending") == "second")
        #expect(scratch.read("destination/pending") == "second")
        #expect(ui.conflicts.isEmpty)
    }
}

#endif

#if M10_OUTAGES
extension ConnectedMatrixTests {
    nonisolated private static func quotedCommand(_ command: String) -> String {
        "'" + command.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func expectedListing(_ folderWord: String) -> String {
        """
        cd \(folderWord) || exit 2
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
          LC_ALL=C find . -mindepth 1 -maxdepth 1 -printf '%y%Y\\t%s\\t%T@\\t%m\\t%u\\t%g\\t%l\\t%f\\0'; echo __GNU__
        else
          for f in .* *; do
            case "$f" in .|..) continue;; esac
            if [ -e "$f" ] || [ -L "$f" ]; then
              d=; if [ -L "$f" ] && [ -d "$f" ]; then d='Directory '; fi
              stat -n -f "$d%HT%t%z%t%m%t%Lp%t%Su%t%Sg%t%Y%t%N" "./$f" && printf '\\n\\0'
            fi
          done; echo __BSD__
        fi
        """
    }

    nonisolated private static func matchesRemote(_ arguments: [String], scheme: String, host: String, folder: String, file: String?, scratch: URL)
        -> Bool
    {
        let path = "/" + folder
        switch scheme {
        case "adb":
            guard let file else { return arguments == ["-s", host, "shell", "ls -la '" + path + "/'"] }
            guard arguments.count == 5, arguments.prefix(4) == ["-s", host, "pull", path + "/" + file] else { return false }
            let staging = URL(fileURLWithPath: arguments[4]).standardizedFileURL
            return staging.path.hasPrefix(scratch.standardizedFileURL.path + "/")
        case "sftp":
            let script: String
            if let file {
                let item = "'./" + file + "'"
                script =
                    "cd '" + path + "' && "
                    + "if [ -L \(item) ] && [ -f \(item) ]; then tar -chf - \(item); else tar -cf - \(item); fi"
            } else {
                script = Self.expectedListing("'" + path + "'")
            }
            guard arguments.suffix(3) == ["--", host, "sh -c " + Self.quotedCommand(script)] else { return false }
            let hash = host == "example.invalid" ? "c8fdcd8b54091b23" : "3a79fe4e99a34732"
            let options = [
                "-o", "ControlMaster=auto", "-o", "ControlPath=" + scratch.path + "/cm-" + hash,
                "-o", "ControlPersist=180", "-o", "ConnectTimeout=12", "-o", "LogLevel=ERROR", "-o", "ServerAliveInterval=30",
            ]
            return arguments.dropLast(3).elementsEqual(options)
        case "ftp", "ftps":
            var options = ["-s", "-S", "--globoff", "--connect-timeout", "15"]
            if scheme == "ftps" { options.append("--ssl-reqd") }
            let target = "ftp://" + host + path + "/" + (file ?? "")
            return arguments == options + [target] || arguments == options + ["--config", "-", target]
        default: return false
        }
    }

    @Test(arguments: ["sftp", "ftp", "ftps", "adb"])
    func remoteTargetControls(_ scheme: String) throws {
        let scratch = try Scratch()
        for file in [nil, "entry.txt"] as [String?] {
            func matches(_ args: [String]) -> Bool {
                Self.matchesRemote(args, scheme: scheme, host: "example.invalid", folder: "data", file: file, scratch: scratch.url)
            }
            let args: [String]
            switch scheme {
            case "adb":
                args =
                    ["-s", "example.invalid"]
                    + (file == nil ? ["shell", "ls -la '/data/'"] : ["pull", "/data/entry.txt", try scratch.folder("stage").path])
            case "sftp":
                let script =
                    file == nil
                    ? Self.expectedListing("'/data'")
                    : "cd '/data' && if [ -L './entry.txt' ] && [ -f './entry.txt' ]; then tar -chf - './entry.txt'; else tar -cf - './entry.txt'; fi"
                args = [
                    "-o", "ControlMaster=auto", "-o", "ControlPath=" + scratch.url.path + "/cm-c8fdcd8b54091b23",
                    "-o", "ControlPersist=180", "-o", "ConnectTimeout=12", "-o", "LogLevel=ERROR", "-o", "ServerAliveInterval=30",
                    "--", "example.invalid", "sh -c " + Self.quotedCommand(script),
                ]
                for index in stride(from: 1, to: 12, by: 2) {
                    var bad = args
                    bad[index] = String(args[index].prefix(while: { $0 != "=" })) + "=invalid"
                    #expect(!matches(bad))
                }
            default:
                args =
                    ["-s", "-S", "--globoff", "--connect-timeout", "15"] + (scheme == "ftps" ? ["--ssl-reqd"] : [])
                    + ["ftp://example.invalid/data/" + (file ?? "")]
            }
            #expect(matches(args))
            if scheme == "sftp" {
                #expect(!matches(args.map { $0.replacingOccurrences(of: "'\\''", with: "'") }))
                #expect(!matches(Array(args.dropLast()) + [String(args.last!.dropLast())]))
            }
            #expect(!matches(args.map { $0.replacingOccurrences(of: "example.invalid", with: "wrong.example.invalid") }))
            #expect(!matches(args.map { $0.replacingOccurrences(of: "/data", with: "/data-other") }))
            #expect(!matches(["-s", "other"] + args))
            if file != nil { #expect(!matches(args.map { $0.replacingOccurrences(of: "entry.txt", with: "other.txt") })) }
        }
    }

    @Test(arguments: ["sftp", "ftp", "ftps", "adb"])
    func transportFailureReachesTheConcreteAdapter(_ scheme: String) async throws {
        let scratch = try Scratch(), id = UUID()
        let root = URL(string: scheme + "://example.invalid/data/")!
        let name = id.uuidString + ".txt"
        var attempts = [String]()
        let data = Data(UUID().uuidString.utf8)
        let listing: String
        switch scheme {
        case "sftp": listing = "ff\t\(data.count)\t1680000000.0\t644\towner\tgroup\t\t\(name)\0__GNU__\n"
        default: listing = "-rw-r--r-- 1 owner group \(data.count) Jan 12 2025 \(name)\n"
        }
        let tar = Self.archive(name: name, data: data)
        let extracted = Locked(false)
        let adapter = try ConnectedOutageTests.adapter(
            root: root, scratch: scratch.url,
            extract: { input, staging in
                try #require(scheme == "sftp")
                try #require(try Data(contentsOf: input) == tar)
                try #require(staging.standardizedFileURL.path.hasPrefix(scratch.url.standardizedFileURL.path + "/"))
                try data.write(to: staging.appendingPathComponent(name))
                extracted.change { $0 = true }
            }
        ) { action, arguments in
            try #require(action == "list" || action == "download")
            try #require(
                Self.matchesRemote(
                    arguments, scheme: scheme, host: "example.invalid", folder: "data",
                    file: action == "list" ? nil : name, scratch: scratch.url))
            attempts.append(action)
            guard attempts.filter({ $0 == action }).count > 1 else { throw URLError(.notConnectedToInternet) }
            return action == "list" ? Data(listing.utf8) : (scheme == "sftp" ? tar : data)
        }
        switch scheme {
        case "sftp": try #require(adapter is SSHProvider)
        case "adb": try #require(adapter is ADBProvider)
        default: try #require(adapter is FTPProvider)
        }
        let result = try await offThePool {
            #expect(throws: (any Error).self) { try adapter.list(root) }
            let rows = try adapter.list(root)
            let item = try #require(rows.first { $0.name == name })
            let destination = try scratch.folder("destination")
            #expect(throws: (any Error).self) { try adapter.download(item.url, into: destination) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            return try adapter.download(item.url, into: destination)
        }
        #expect(try Data(contentsOf: result) == data)
        #expect(extracted.value == (scheme == "sftp"))
        #expect(attempts.filter { $0 == "download" }.count == 2)
        #expect(attempts.filter { $0 == "list" }.count >= 2)
    }

    @Test(arguments: ["sftp", "ftp", "ftps", "adb", "s3"])
    func remoteOpenerLaunchesOnlyReadOnlyCopies(_ scheme: String) async throws {
        let scratch = try Scratch(), fm = FileManager.default
        let name = UUID().uuidString + ".txt"
        let location = S3Location(bucket: "fixture", endpoint: URL(string: "https://example.invalid"), accountID: UUID())
        let root = scheme == "s3" ? location.url : try #require(URL(string: scheme + "://example.invalid/data/"))
        let remote = scheme == "s3" ? location.replacingKey(name).url : root.appendingPathComponent(name)
        let item = FileItem(url: remote, name: name, isDirectory: false)
        let step = Locked(0), transfers = Locked<[Int]>([])
        let payloads = (0..<5).map { _ in Data(UUID().uuidString.utf8) }
        let adapter: any RemoteProvider
        if scheme == "s3" {
            adapter = try ConnectedOutageTests.s3Adapter(location: location, directory: scratch.path("records")) { request in
                let index = step.value, url = try #require(request.url)
                let bytes = payloads[index], etag = "\"version-\(index)\""
                var headers = ["ETag": etag, "Content-Length": String(bytes.count)]
                if request.httpMethod == "HEAD" {
                    try #require(Self.matchesS3(request, location, method: "HEAD", key: name))
                    return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)))
                }
                try #require(Self.matchesS3(request, location, method: "GET", key: name))
                try #require(request.value(forHTTPHeaderField: "If-Match") == etag)
                try #require(request.value(forHTTPHeaderField: "Range") == "bytes=0-\(bytes.count - 1)")
                transfers.append(index)
                guard index.isMultiple(of: 2) else { throw URLError(.notConnectedToInternet) }
                headers["Content-Range"] = "bytes 0-\(bytes.count - 1)/\(bytes.count)"
                return (bytes, try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers)))
            }
            try #require((adapter as? S3Provider)?.client.location == location)
        } else {
            let archives = payloads.map { Self.archive(name: name, data: $0) }
            adapter = try ConnectedOutageTests.adapter(
                root: root, scratch: scratch.url,
                extract: { input, staging in
                    let index = step.value
                    try #require(scheme == "sftp" && index.isMultiple(of: 2))
                    try #require(try Data(contentsOf: input) == archives[index])
                    try #require(staging.resolvingSymlinksInPath().path.hasPrefix(scratch.url.resolvingSymlinksInPath().path + "/"))
                    try payloads[index].write(to: staging.appendingPathComponent(name), options: .withoutOverwriting)
                }
            ) { action, arguments in
                let index = step.value, bytes = payloads[index]
                try #require(action == "list" || action == "download")
                try #require(
                    Self.matchesRemote(
                        arguments, scheme: scheme, host: "example.invalid", folder: "data",
                        file: action == "list" ? nil : name, scratch: scratch.url))
                if action == "list" {
                    try #require(scheme == "ftp" || scheme == "ftps")
                    return Data("-rw-r--r-- 1 owner group \(bytes.count) Jan 12 2025 \(name)\n".utf8)
                }
                transfers.append(index)
                guard index.isMultiple(of: 2) else { throw URLError(.notConnectedToInternet) }
                return scheme == "sftp" ? archives[index] : bytes
            }
            try #require(scheme == "sftp" ? adapter is SSHProvider : scheme == "adb" ? adapter is ADBProvider : adapter is FTPProvider)
        }

        let oldCache = RemoteFS.cacheParentOverride, oldLaunch = RemoteOpener.openFile
        RemoteFS.cacheParentOverride = scratch.url
        RemoteFS.use(adapter, for: root)
        defer {
            RemoteFS.use(nil, for: root)
            RemoteFS.cacheParentOverride = oldCache
            RemoteOpener.openFile = oldLaunch
        }
        try #require(RemoteFS.provider(for: remote) === adapter)
        let messages = Locked<[String]>([]), launches = Locked<[(Int, String, URL)]>([])
        let observer = NotificationCenter.default.addObserver(forName: StatusCenter.message, object: nil, queue: .main) { note in
            if let message = note.object as? String, message.contains(name),
                message.hasPrefix("Could not open") || message.hasPrefix("Opened a read-only copy")
            {
                messages.append(message)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let copies = try scratch.folder("Remote Copies").resolvingSymlinksInPath().path + "/"
        func verify(_ url: URL, bytes: Data, mode: Int) throws {
            try #require(url.isFileURL && url.lastPathComponent == name)
            try #require(url.resolvingSymlinksInPath().path.hasPrefix(copies))
            let attrs = try fm.attributesOfItem(atPath: url.path)
            try #require(attrs[.type] as? FileAttributeType == .typeRegular)
            try #require((attrs[.referenceCount] as? NSNumber)?.intValue == 1)
            try #require((attrs[.posixPermissions] as? NSNumber)?.intValue == mode)
            try #require(try Data(contentsOf: url) == bytes)
        }
        func recorder(_ route: String) -> (URL) -> Void {
            { url in
                let index = step.value
                launches.append((index, route, url))
                // Observe the exact file and permissions synchronously, before returning to the opener.
                do { try verify(url, bytes: payloads[index], mode: 0o444) } catch { Issue.record("Invalid file supplied to launcher") }
            }
        }
        RemoteOpener.openFile = recorder("default")
        var saved = [(url: URL, bytes: Data, mode: Int, identity: JobJournal.Fingerprint)]()
        for index in payloads.indices {
            step.change { $0 = index }
            let route = index == 1 || index == 2 ? "explicit" : "default"
            if route == "explicit" { RemoteOpener.open(item, using: recorder(route)) } else { RemoteOpener.open(item) }
            try #require(await poll(timeout: 10) { messages.value.count > index })
            try #require(messages.value.count == index + 1 && transfers.value.contains(index))
            for prior in saved {
                try verify(prior.url, bytes: prior.bytes, mode: prior.mode)
                #expect(JobJournal.Fingerprint.root(prior.url) == prior.identity)
            }
            if index.isMultiple(of: 2) {
                try #require(messages.value[index].hasPrefix("Opened a read-only copy"))
                try #require(launches.value.count == saved.count + 1)
                let (generation, source, local) = try #require(launches.value.last)
                try #require(generation == index && source == route && !saved.contains { $0.url == local })
                try verify(local, bytes: payloads[index], mode: 0o444)
                var bytes = payloads[index], mode = 0o444
                if index == 0 {
                    // Simulate a user unlocking and editing only this isolated, validated copy.
                    mode = 0o600
                    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: local.path)
                    bytes = Data("private local edits".utf8)
                    try bytes.write(to: local)
                    try verify(local, bytes: bytes, mode: mode)
                }
                saved.append((local, bytes, mode, try #require(JobJournal.Fingerprint.root(local))))
            } else {
                try #require(messages.value[index].hasPrefix("Could not open"))
                #expect(launches.value.count == saved.count)
            }
        }
        await expectStays(for: 0.15) { launches.value.map { $0.0 } == [0, 2, 4] && messages.value.count == 5 }
    }

    private static func archive(name: String, data: Data) -> Data {
        var header = Data(repeating: 0, count: 512)
        func put(_ at: Int, _ value: String) {
            header.replaceSubrange(at..<(at + value.utf8.count), with: value.utf8)
        }
        put(0, "./" + name)
        put(100, "0000644")
        put(108, "0000000")
        put(116, "0000000")
        put(124, String(format: "%011o", data.count))
        put(136, "00000000000")
        put(148, "        0")
        put(257, "ustar")
        put(263, "00")
        let sum = header.reduce(0) { $0 + Int($1) }
        put(148, String(format: "%06o", sum) + "\0 ")
        return header + data + Data(repeating: 0, count: (512 - data.count % 512) % 512 + 1024)
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox])
    func concreteCloudListingRetainsRowsUntilReconnect(_ provider: CloudProvider) async throws {
        let scratch = try Scratch(), account = UUID(), id = UUID().uuidString
        func location(_ name: String) -> URL {
            provider == .googleDrive
                ? DriveLocation(accountID: account, collection: .folder(name)).url
                : DropboxLocation(accountID: account, itemID: "id:" + name).url
        }
        let otherID = UUID().uuidString
        let root = location(id), unknown = location(otherID)
        let old = UUID().uuidString, fresh = UUID().uuidString
        let attempted = Locked<[Int]>([]), step = Locked(0)
        let adapter = try ConnectedOutageTests.listingAdapter(root: root, scratch: scratch.url) { request in
            let current = step.value
            let folder = current == 2 ? otherID : id
            try #require(ConnectedCloudRequest.lists(request, provider: provider, account: account, folder: folder))
            let otherAccount = UUID()
            let swapped = "Bearer " + ConnectedCloudRequest.fixtureMarker(provider, otherAccount)
            for incorrect in [nil, swapped, swapped + ", " + (request.value(forHTTPHeaderField: "Authorization") ?? "")] as [String?] {
                var invalid = request
                invalid.setValue(incorrect, forHTTPHeaderField: "Authorization")
                #expect(!ConnectedCloudRequest.lists(invalid, provider: provider, account: account, folder: folder))
            }
            let scopes =
                provider == .dropbox
                ? ["Dropbox-API-Path-Root", "Dropbox-API-Select-User", "Dropbox-API-Select-Admin"] : ["X-Goog-Drive-Resource-Keys"]
            for field in scopes {
                var scoped = request
                scoped.setValue(
                    field == "Dropbox-API-Path-Root" ? #"{".tag":"namespace_id","namespace_id":"12345"}"# : "other", forHTTPHeaderField: field)
                #expect(!ConnectedCloudRequest.lists(scoped, provider: provider, account: account, folder: folder))
            }
            #expect(!ConnectedCloudRequest.lists(request, provider: provider, account: account, folder: current == 2 ? id : otherID))
            var malformed = request
            malformed.httpMethod = "DELETE"
            #expect(!ConnectedCloudRequest.lists(malformed, provider: provider, account: account, folder: folder))
            malformed = request
            let originalURL = try #require(request.url)
            var parts = try #require(URLComponents(url: originalURL, resolvingAgainstBaseURL: false))
            parts.host = "other.invalid"
            malformed.url = parts.url
            #expect(!ConnectedCloudRequest.lists(malformed, provider: provider, account: account, folder: folder))
            if provider == .googleDrive {
                let url = try #require(request.url)
                parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
                let items = try #require(parts.queryItems)
                for index in items.indices {
                    var changed = items
                    changed[index].value = items[index].name == "fields" ? "nextPageToken" : "0"
                    for bad in [changed, items + [items[index]], Array(items.dropLast())] {
                        parts.queryItems = bad
                        malformed.url = parts.url
                        #expect(!ConnectedCloudRequest.lists(malformed, provider: provider, account: account, folder: folder))
                    }
                }
            } else {
                let data = try #require(request.httpBody)
                let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                for key in object.keys {
                    var changed = object
                    changed[key] = "invalid"
                    malformed = request
                    malformed.httpBody = try JSONSerialization.data(withJSONObject: changed)
                    #expect(!ConnectedCloudRequest.lists(malformed, provider: provider, account: account, folder: folder))
                }
            }
            attempted.append(current)
            switch current {
            case 0: return old
            case 1, 2: throw URLError(.notConnectedToInternet)
            default: return fresh
            }
        }
        try #require(provider == .googleDrive ? adapter is DriveProvider : adapter is DropboxProvider)
        let source = CloudSource(location: root, provider: adapter)
        func load(_ folder: URL) async -> LocationListing {
            await withCheckedContinuation { continuation in
                _ = source.load(folder, expanded: []) { if case .end = $0.part { continuation.resume(returning: $0) } }
            }
        }
        let initial = await load(root)
        #expect(initial.error == nil && initial.items.map(\.name) == [old])
        #expect(source.cached(root)?.map(\.name) == [old])
        step.change { $0 = 1 }
        let failed = await load(root)
        #expect(failed.error != nil)
        #expect(source.cached(root)?.map(\.name) == [old])
        step.change { $0 = 2 }
        let missing = await load(unknown)
        #expect(missing.error != nil && missing.items.isEmpty && source.cached(unknown) == nil)
        step.change { $0 = 3 }
        let resumed = await load(root)
        #expect(resumed.error == nil && resumed.items.map(\.name) == [fresh])
        #expect(source.cached(root)?.map(\.name) == [fresh] && source.cached(unknown) == nil)
        #expect(attempted.value.contains(1) && attempted.value.contains(2))
        #expect(attempted.value.filter { $0 == 3 }.count == 1)
    }

    @Test(arguments: [CloudProvider.googleDrive, .dropbox], ["offline", "corrupt", "revision", "identity", "hash", "size"])
    func concreteCloudPreview(_ provider: CloudProvider, _ fault: String) async throws {
        try await checkCloudPreview(provider, fault: fault, headerFault: false)
    }

    @Test(arguments: ["deleted", "folder", "unknown"])
    func dropboxPreviewType(_ fault: String) async throws {
        try await checkCloudPreview(.dropbox, fault: fault, headerFault: false)
    }

    @Test(arguments: ["revision", "identity", "hash", "size", "deleted", "folder", "unknown"])
    func dropboxPreviewHeader(_ fault: String) async throws {
        try await checkCloudPreview(.dropbox, fault: fault, headerFault: true)
    }

    private func checkCloudPreview(_ provider: CloudProvider, fault: String, headerFault: Bool) async throws {
        let scratch = try Scratch(), id = UUID(), name = UUID().uuidString
        let item =
            provider == .googleDrive
            ? DriveLocation(accountID: id, collection: .folder(name)).url
            : DropboxLocation(accountID: id, itemID: "id:" + name).url
        let expected = Data(UUID().uuidString.utf8)
        let revision = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try #require(name != revision)
        let requests = Locked(0), metadata = Locked(0), injected = Locked(false), stage = Locked(-1)
        let unrelated = UUID().uuidString
        let rejectedInitial = Locked(false)
        let verifiedAfterRetry = Locked(false), rejectedRetry = Locked(false)
        let different = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let checksum =
            provider == .dropbox
            ? DropboxContentHash.hash(expected) : try DriveClient.md5(try scratch.file("original", String(decoding: expected, as: UTF8.self)))
        let adapter = try ConnectedOutageTests.cloudAdapter(item: item, scratch: scratch.url, bytes: expected, revision: revision) {
            request, data, response in
            let phase = stage.value
            if phase == -1 && rejectedInitial.value {
                Issue.record("Initial identity mismatch must stop further dispatch")
                throw URLError(.badServerResponse)
            }
            let media = try #require(
                ConnectedCloudRequest.preview(request, provider: provider, account: id, item: name, revision: revision, size: expected.count))
            if provider == .dropbox && media {
                try #require(metadata.value > 0)
                for incorrect in ["unrelated", name, "id:" + name] {
                    var wrong = request
                    let encoded = try JSONSerialization.data(withJSONObject: ["path": "rev:" + incorrect])
                    wrong.setValue(String(decoding: encoded, as: UTF8.self), forHTTPHeaderField: "Dropbox-API-Arg")
                    #expect(
                        ConnectedCloudRequest.preview(wrong, provider: provider, account: id, item: name, revision: revision, size: expected.count)
                            == nil)
                }
            } else {
                #expect(
                    ConnectedCloudRequest.preview(request, provider: provider, account: id, item: "wrong", revision: revision, size: expected.count)
                        == nil)
            }
            for key in ["Authorization", "Dropbox-API-Path-Root", "X-Goog-Drive-Resource-Keys", "Range"] {
                var swapped = request
                let value = key == "Authorization" ? "Bearer " + ConnectedCloudRequest.fixtureMarker(provider, UUID()) : "wrong"
                swapped.setValue(value, forHTTPHeaderField: key)
                #expect(
                    ConnectedCloudRequest.preview(swapped, provider: provider, account: id, item: name, revision: revision, size: expected.count)
                        == nil)
            }
            var malformed = request
            malformed.setValue(nil, forHTTPHeaderField: "Authorization")
            #expect(
                ConnectedCloudRequest.preview(malformed, provider: provider, account: id, item: name, revision: revision, size: expected.count) == nil
            )
            malformed = request
            malformed.httpMethod = "DELETE"
            #expect(
                ConnectedCloudRequest.preview(malformed, provider: provider, account: id, item: name, revision: revision, size: expected.count) == nil
            )
            malformed = request
            let original = try #require(request.url)
            var components = try #require(URLComponents(url: original, resolvingAgainstBaseURL: false))
            components.host = "other.invalid"
            malformed.url = components.url
            #expect(
                ConnectedCloudRequest.preview(malformed, provider: provider, account: id, item: name, revision: revision, size: expected.count) == nil
            )
            try #require(response.url == request.url)
            let dropbox = provider == .dropbox
            func newMetadata(_ object: [String: Any]) throws -> (Data, HTTPURLResponse) {
                let changed = try JSONSerialization.data(withJSONObject: object)
                var fields = try #require(response.allHeaderFields as? [String: String])
                let key = fields.keys.first { $0.lowercased() == "content-length" } ?? "Content-Length"
                fields[key] = String(changed.count)
                let updated = try #require(HTTPURLResponse(url: original, statusCode: 200, httpVersion: nil, headerFields: fields))
                return (changed, updated)
            }
            let dropboxType = dropbox && ["deleted", "folder", "unknown"].contains(fault)
            let revisionKey = dropbox ? "rev" : "headRevisionId"
            let hashKey = dropbox ? "content_hash" : "md5Checksum"
            let itemID = dropbox ? "id:" + name : name
            if !media || dropbox {
                var raw = data
                if media {
                    let header = try #require(response.value(forHTTPHeaderField: "Dropbox-API-Result"))
                    raw = Data(header.utf8)
                }
                var object = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
                try #require(object["id"] as? String == itemID && object[revisionKey] as? String == revision)
                try #require(object[hashKey] as? String == checksum)
                let size = dropbox ? (object["size"] as? Int) : (object["size"] as? String).flatMap(Int.init)
                try #require(size == expected.count)
                if dropbox {
                    let tag = object[".tag"] as? String
                    try #require(tag == "file" || (media && tag == nil))
                }
                if !media {
                    try #require(response.statusCode == 200)
                    if phase == -1 {
                        if dropboxType { object[".tag"] = fault } else { object["id"] = (dropbox ? "id:" : "") + unrelated }
                        rejectedInitial.change { $0 = true }
                        return try newMetadata(object)
                    }
                    metadata.change { $0 += 1 }
                    if phase == 2 && requests.value == 3 { verifiedAfterRetry.change { $0 = true } }
                }
                let target = phase == 1 ? "revision" : fault
                let injectHere = phase == 0 && headerFault ? media : (!media && requests.value == phase + 1)
                if phase < 2 && injectHere && !["corrupt", "offline"].contains(target) {
                    switch target {
                    case "deleted", "folder", "unknown": object[".tag"] = target
                    case "revision": object[revisionKey] = different
                    case "identity": object["id"] = (dropbox ? "id:" : "") + unrelated
                    case "hash": object[hashKey] = (checksum.hasPrefix("0") ? "1" : "0") + String(checksum.dropFirst())
                    case "size":
                        if dropbox { object["size"] = expected.count + 1 } else { object["size"] = String(expected.count + 1) }
                    default: throw URLError(.badServerResponse)
                    }
                    let changed = try JSONSerialization.data(withJSONObject: object)
                    if phase == 1 { rejectedRetry.change { $0 = true } } else { injected.change { $0 = true } }
                    if !media { return try newMetadata(object) }
                    try #require(data == expected && response.statusCode == 206)
                    var fields = try #require(response.allHeaderFields as? [String: String])
                    let key = try #require(fields.keys.first { $0.lowercased() == "dropbox-api-result" })
                    fields[key] = String(decoding: changed, as: UTF8.self)
                    let mismatch = try #require(HTTPURLResponse(url: original, statusCode: 206, httpVersion: nil, headerFields: fields))
                    requests.change { $0 += 1 }
                    return (data, mismatch)
                }
                if !media { return (data, response) }
            }
            try #require(data == expected && response.statusCode == (dropbox ? 206 : 200))
            let attempt = requests.change {
                $0 += 1; return $0
            }
            try #require(attempt == phase + 1)
            guard phase == 0 else { return (data, response) }
            if fault == "offline" {
                injected.change { $0 = true }
                throw URLError(.notConnectedToInternet)
            }
            if fault == "corrupt" {
                var corrupted = data
                corrupted[0] ^= 1
                injected.change { $0 = true }
                return (corrupted, response)
            }
            return (data, response)
        }
        let store: CloudOfflineStore
        if provider == .googleDrive {
            let client = try #require((adapter as? DriveProvider)?.client)
            store = try await client.offlineCopies()
        } else {
            let client = try #require((adapter as? DropboxProvider)?.client)
            store = try await client.offlineCopies()
        }
        func hasMetadata(_ rawID: String) -> Bool {
            if let drive = adapter as? DriveProvider { return drive.client?.metadataCache.file(rawID) != nil }
            return (adapter as? DropboxProvider)?.client.metadataCache.file("id:" + rawID) != nil
        }
        try #require(!hasMetadata(name) && !hasMetadata(unrelated))
        await #expect(throws: (any Error).self) { try await adapter.preview(item, thumbnail: false) }
        try #require(rejectedInitial.value && requests.value == 0)
        try #require(!hasMetadata(name) && !hasMetadata(unrelated))
        stage.change { $0 = 0 }
        try #require(await store.snapshot().entries.isEmpty)
        await #expect(throws: (any Error).self) { try await adapter.preview(item, thumbnail: false) }
        try #require(injected.value && requests.value == 1 && metadata.value > 0)
        try #require(!hasMetadata(unrelated))
        try #require(await store.snapshot().entries.isEmpty)
        stage.change { $0 = 1 }
        await #expect(throws: (any Error).self) { try await adapter.preview(item, thumbnail: false) }
        try #require(rejectedRetry.value && requests.value == 2)
        try #require(await store.snapshot().entries.isEmpty)
        let reads = metadata.value
        stage.change { $0 = 2 }
        let output = try await adapter.preview(item, thumbnail: false)
        #expect(try Data(contentsOf: output) == expected)
        #expect(requests.value == 3 && metadata.value > reads && verifiedAfterRetry.value)
        #expect(!hasMetadata(unrelated))
        let snapshot = await store.snapshot()
        let key = provider == .googleDrive ? name : "id:" + name
        let entry = try #require(snapshot.entries[key])
        #expect(snapshot.entries.count == 1 && entry.item.revision == revision)
        let local = try await store.localCopy(entry.item.ref, revision: revision)
        #expect(local == output)
    }

    @Test(arguments: ["smb", "nfs", "webdavs"], ["source", "destination"])
    func queuedSharePathMustRemainContained(_ scheme: String, _ side: String) async throws {
        for phase in ["direct", "traversal", "queued", "publication", "removal", "recovery", "valid"] {
            let scratch = try Scratch(), ui = ScriptedUI()
            let controller = makeController(ui)
            let root = try scratch.folder("share"), local = try scratch.folder("local")
            let inside = try scratch.folder("share/inside"), outside = try scratch.folder("share-other")
            let saved = scratch.path("share/saved")
            let sourceSide = side == "source"
            let name = "entry.txt"
            _ = try scratch.file(sourceSide ? "share/inside/entry.txt" : "local/entry.txt", "original")
            if sourceSide { _ = try scratch.file("share-other/entry.txt", "untouched") }
            let remote = try #require(URL(string: scheme + "://test.invalid/share"))
            let rootPath = root.standardizedFileURL.path
            controller.volumeRoots = { [] }
            controller.mountIdentity = { path in path.standardizedFileURL.path == rootPath ? "A" : nil }
            controller.journals = JournalStore(folder: scratch.path("records"))
            controller.transferStages = TransferStageJournal(folder: scratch.path("stages"))
            controller.rememberShare(remote, at: root)
            let fired = Locked(false)
            let swap: @Sendable () throws -> Void = {
                try FileManager.default.moveItem(at: inside, to: saved)
                try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: outside)
                fired.change { $0 = true }
            }
            if phase == "direct" { try swap() }
            controller.beforeShareCheck = { stage in
                guard ["queued", "publication", "removal"].contains(phase), stage == phase, !fired.value else { return }
                do { try swap() } catch { Issue.record(error) }
            }
            let folder = phase == "traversal" ? root.appendingPathComponent("../share-other", isDirectory: true) : inside
            let source = (sourceSide ? folder : local).appendingPathComponent(name)
            let destination = sourceSide ? local : folder
            let effects = Locked<[String]>([])
            controller.observeShareEffect = { effect, from, to in
                effects.append(effect)
                #expect(from.path == source.path && to.path == destination.appendingPathComponent(name).path)
            }
            let receipts: [URL]
            let fresh = makeController(ui)
            fresh.volumeRoots = { [] }
            fresh.mountIdentity = controller.mountIdentity
            fresh.observeShareEffect = controller.observeShareEffect
            fresh.transferStages = TransferStageJournal(folder: scratch.path("stages"))
            fresh.driveJournals = DriveMutationJournal(folder: scratch.path("drive"))
            if phase == "recovery" {
                let job = controller.shareJournal(.move, sources: [source], destination: destination)
                controller.journals.save(job)
                fresh.journals = JournalStore(folder: scratch.path("records"))
                let persisted = try #require(fresh.journals.all().first)
                try #require(persisted == job)
                let live = try #require(fresh.shareRecoveryPlan(persisted))
                try #require(live.canResume && !live.isDeferred)
                try swap()
                receipts = await withCheckedContinuation { c in
                    fresh.recover(live, window: nil) { c.resume(returning: $0) }
                }
                #expect(JournalStore(folder: scratch.path("records")).all() == [job])
            } else {
                receipts = try await controller.perform(.move, [source], to: destination)
            }
            #expect(fired.value == (phase != "valid" && phase != "traversal"))
            let actual = fired.value ? saved : inside
            if phase == "valid" {
                #expect(effects.value == ["transfer", "publication", "removal"])
                #expect(receipts.count == 1 && !FileManager.default.fileExists(atPath: source.path))
                #expect(try Data(contentsOf: destination.appendingPathComponent(name)) == Data("original".utf8))
            } else {
                #expect(receipts.isEmpty)
                let permitted = phase == "removal" ? ["transfer", "publication"] : phase == "publication" ? ["transfer"] : []
                #expect(effects.value == permitted)
                if ["publication", "removal", "recovery"].contains(phase) {
                    fresh.journals = JournalStore(folder: scratch.path("records"))
                    let retained = try #require(fresh.journals.all().first)
                    #expect(retained.items.map(\.source) == [source] && retained.destination == destination)
                    let deferred = try #require(fresh.shareRecoveryPlan(retained))
                    #expect(!deferred.canResume && deferred.isDeferred)
                    #expect(JournalStore(folder: scratch.path("records")).all() == [retained])
                    #expect(effects.value == permitted)
                }
                let preserved = sourceSide ? actual : local
                #expect(try Data(contentsOf: preserved.appendingPathComponent(name)) == Data("original".utf8))
                let published = (sourceSide ? local : actual).appendingPathComponent(name)
                if phase == "removal" {
                    #expect(try Data(contentsOf: published) == Data("original".utf8))
                } else {
                    #expect(!FileManager.default.fileExists(atPath: published.path))
                }
            }
            let outsideNames = try FileManager.default.contentsOfDirectory(atPath: outside.path)
            #expect(outsideNames == (sourceSide ? [name] : []))
            if sourceSide { #expect(scratch.read("share-other/entry.txt") == "untouched") }
        }
    }

    @Test(arguments: ["smb", "nfs", "webdavs"])
    func registeredShareDoesNotFollowEscapingDestinations(_ scheme: String) async throws {
        let scratch = try Scratch(), controller = makeController(ScriptedUI())
        let root = try scratch.folder("share"), local = try scratch.folder("share/inside")
        let outside = try scratch.folder("share-other"), link = scratch.path("share/link")
        let file = try scratch.file("src/file", "original")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let remote = try #require(URL(string: scheme + "://test.invalid/share"))
        controller.volumeRoots = { [] }
        controller.mountIdentity = { path in path.standardizedFileURL.path == root.standardizedFileURL.path ? "A" : nil }
        controller.journals = JournalStore(folder: scratch.path("records"))
        controller.rememberShare(remote, at: root)
        for destination in [link, root.appendingPathComponent("../share-other", isDirectory: true)] {
            let receipts = try await controller.perform(.move, [file], to: destination)
            #expect(receipts.isEmpty)
            try #require(scratch.read("src/file") == "original")
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        }
        let receipts = try await controller.perform(.copy, [file], to: local)
        #expect(receipts.count == 1 && scratch.read("share/inside/file") == "original")
    }

    @Test func nestedShareRetainsTheMountedRoot() async throws {
        let scratch = try Scratch(), ui = ScriptedUI(), root = try scratch.folder("share")
        let nested = try scratch.folder("share/one")
        let other = try scratch.folder("share/two")
        let file = try scratch.file("src/file", "keep")
        let controller = makeController(ui)
        controller.volumeRoots = { [] }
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
        controller.rememberShare(URL(string: "smb://test.invalid/share/one")!, at: nested, volumeRoot: root)
        identity.change { $0 = "B" }
        let results = try await controller.perform(.move, [file], to: other)
        #expect(results.isEmpty && scratch.read("src/file") == "keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }
}
#endif

#if M10_OUTAGES
extension ConnectedMatrixTests {
    nonisolated private static func matchesS3(_ request: URLRequest, _ location: S3Location, method: String, key: String = "", listing: Bool = false)
        -> Bool
    {
        guard let url = request.url, let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
            request.httpMethod == method, request.httpBody == nil, request.httpBodyStream == nil,
            request.value(forHTTPHeaderField: "Authorization") == nil,
            c.scheme == "https", c.percentEncodedHost == location.endpoint.host, c.port == location.endpoint.port,
            c.user == nil, c.password == nil, c.fragment == nil,
            c.percentEncodedPath == "/" + location.bucket + "/" + key
        else { return false }
        if !listing { return (c.percentEncodedQuery ?? "").isEmpty }
        let expected = ["list-type": "2", "prefix": location.key, "encoding-type": "url", "delimiter": "/"]
        guard method == "GET", let items = c.queryItems, items.count == expected.count,
            Set(items.map(\.name)) == Set(expected.keys)
        else { return false }
        return items.allSatisfy { $0.value == expected[$0.name] }
    }

    @Test func s3RequestIdentityControls() throws {
        let location = S3Location(bucket: "fixture", endpoint: URL(string: "https://example.invalid"), accountID: UUID())
        for method in ["HEAD", "GET"] {
            for origin in [
                "https://example.invalid/fixture/", "https://other.invalid/fixture/", "https://example.invalid/wrong/",
                "https://example.invalid/fixture/folder/", "https://example.invalid:8000/fixture/", "http://example.invalid/fixture/",
            ] {
                let correct = origin == "https://example.invalid/fixture/"
                var request = URLRequest(url: try #require(URL(string: origin + "file.txt")))
                request.httpMethod = method
                #expect(Self.matchesS3(request, location, method: method, key: "file.txt") == correct)
                for query in ["list-type=2", "list-type=20", "list-type=2&list-type=2", "missing=2"] {
                    request.url = URL(string: origin + "?" + query + "&prefix=&encoding-type=url&delimiter=%2F")
                    let valid = correct && method == "GET" && query == "list-type=2"
                    #expect(Self.matchesS3(request, location, method: "GET", listing: true) == valid)
                }
            }
        }
    }

    @Test(arguments: ["valid", "revision", "malformed", "ignored", "status", "missing", "short"])
    func immutableS3Download(_ scenario: String) async throws {
        let scratch = try Scratch(), destination = try scratch.folder("destination")
        let location = S3Location(bucket: "fixture", endpoint: URL(string: "https://example.invalid"), accountID: UUID())
        let bytes = Data(UUID().uuidString.utf8)
        let name = UUID().uuidString + ".txt"
        let calls = Locked<[String]>([])
        let provider = try ConnectedOutageTests.s3Adapter(location: location, directory: scratch.path("records")) { request in
            let url = try #require(request.url)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            var status = 200
            var body = Data()
            var headers = ["ETag": "\"first\"", "Content-Length": String(bytes.count)]
            if request.httpMethod == "HEAD" {
                try #require(Self.matchesS3(request, location, method: "HEAD", key: name))
                calls.append("head")
                if scenario == "revision" && calls.value.contains("range") { headers["ETag"] = "\"second\"" }
            } else if Self.matchesS3(request, location, method: "GET", listing: true) {
                calls.append("list")
                if calls.value.count == 1 { throw URLError(.notConnectedToInternet) }
                body = Data(
                    "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>\(name)</Key><Size>\(bytes.count)</Size><ETag>\"first\"</ETag></Contents></ListBucketResult>"
                        .utf8)
                headers = ["Content-Length": String(body.count)]
            } else {
                try #require(Self.matchesS3(request, location, method: "GET", key: name))
                try #require(request.value(forHTTPHeaderField: "If-Match") == "\"first\"")
                try #require(request.value(forHTTPHeaderField: "Range") == "bytes=0-\(bytes.count - 1)")
                try #require(calls.value.last == "head")
                calls.append("range")
                status = 206
                headers["Content-Range"] = "bytes 0-\(bytes.count - 1)/\(bytes.count)"
                body = bytes
                switch scenario {
                case "malformed": headers["Content-Range"] = "bytes 1-\(bytes.count)/\(bytes.count)"
                case "status": status = 200
                case "ignored": status = 200; headers.removeValue(forKey: "Content-Range")
                case "missing": headers.removeValue(forKey: "Content-Range")
                case "short": body = Data(bytes.dropLast())
                default: break
                }
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            return (body, response)
        }
        try await offThePool {
            #expect(throws: (any Error).self) { try provider.list(location.url) }
            let item = try #require(try provider.list(location.url).first)
            #expect(item.name == name && item.size == Int64(bytes.count))
            try #require(S3Location(url: item.url) == location.replacingKey(name))
            for wrong in [
                S3Location(bucket: "fixture", key: name, endpoint: URL(string: "https://other.invalid"), accountID: location.accountID),
                S3Location(bucket: "wrong", key: name, endpoint: location.endpoint, accountID: location.accountID),
                S3Location(bucket: "fixture", key: name, endpoint: location.endpoint, accountID: UUID()),
                S3Location(bucket: "fixture", key: name, endpoint: location.endpoint, region: "us-west-2", accountID: location.accountID),
            ] {
                #expect(throws: (any Error).self) { try provider.download(wrong.url, into: destination) }
                #expect(calls.value == ["list", "list"])
                #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            }
            if scenario != "valid" {
                #expect(throws: (any Error).self) { try provider.download(item.url, into: destination) }
                #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            } else {
                let result = try provider.download(item.url, into: destination)
                #expect(try Data(contentsOf: result) == bytes)
            }
        }
        #expect(calls.value.prefix(2) == ["list", "list"])
        #expect(calls.value.contains("range"))
        if ["valid", "revision"].contains(scenario) {
            #expect(calls.value.suffix(2) == ["range", "head"])
        }
    }
}
#endif

#if M10_OUTAGES
struct DropboxMoveRestartTests {
    private struct RestartMarkers: CloudCredentialStore {
        let session: UUID
        let marker: URL
        private let memory = MemoryCredentials()
        init(session: UUID, marker: URL) { self.session = session; self.marker = marker }
        func read(clientID: String, accountID: UUID) throws -> String? {
            guard clientID == "fixture.upload-session", accountID == session else {
                return try memory.read(clientID: clientID, accountID: accountID)
            }
            return try Data(contentsOf: marker) == Data(session.uuidString.utf8) ? "fixture" : nil
        }
        func save(_ token: String, clientID: String, accountID: UUID) throws {
            guard clientID == "fixture.upload-session", accountID == session else {
                return try memory.save(token, clientID: clientID, accountID: accountID)
            }
            try #require(token == "fixture")
            try Data(session.uuidString.utf8).write(to: marker, options: .withoutOverwriting)
        }
        func remove(clientID: String, accountID: UUID) throws {
            guard clientID == "fixture.upload-session", accountID == session else {
                return try memory.remove(clientID: clientID, accountID: accountID)
            }
            try FileManager.default.removeItem(at: marker)
        }
    }

    @Test func recoveredUploadMustBelongToMove() async throws {
        try await offThePool { try Self.runRecovery() }
    }

    private static func runRecovery() throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["M10_RESTART_DIRECTORY"]), isDirectory: true)
        let account = try #require(UUID(uuidString: env["M10_ACCOUNT"] ?? ""))
        let batch = try #require(UUID(uuidString: env["M10_BATCH"] ?? ""))
        let scenario = try #require(env["M10_MOVE_VARIANT"])
        let overwrite = scenario.hasPrefix("Overwrite")
        let selection = overwrite ? String(scenario.dropFirst("Overwrite".count)) : scenario
        let validFirst = selection.hasSuffix("ValidFirst")
        let mixed = validFirst || selection.hasSuffix("ValidLast")
        let mode = mixed ? String(selection.dropLast(validFirst ? "ValidFirst".count : "ValidLast".count)) : selection
        let throughRun = mode.hasPrefix("RunKnown")
        let name = throughRun ? String(mode.dropFirst("Run".count)) : mode
        let parentFaults = ["KnownParentOperation", "KnownParentKind", "KnownParentSource", "KnownParentDestination", "KnownParentLevel"]
        if throughRun { try #require(parentFaults.contains(name) || ["KnownValid", "KnownWrongBatch", "KnownMissingBatch"].contains(name)) }
        let alternateBase = name.hasPrefix("Alternate")
        let variant = alternateBase ? String(name.dropFirst("Alternate".count)) : name
        try #require(!variant.hasPrefix("Overwrite") && !variant.hasPrefix("Alternate"))
        let phase = try #require(env["M10_MOVE_PHASE"])
        let staged = env["M10_MOVE_SOURCE"] == "staged"
        let sameAccount = env["M10_MOVE_SOURCE"] == "native"
        let invalidBatch = variant == "KnownWrongBatch" || variant == "KnownMissingBatch"
        let invalidParent = invalidBatch || parentFaults.contains(variant)
        if mixed { try #require(throughRun && invalidParent) }
        let scopedNative = variant.hasPrefix("ScopedNative")
        let scopedStage = variant.hasPrefix("ScopedStage")
        if alternateBase { try #require(scopedNative || scopedStage) }
        if overwrite && alternateBase { try #require(staged && scopedStage) }
        let differentNamespace = variant == "CrossNamespace" || scopedStage
        let targetNamespace = differentNamespace || scopedNative ? "222" : nil
        let baseNamespace = alternateBase ? "111" : scopedNative ? "222" : nil
        let sourceNamespace = alternateBase && scopedStage ? "444" : nil
        let matchesScope: @Sendable (String?, String?) -> Bool = { header, expected in
            guard let expected else { return header == nil }
            guard let header, let values = try? JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: String] else {
                return false
            }
            return values == [".tag": "namespace_id", "namespace_id": expected]
        }
        if targetNamespace != nil {
            for bad in [
                nil, "", "invalid", #"{"namespace_id":"222"}"#, #"{".tag":"root","namespace_id":"222"}"#,
                #"{".tag":"namespace_id","namespace_id":"333"}"#,
            ] as [String?] {
                #expect(!matchesScope(bad, targetNamespace))
            }
        }
        let replacing = overwrite || variant.hasPrefix("Replace")
        let mutation = sameAccount || variant.hasPrefix("MoveV2")
        let operation = try #require(UUID(uuidString: env["M10_MOVE_PARENT"] ?? ""))
        let child = try #require(UUID(uuidString: env["M10_MOVE_CHILD"] ?? ""))
        let bytes = Data(batch.uuidString.utf8)
        let nestedTargetLink = variant.hasPrefix("HardLinkNested")
        let nested = variant.hasPrefix("Nested") || variant.hasSuffix("Parent") || nestedTargetLink
        let selected = DropboxItem(id: "id:folder", name: "Selected", tag: "folder", path: "/Docs/Selected")
        let folder = DropboxLocation(accountID: account, itemID: nested ? selected.id : "", namespaceID: targetNamespace).url
        let folderReads = Locked(0)
        let filename = nested || variant.hasPrefix("Mixed") ? "Source.TXT" : "source.txt"
        let path =
            nested
            ? (variant == "NestedSibling" ? "/Docs/Selected-other/Source.TXT" : "/Docs/Selected/Source.TXT")
            : variant == "Path" ? "/elsewhere/source.txt" : "/" + filename
        let corruptCase: @Sendable (DropboxItem, String, String) -> DropboxItem = { original, point, prefix in
            var value = original
            let components = (original.pathDisplay ?? "").split(separator: "/").map(String.init)
            for index in components.indices {
                let key = prefix + point + String(index)
                if variant == key + "Display" {
                    var path = components
                    path[index] = path[index].lowercased()
                    value.pathDisplay = "/" + path.joined(separator: "/")
                }
                if variant == key + "Lower" {
                    var path = components.map { $0.lowercased() }
                    path[index] = components[index]
                    value.pathLower = "/" + path.joined(separator: "/")
                }
            }
            return value
        }
        let altered = Data(bytes.map { $0 ^ 1 })
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let stagedBytes = variant == "UnrelatedStage" ? altered : bytes
        let content = variant == "Bytes" ? altered : stagedBytes
        let result = DropboxItem(
            id: mutation && variant != "MoveV2WrongID" ? "id:source" : "id:completed",
            name: filename, path: path, rev: mutation ? "old" : "new",
            size: Int64(content.count), contentHash: DropboxContentHash.hash(content))
        let requests = Locked<[String]>([])
        let base = URL(string: "https://fixture.invalid")!
        let config = DropboxConfiguration(
            appKey: "fixture", loopbackPort: 0, authorizationURL: base,
            tokenURL: base.appendingPathComponent("token"), apiURL: base,
            contentURL: base, notifyURL: base)
        let independent = try #require(UUID(uuidString: env["M10_MOVE_ORIGIN"] ?? ""))
        let originalAccount = scopedStage ? account : independent
        let origin = DropboxItem(
            id: "id:source", name: filename, path: "/prior/" + filename, rev: "old",
            size: Int64(bytes.count), contentHash: DropboxContentHash.hash(bytes))
        let remote = DropboxLocation(accountID: originalAccount, itemID: origin.id, namespaceID: sourceNamespace).url
        let control = JobControl()
        let journals = Locked<[URL: Data]>([:])
        let removals = Locked(0)
        let originReads = Locked(0)
        let remoteBytes = Locked<Data?>(bytes)
        let stagedFile = Locked<URL?>(nil)
        let externalLink = root.appendingPathComponent("separate-hard-link")
        let createAlias: @Sendable (URL) throws -> Void = { file in
            let original = try #require(JobJournal.Fingerprint(file))
            try FileManager.default.linkItem(at: file, to: externalLink)
            try #require(JobJournal.Fingerprint(file) == original && JobJournal.Fingerprint(externalLink) == original)
            let links = try FileManager.default.attributesOfItem(atPath: file.path)[.referenceCount] as? NSNumber
            try #require(links?.intValue == 2)
        }
        let changeBytes: @Sendable (URL) throws -> Void = { url in
            let original = try #require(JobJournal.Fingerprint(url))
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: altered)
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
            try #require(JobJournal.Fingerprint(url) == original)
        }
        let readCounts: @Sendable () -> [Int] = { [originReads.value, folderReads.value, requests.value.count] }
        let stopped = Locked<[Int]?>(nil)
        let changedIdentity = Locked<JobJournal.Fingerprint?>(nil)
        let changeIdentity: @Sendable (URL, Bool) throws -> Void = { url, replace in
            let before = try #require(JobJournal.Fingerprint(url))
            if replace { try bytes.write(to: url, options: .atomic) }
            let date = replace ? stamp : stamp.addingTimeInterval(60)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            let after = try #require(JobJournal.Fingerprint(url))
            try #require(after.size == before.size)
            try #require((after.inode != before.inode) == replace && (after.modified == before.modified) == replace)
            changedIdentity.change { $0 = after }
        }
        // Observe transport entry before parsing or rejecting any request, including OAuth.
        // A distinct retained local move into the same folder must survive a sibling's refusal.
        let goodSource = root.appendingPathComponent("sibling.txt")
        let goodBytes = Data(("valid-" + batch.uuidString).utf8)
        let goodItem = DropboxItem(
            id: "id:valid-sibling", name: "sibling.txt", path: "/sibling.txt", rev: "valid",
            size: Int64(goodBytes.count), contentHash: DropboxContentHash.hash(goodBytes))
        let goodTarget = DropboxLocation(accountID: account, itemID: goodItem.id).url
        // Scoped source requests share the destination transport and must count only once.
        let dispatches = Locked<[String]>([])
        let recordDispatch: @Sendable (URLRequest, Bool) -> Void = { request, originTransport in
            if request.url == config.tokenURL {
                dispatches.append(originTransport ? "source-token" : "target-token")
                return
            }
            let sourceRequest =
                originTransport || (scopedStage && matchesScope(request.value(forHTTPHeaderField: "Dropbox-API-Path-Root"), sourceNamespace))
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let item = body?["path"] as? String
            switch request.url?.path {
            case "/files/delete_v2" where sourceRequest && item == origin.id: dispatches.append("remove")
            case "/files/get_metadata" where sourceRequest && item == origin.id: dispatches.append("source")
            case "/files/get_metadata" where mixed && !sourceRequest && item == goodItem.id: dispatches.append("sibling")
            case "/files/get_metadata" where !sourceRequest && item == selected.id: dispatches.append("parent")
            case "/files/get_metadata" where !sourceRequest && item == result.id: dispatches.append("target")
            default: dispatches.append("unexpected")
            }
        }
        let sourceStart = staged ? [scopedStage ? "target-token" : "source-token", "source"] : []
        let token = scopedStage ? [] : ["target-token"]
        let confirmation = nested ? ["parent", "target"] : ["target"]
        let firstConfirmation = sourceStart + token + confirmation
        let bothConfirmations = firstConfirmation + confirmation
        let successfulDispatches = bothConfirmations + (staged ? ["source", "remove"] : [])
        let verifyBoundary: @Sendable (String) throws -> Void = { boundary in
            for (file, data) in journals.value {
                try #require(try Data(contentsOf: file) == data)
            }
            try #require(removals.value == 0 && remoteBytes.value == bytes)
            if variant == (nestedTargetLink ? "HardLinkNested" : "HardLink") + boundary {
                try createAlias(try #require(stagedFile.value))
            }
            if variant == "Interrupt" + boundary {
                let initial = staged ? 1 : 0
                let expected: [String: [Int]] = [
                    "FirstSource": [1, 0, 0], "Source": [2, 0, 2],
                    "FirstParent": [initial, 1, 0], "Parent": [initial, 2, 1],
                    "FirstTarget": [initial, 0, 1], "Target": [initial, 0, 2],
                ]
                let counts = readCounts()
                try #require(counts == expected[boundary])
                stopped.change { $0 = counts }
                control.interrupt()
            }
            if variant == "Crash" + boundary && env["M10_STAGE"] == "interrupt" {
                try #require(journals.value.count == 2 && requests.value.count == 2)
                _exit(86)
            }
        }
        let sourceResponse: CloudHTTPTransport.Send = { request in
            try #require(!control.isInterrupted && stopped.value == nil)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url == config.tokenURL {
                return (Data(#"{"access_token":"source","token_type":"bearer","expires_in":3600}"#.utf8), response)
            }
            try #require(matchesScope(request.value(forHTTPHeaderField: "Dropbox-API-Path-Root"), sourceNamespace))
            guard url.path == "/files/get_metadata" || url.path == "/files/delete_v2" else {
                Issue.record("Unexpected source dispatch")
                throw URLError(.badServerResponse)
            }
            let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
            #expect(body?["path"] as? String == origin.id)
            if url.path == "/files/delete_v2" {
                removals.change { $0 += 1 }
                try #require(body?["parent_rev"] as? String == origin.rev)
                try #require(requests.value.count == 2 && originReads.value == 2 && remoteBytes.value == bytes)
                remoteBytes.change { $0 = nil }
                return (try JSONEncoder().encode(["metadata": origin]), response)
            }
            let read = originReads.change {
                $0 += 1; return $0
            }
            if read == 1 { try verifyBoundary("FirstSource") }
            if read == 2 {
                #expect(requests.value.count == 2)
                try verifyBoundary("Source")
            }
            if read == 2 && variant == "FinalStage" {
                try changeBytes(try #require(stagedFile.value))
            }
            if read == 2 && ["FinalInode", "FinalTime"].contains(variant) {
                try changeIdentity(try #require(stagedFile.value), variant == "FinalInode")
            }
            var live = origin
            let when = read == 1 ? "OriginFirst" : "OriginFinal"
            if variant == "ChangedOrigin" { live.rev = "changed" }
            if variant.hasPrefix(when) {
                switch variant.dropFirst(when.count) {
                case "Revision": live.rev = "changed"
                case "ID": live.id = "id:changed"
                case "Hash": live.contentHash = DropboxContentHash.hash(altered)
                case "Size": live.size = Int64(bytes.count + 1)
                case "Type": live.tag = "folder"
                case "Deleted": live.tag = "deleted"
                case "MissingHash": live.contentHash = nil
                case "MissingRevision": live.rev = nil
                case "MissingSize": live.size = nil
                default: Issue.record("Invalid source variant")
                }
            }
            return (try JSONEncoder().encode(live), response)
        }
        let originHTTP = CloudHTTPTransport(send: { request in
            recordDispatch(request, true)
            return try await sourceResponse(request)
        })
        let sourceMemory = MemoryCredentials()
        try sourceMemory.save("fixture", clientID: config.appKey, accountID: originalAccount)
        let sourceTokens = DropboxTokens.session(configuration: config, accountID: originalAccount, credentials: sourceMemory, http: originHTTP)
        let originClient = DropboxClient(
            accountID: originalAccount, configuration: config, tokens: sourceTokens,
            namespaceID: sourceNamespace, directory: scopedStage ? root : root.appendingPathComponent("origin"), http: originHTTP)
        let sourceProvider = DropboxProvider(client: originClient)
        let sourceJournal = try sourceProvider.transferJournal(remote)
        let owned = sourceJournal.folder.appendingPathComponent("Sources").appendingPathComponent(operation.uuidString)
        let sibling = owned.deletingLastPathComponent().appendingPathComponent(child.uuidString)
        let directory: URL
        switch variant {
        case "SiblingStage": directory = sibling
        case "NestedStage": directory = owned.appendingPathComponent("nested")
        case "Unowned": directory = root
        default: directory = staged ? owned : root
        }
        let file = directory.appendingPathComponent(filename)
        let linkName = "../" + String(batch.uuidString.prefix(bytes.count - 3))
        let linkTarget = owned.deletingLastPathComponent().appendingPathComponent(String(linkName.dropFirst(3)))
        if staged { stagedFile.change { $0 = file } }
        let source =
            sameAccount ? DropboxLocation(accountID: account, itemID: origin.id, namespaceID: scopedNative ? "222" : nil).url : staged ? remote : file
        let http = CloudHTTPTransport(send: { request in
            recordDispatch(request, false)
            try #require(!control.isInterrupted && stopped.value == nil)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url == config.tokenURL {
                return (Data(#"{"access_token":"fixture","token_type":"bearer","expires_in":3600}"#.utf8), response)
            }
            let header = request.value(forHTTPHeaderField: "Dropbox-API-Path-Root")
            if scopedStage && matchesScope(header, sourceNamespace) { return try await sourceResponse(request) }
            guard url.path == "/files/get_metadata" else {
                Issue.record("Unexpected dispatch")
                throw URLError(.badServerResponse)
            }
            let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
            let itemID = try #require(body?["path"] as? String)
            if variant == "CrossNamespace" && header == nil {
                try #require(itemID == origin.id)
                return (try JSONEncoder().encode(origin), response)
            }
            try #require(matchesScope(header, targetNamespace))
            if mixed && itemID == goodItem.id {
                try verifyBoundary("Sibling")
                try #require(try Data(contentsOf: goodSource) == goodBytes)
                return (try JSONEncoder().encode(goodItem), response)
            }
            if nested && itemID == selected.id {
                let read = folderReads.change {
                    $0 += 1; return $0
                }
                try verifyBoundary(read == 1 ? "FirstParent" : "Parent")
                var parent = selected
                let prefix = read == 1 ? "NestedFirst" : "NestedLate"
                if variant.hasPrefix(prefix) {
                    switch variant.dropFirst(prefix.count) {
                    case "CaseLower": parent.pathLower = selected.pathDisplay
                    case "CaseDisplay": parent.pathDisplay = selected.pathLower
                    case "ID": parent.id = "id:other-folder"
                    case "Type": parent.tag = "file"
                    case "Deleted": parent.tag = "deleted"
                    case "MissingLower": parent.pathLower = nil
                    case "MissingDisplay": parent.pathDisplay = nil
                    case "Lower": parent.pathLower = "/archive/selected"
                    case "Display": parent.pathDisplay = "/archive/selected"
                    case "Path":
                        parent.pathDisplay = "/archive/selected"
                        parent.pathLower = "/archive/selected"
                    default: Issue.record("Invalid folder variant")
                    }
                }
                let checked = corruptCase(parent, read == 1 ? "First" : "Final", "NestedParentPart")
                return (try JSONEncoder().encode(checked), response)
            }
            requests.append(url.path)
            try verifyBoundary(requests.value.count == 1 ? "FirstTarget" : "Target")
            let expectedOther = itemID == "id:other" && ["WrongResult", "WrongReceipt", "BadResultID"].contains(variant)
            let expectedID = itemID == result.id || (sameAccount && itemID == origin.id) || expectedOther
            #expect(expectedID)
            if variant == "LateSource", requests.value.count == 2 { try changeBytes(file) }
            if requests.value.count == 2 && ["LateInode", "LateTime"].contains(variant) {
                try changeIdentity(file, variant == "LateInode")
            }
            var fresh = result
            if variant != "BadResultID" { fresh.id = itemID }
            let change: String
            if variant.hasPrefix("Fresh") || (variant.hasPrefix("First") && requests.value.count == 1) {
                change = String(variant.dropFirst(5))
            } else if variant.hasPrefix("Late") && requests.value.count == 2 {
                change = String(variant.dropFirst(4))
            } else {
                change = ""
            }
            let point = requests.value.count == 1 ? "First" : "Final"
            if ["MixedLower", "Mixed" + point + "Lower", "NestedTarget" + point + "Lower"].contains(variant) {
                fresh.pathLower = path
            }
            if ["MixedDisplay", "Mixed" + point + "Display", "NestedTarget" + point + "Display"].contains(variant) {
                fresh.pathDisplay = path.lowercased()
            }
            switch change {
            case "Revision": fresh.rev = "changed"
            case "ID": fresh.id = "id:different"
            case "Bytes": fresh.contentHash = DropboxContentHash.hash(altered)
            case "Size": fresh.size = Int64(bytes.count + 1)
            case "Type": fresh.tag = "folder"
            case "Deleted": fresh.tag = "deleted"
            case "MissingHash": fresh.contentHash = nil
            case "MissingRevision": fresh.rev = nil
            case "MissingSize": fresh.size = nil
            case "MissingLower": fresh.pathLower = nil
            case "MissingDisplay": fresh.pathDisplay = nil
            case "Lower": fresh.pathLower = "/elsewhere/source.txt"
            case "Display": fresh.pathDisplay = "/elsewhere/source.txt"
            case "Name": fresh.name = "renamed.txt"
            case "Path":
                fresh.pathDisplay = "/elsewhere/source.txt"
                fresh.pathLower = "/elsewhere/source.txt"
            case "Renamed":
                fresh.name = "renamed.txt"
                fresh.pathDisplay = "/renamed.txt"
                fresh.pathLower = "/renamed.txt"
            default: break
            }
            return (try JSONEncoder().encode(corruptCase(fresh, point, "NestedPart")), response)
        })
        let memory = RestartMarkers(session: child, marker: root.appendingPathComponent("synthetic-session-marker"))
        try memory.save("fixture", clientID: config.appKey, accountID: account)
        let tokens = DropboxTokens.session(configuration: config, accountID: account, credentials: memory, http: http)
        let client = DropboxClient(
            accountID: account, configuration: config, tokens: tokens,
            namespaceID: baseNamespace, directory: root, http: http)
        let provider = DropboxProvider(client: client)
        if differentNamespace || alternateBase { provider.setActive(false) }
        let targetClient = try provider.scoped(folder)
        let journal = try staged ? sourceJournal : provider.transferJournal(sameAccount ? source : folder)
        let goodJournal = mixed ? try provider.transferJournal(folder) : journal
        if alternateBase {
            let from = try provider.scoped(source)
            try #require(from.namespaceID != client.namespaceID && targetClient.namespaceID != client.namespaceID)
            try #require(from.namespaceID == (scopedNative ? targetNamespace : sourceNamespace))
            try #require(from.accountID == targetClient.accountID && targetClient.namespaceID == targetNamespace)
        }
        if differentNamespace {
            try #require(client.accountID == targetClient.accountID && client.namespaceID != targetClient.namespaceID)
            try #require(try provider.transferAccount(source) != provider.transferAccount(folder))
        }
        let target = DropboxLocation(accountID: account, itemID: result.id, namespaceID: targetNamespace).url
        let childFile = targetClient.journal.folder.appendingPathComponent(child.uuidString + ".json")
        let parentFile = journal.folder.appendingPathComponent(operation.uuidString + ".json")
        let wrongOperation = variant == "KnownParentOperation"
        let otherFile = root.appendingPathComponent("unrelated.txt")
        let validIDFile = root.appendingPathComponent("valid-operation")
        if env["M10_STAGE"] == "seed" {
            if variant == "LinkedSources" {
                let other = root.appendingPathComponent("separate")
                try FileManager.default.createDirectory(at: other.appendingPathComponent(operation.uuidString), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: sourceJournal.folder, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: owned.deletingLastPathComponent(), withDestinationURL: other)
            } else if variant == "LinkedStage" {
                try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: owned, withDestinationURL: sibling)
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            if variant == "LinkedFile" {
                try stagedBytes.write(to: linkTarget)
                try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: linkName)
                try #require(try Data(contentsOf: file) == stagedBytes)
            } else {
                try stagedBytes.write(to: file)
                try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
            }
            let original = try #require(JobJournal.Fingerprint(file))
            if variant == "HardLinkSeed" { try createAlias(file) }
            var upload = DropboxOperation(operationID: child, kind: "upload", path: path)
            upload.phase = "done"
            if replacing { upload.revision = "prior" }
            if variant == "CreateRevision" || variant == "ReplaceWrongChild" { upload.revision = "other" }
            if variant == "ReplaceEmpty" { upload.revision = "" }
            if variant == "ReplaceMissingBoth" { upload.revision = nil }
            if variant == "ReplaceMissingChild" { upload.revision = nil }
            upload.hasSession = true
            upload.localURL = file
            upload.total = Int64(bytes.count)
            upload.offset = upload.total
            upload.fingerprint = original
            if variant == "MissingFingerprint" { upload.fingerprint = nil }
            if variant == "WrongFingerprint" { upload.fingerprint?.inode ^= 1 }
            upload.hash = result.contentHash
            upload.result = result
            if variant == "MissingSession" { upload.hasSession = false }
            if variant == "ShortOffset" { upload.offset -= 1 }
            if variant == "Proposal" { upload.proposedOffset = upload.total }
            if variant == "WrongTotal" { upload.total += 1; upload.offset = upload.total }
            if mutation {
                upload = DropboxOperation(operationID: child, kind: "files/move_v2", path: origin.id)
                upload.destination = path
                upload.revision = origin.rev
                upload.phase = "done"
                upload.result = result
                if variant == "MoveV2MissingRevision" { upload.revision = nil }
                if variant == "MoveV2MissingTarget" { upload.destination = nil }
                if variant == "MoveV2WrongSource" { upload.path = "id:other" }
                if variant == "MoveV2WrongRevision" { upload.revision = "other" }
                if variant == "MoveV2WrongTarget" { upload.destination = "/other/source.txt" }
                if variant == "MoveV2Copy" { upload.kind = "files/copy_v2" }
                if variant == "MoveV2Pending" { upload.phase = "submitted" }
            }
            if variant == "Contradiction" { upload.rejectionEvidence = "409:path:conflict:file" }
            if variant == "MissingResult" { upload.result = nil }
            if variant == "Folder" { upload.result?.tag = "folder" }
            if variant == "Deleted" { upload.result?.tag = "deleted" }
            if variant == "NoRevision" { upload.result?.rev = nil }
            if variant == "EmptyRevision" { upload.result?.rev = "" }
            if variant == "WrongSize" { upload.result?.size = Int64(bytes.count + 1) }
            if variant == "NoHash" { upload.result?.contentHash = nil }
            if variant == "BadResultHash" { upload.result?.contentHash = DropboxContentHash.hash(altered) }
            if variant == "BadResultRevision" { upload.result?.rev = "unrelated" }
            if variant == "BadResultID" { upload.result?.id = "id:other" }
            if variant == "BadResultPath" {
                upload.result?.pathDisplay = "/other/source.txt"
                upload.result?.pathLower = "/other/source.txt"
            }
            if variant == "MissingLower" { upload.result?.pathLower = nil }
            if variant == "MissingDisplay" { upload.result?.pathDisplay = nil }
            if variant == "MissingSize" { upload.result?.size = nil }
            if variant.hasPrefix("NestedIntent") {
                let changed = corruptCase(result, "Intent", "Nested")
                try #require(changed.pathDisplay != path)
                if mutation { upload.destination = changed.pathDisplay } else { upload.path = try #require(changed.pathDisplay) }
            }
            if variant.hasPrefix("NestedPartSaved") { upload.result = corruptCase(result, "Saved", "NestedPart") }
            if variant == "NestedSavedLower" { upload.result?.pathLower = path }
            if variant == "NestedSavedDisplay" { upload.result?.pathDisplay = path.lowercased() }
            if variant == "MixedSavedLower" { upload.result?.pathLower = path }
            if variant == "MixedSavedDisplay" { upload.result?.pathDisplay = path.lowercased() }
            if variant == "BadLower" { upload.result?.pathLower = "/other/source.txt" }
            if variant == "BadDisplay" { upload.result?.pathDisplay = "/other/source.txt" }
            if variant == "BadName" { upload.result?.name = "other.txt" }
            if variant == "WrongKind" { upload.kind = "download" }
            if variant == "MissingUploadHash" { upload.hash = nil }
            if variant == "MissingUploadURL" { upload.localURL = nil }
            if variant == "WrongHash" { upload.hash = DropboxContentHash.hash(Data()) }
            if variant == "WrongTarget" { upload.path = "/other/source.txt" }
            if variant == "WrongSource" { upload.localURL = root.appendingPathComponent("other.txt") }
            if variant == "WrongPhase" { upload.phase = "uncertain" }
            if variant == "WrongResult" { upload.result?.id = "id:other" }
            if variant == "CancelInvalid" {
                upload.proposedOffset = upload.total
            } else if variant.hasPrefix("Cancel") && variant != "CancelDone" {
                upload.phase = String(variant.dropFirst("Cancel".count)).lowercased()
                upload.result = nil
                if upload.phase == "conflict" { upload.rejectionEvidence = "409:path:conflict:file" }
            }
            try targetClient.journal.save(upload)
            if variant == "Untagged" {
                let url = targetClient.journal.folder.appendingPathComponent(upload.operationID.uuidString + ".json")
                var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                var item = try #require(json["result"] as? [String: Any])
                try #require(item.removeValue(forKey: ".tag") != nil)
                json["result"] = item
                try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
            }
            if variant == "WrongOperation" {
                let url = targetClient.journal.folder.appendingPathComponent(upload.operationID.uuidString + ".json")
                var corrupt = upload
                corrupt.operationID = UUID()
                try JSONEncoder().encode(corrupt).write(to: url, options: .atomic)
            }
            if variant == "AbsentChild" { try FileManager.default.removeItem(at: childFile) }
            if variant == "CorruptChild" { try Data("invalid".utf8).write(to: childFile) }
            var record = CloudTransferRecord(operationID: operation, kind: "move", source: source, destinationFolder: folder)
            var evidence: JobJournal.Fingerprint? = original
            if variant == "MissingParentFingerprint" { evidence = nil }
            if variant == "WrongParentFingerprint" { evidence?.inode ^= 1 }
            if staged {
                record.stagingURL = file
                record.stagingFingerprint = evidence
                record.sourceAccount = try sourceProvider.transferAccount(remote)
                record.sourceRevision = origin.rev
                record.sourceSnapshot = .init(item: originClient.contentSource.remoteItem(origin))
                record.downloadOperationID = UUID()
                if variant == "MissingStageURL" { record.stagingURL = nil }
                if variant == "WrongStageURL" { record.stagingURL = directory.appendingPathComponent("other.txt") }
                if variant == "MissingStage" { try FileManager.default.removeItem(at: file) }
                if variant == "ChangedStage" { try changeBytes(file) }
                if variant == "WrongOrigin" { record.sourceAccount = record.sourceAccount.map { $0 + "-unrelated" } }
                if variant == "MissingSnapshot" { record.sourceSnapshot = nil }
                if variant == "WrongRevision" { record.sourceRevision = "other" }
            } else {
                record.sourceFingerprint = evidence
            }
            record.batchID = variant == "KnownMissingBatch" ? nil : variant == "KnownWrongBatch" ? independent : batch
            record.topLevel = true
            record.name = file.lastPathComponent
            record.destinationAccount = try provider.transferAccount(folder)
            record.childOperationID = upload.operationID
            if !mutation {
                record.dropboxReplacing = replacing
                if replacing {
                    record.dropboxReplacement = target
                    record.dropboxExpectedRevision = "prior"
                }
                if variant == "MissingIntent" || variant == "ReplaceNoIntent" { record.dropboxReplacing = nil }
                if variant == "ReplaceWrongMode" { record.dropboxReplacing = false }
                if variant == "ReplaceNoID" { record.dropboxReplacement = nil }
                if variant == "ReplaceEmpty" { record.dropboxExpectedRevision = "" }
                if variant == "ReplaceMissingBoth" { record.dropboxExpectedRevision = nil }
                if variant == "ReplaceNoRevision" { record.dropboxExpectedRevision = nil }
                if variant == "ReplaceWrongRevision" || variant == "CreateParentRevision" { record.dropboxExpectedRevision = "other" }
                if variant == "ReplaceWrongID" || variant == "CreateParentTarget" {
                    record.dropboxReplacement = DropboxLocation(accountID: account, itemID: "id:other").url
                }
                if variant == "ReplaceWrongAccount" {
                    record.dropboxReplacement = DropboxLocation(accountID: UUID(), itemID: result.id).url
                }
                if variant == "ReplaceWrongNamespace" || variant == "ScopedStageWrongReplacementScope" {
                    record.dropboxReplacement = DropboxLocation(accountID: account, itemID: result.id, namespaceID: "333").url
                }
            }
            record.phase = .transferring
            if phase == "committed" {
                record.phase = .committed
                record.targetURL = target
                record.receipt = .init(url: target, snapshot: .init(item: targetClient.contentSource.remoteItem(result)))
            }
            if mutation {
                record.native = true
                record.stagingURL = nil
                record.stagingFingerprint = nil
                if sameAccount || variant == "MoveV2Equal" || variant == "MoveV2EqualRemoved" {
                    record.sourceAccount = record.destinationAccount
                    record.sourceSnapshot = .init(item: targetClient.contentSource.remoteItem(origin))
                    record.sourceRevision = origin.rev
                }
                if phase == "committed" || variant.hasSuffix("Removed") {
                    record.targetURL = target
                    record.receipt = .init(
                        url: target, snapshot: .init(item: targetClient.contentSource.remoteItem(result)),
                        sourceRemoved: variant != "MoveV2NoRemoval")
                }
                if sameAccount { record.sourceFingerprint = nil }
            }
            if sameAccount {
                if variant == "WrongOrigin" { record.sourceAccount = "unrelated" }
                if variant == "MissingSnapshot" { record.sourceSnapshot = nil }
                if variant == "WrongRevision" { record.sourceRevision = "other" }
            }
            if variant == "SourceAccount" { record.sourceSnapshot?.item.ref.account = "unrelated" }
            if variant == "SourceID" { record.sourceSnapshot?.item.ref.item = "id:unrelated" }
            if variant == "SourceRevision" { record.sourceSnapshot?.item.revision = "changed" }
            if variant == "SourceHash" { record.sourceSnapshot?.item.checksum = .dropbox(DropboxContentHash.hash(altered)) }
            if variant == "MissingSourceHash" { record.sourceSnapshot?.item.checksum = nil }
            if variant == "MissingSourceRevision" { record.sourceSnapshot?.item.revision = nil }
            if variant == "MissingSourceSize" { record.sourceSnapshot?.item.size = nil }
            if variant == "SourceSize" { record.sourceSnapshot?.item.size = Int64(bytes.count + 1) }
            if variant == "SourceType" { record.sourceSnapshot?.item.isFolder = true }
            if variant == "MissingOriginAccount" { record.sourceAccount = nil }
            if variant == "MissingOriginRevision" { record.sourceRevision = nil }
            if variant == "MissingDestinationAccount" { record.destinationAccount = nil }
            if variant == "MissingName" { record.name = nil }
            if variant == "NoChildID" { record.childOperationID = nil }
            if variant == "Native" || variant == "NativeRemoved" || variant == "NativeAccount" {
                record.native = true
                if variant == "NativeAccount" { record.sourceAccount = record.destinationAccount }
                if variant == "NativeRemoved" {
                    record.targetURL = target
                    record.receipt = .init(url: target, snapshot: .init(item: targetClient.contentSource.remoteItem(result)), sourceRemoved: true)
                }
            }
            if variant == "Removed" { record.receipt?.sourceRemoved = true }
            if variant == "NoReceipt" { record.receipt = nil }
            if variant == "NoTarget" { record.targetURL = nil }
            if variant == "OtherTarget" { record.targetURL = DropboxLocation(accountID: account, itemID: "id:other").url }
            if variant == "NoReceiptSnapshot" { record.receipt?.snapshot = nil }
            if variant == "MissingReceiptHash" { record.receipt?.snapshot?.item.checksum = nil }
            if variant == "MissingReceiptRevision" { record.receipt?.snapshot?.item.revision = nil }
            if variant == "MissingReceiptSize" { record.receipt?.snapshot?.item.size = nil }
            if variant == "MissingReceiptParents" { record.receipt?.snapshot?.item.parents = [] }
            if variant == "ReceiptID" { record.receipt?.snapshot?.item.ref.item = "id:other" }
            if variant == "ReceiptAccount" { record.receipt?.snapshot?.item.ref.account = "unrelated" }
            if variant == "ReceiptName" { record.receipt?.snapshot?.item.name = "renamed.txt" }
            if variant == "ReceiptParents" { record.receipt?.snapshot?.item.parents = ["id:other"] }
            if variant == "ReceiptType" { record.receipt?.snapshot?.item.isFolder = true }
            if variant == "ReceiptSize" { record.receipt?.snapshot?.item.size = Int64(bytes.count + 1) }
            if variant == "ReceiptRevision" { record.receipt?.snapshot?.item.revision = "other" }
            if variant == "ReceiptHash" { record.receipt?.snapshot?.item.checksum = .dropbox(DropboxContentHash.hash(altered)) }
            if variant == "WrongAccount" { record.destinationAccount = "dropbox:" + UUID().uuidString.lowercased() + ":home" }
            if variant.hasSuffix("WrongScope") {
                record.destinationAccount = "dropbox:" + account.uuidString.lowercased() + ":333"
            }
            if variant.hasSuffix("WrongSourceScope") || variant.hasSuffix("WrongParentScope") {
                record.sourceAccount = "dropbox:" + account.uuidString.lowercased() + ":333"
            }
            if variant.hasSuffix("WrongSourceScope") || variant.hasSuffix("WrongSnapshotScope") {
                record.sourceSnapshot?.item.ref.account = "dropbox:" + account.uuidString.lowercased() + ":333"
            }
            if variant.hasSuffix("WrongReceiptScope") {
                record.receipt?.url = DropboxLocation(accountID: account, itemID: result.id, namespaceID: "333").url
            }
            if variant.hasSuffix("WrongReceiptSnapshotScope") {
                record.receipt?.snapshot?.item.ref.account = "dropbox:" + account.uuidString.lowercased() + ":333"
            }
            if variant.hasSuffix("WrongTargetScope") {
                record.targetURL = DropboxLocation(accountID: account, itemID: result.id, namespaceID: "333").url
            }
            if variant == "WrongNamespace" { record.destinationAccount = "dropbox:" + account.uuidString.lowercased() + ":other" }
            if variant == "WrongName" { record.name = "renamed.txt" }
            if variant == "WrongReceipt" { record.receipt?.url = DropboxLocation(accountID: account, itemID: "id:other").url }
            // The child is valid. Change one parent field only, keeping the intended batch.
            switch variant {
            case "KnownParentKind": record.kind = "copy"
            case "KnownParentLevel": record.topLevel = false
            case "KnownParentSource":
                if source.isFileURL {
                    try bytes.write(to: otherFile, options: .withoutOverwriting)
                    record.source = otherFile
                } else {
                    record.source = DropboxLocation(accountID: staged ? originalAccount : account, itemID: "id:unrelated").url
                }
            case "KnownParentDestination":
                record.destinationFolder = DropboxLocation(accountID: account, itemID: "id:unrelated-folder").url
            default: break
            }
            try journal.save(record)
            if wrongOperation {
                // Keep the intended filename. CloudJournal.load must reject the embedded foreign ID.
                var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: parentFile)) as? [String: Any])
                try #require(payload["operationID"] as? String == operation.uuidString)
                payload["operationID"] = independent.uuidString
                try JSONSerialization.data(withJSONObject: payload).write(to: parentFile, options: .atomic)
            }
            if mixed {
                try goodBytes.write(to: goodSource, options: .withoutOverwriting)
                let fingerprint = try #require(JobJournal.Fingerprint(goodSource))
                var completed = DropboxOperation(operationID: UUID(), kind: "upload", path: "/sibling.txt")
                completed.phase = "done"
                completed.hasSession = true
                completed.localURL = goodSource
                completed.total = Int64(goodBytes.count)
                completed.offset = completed.total
                completed.fingerprint = fingerprint
                completed.hash = goodItem.contentHash
                completed.result = goodItem
                try targetClient.journal.save(completed)
                var valid = CloudTransferRecord(operationID: UUID(), kind: "move", source: goodSource, destinationFolder: folder)
                valid.batchID = batch
                valid.topLevel = true
                valid.name = goodItem.name
                valid.sourceFingerprint = fingerprint
                valid.destinationAccount = try provider.transferAccount(folder)
                valid.childOperationID = completed.operationID
                valid.dropboxReplacing = false
                valid.phase = .transferring
                if phase == "committed" {
                    valid.phase = .committed
                    valid.targetURL = goodTarget
                    valid.receipt = .init(url: goodTarget, snapshot: .init(item: targetClient.contentSource.remoteItem(goodItem)))
                }
                try goodJournal.save(valid)
                try JSONEncoder().encode(valid.operationID).write(to: validIDFile, options: .withoutOverwriting)
            }
            if variant.hasPrefix("Cancel") {
                try memory.save("fixture", clientID: config.appKey + ".upload-session", accountID: child)
            }
            return
        }
        let parent: CloudTransferRecord
        if wrongOperation {
            parent = try JSONDecoder().decode(CloudTransferRecord.self, from: Data(contentsOf: parentFile))
            try #require(parent.operationID == independent)
            #expect(throws: CloudJournalError.invalidRecord) { _ = try journal.load(operation) }
        } else {
            parent = try #require(journal.all().first { $0.operationID == operation })
        }
        let evidence = variant == "AbsentChild" ? nil : try Data(contentsOf: childFile)
        let files = try FileManager.default.contentsOfDirectory(atPath: targetClient.journal.folder.path).sorted()
        let unreadable = variant == "UnreadableChild"
        if unreadable {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: childFile.path)
            #expect(throws: (any Error).self) { _ = try Data(contentsOf: childFile) }
        }
        let prior = try Data(contentsOf: parentFile)
        journals.change { values in
            values[parentFile] = prior
            if !unreadable { values[childFile] = evidence }
        }
        RemoteFS.use(provider, for: folder)
        if staged && !scopedStage { RemoteFS.use(sourceProvider, for: remote) }
        defer {
            RemoteFS.use(nil, for: folder)
            if staged && !scopedStage { RemoteFS.use(nil, for: remote) }
        }
        let sources = mixed ? (validFirst ? [goodSource, source] : [source, goodSource]) : [source]
        let job = RemoteTransferJob(kind: .move, sources: sources, destination: folder, control: control, rule: .ask, options: .init())
        job.cloudBatchID = batch
        // A corrupt sibling can make all() fail. Resume from the separately retained operation ID.
        let valid = mixed ? try goodJournal.load(JSONDecoder().decode(UUID.self, from: Data(contentsOf: validIDFile))) : nil
        if mixed {
            let siblingRecord = try #require(valid)
            try #require(siblingRecord.operationID != operation && siblingRecord.batchID == batch)
            try #require(siblingRecord.source == goodSource && siblingRecord.destinationFolder == folder && siblingRecord.phase == parent.phase)
            try #require(try Data(contentsOf: goodSource) == goodBytes)
            job.cloudOperations[goodSource] = siblingRecord.operationID
        }
        let inaccessible = variant == "ParentDenied" || variant == "DirectoryDenied" || variant == "KnownDirectoryDenied"
        let unavailable = inaccessible || variant == "ParentGone"
        let denied = variant == "ParentDenied" ? parentFile : journal.folder
        let permissions = variant == "ParentDenied" ? 0o600 : 0o700
        if variant == "ParentGone" { try FileManager.default.removeItem(at: parentFile) }
        if inaccessible {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        }
        defer {
            if inaccessible { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: denied.path) }
        }
        if inaccessible {
            #expect(throws: (any Error).self) { _ = try journal.all() }
            #expect(throws: (any Error).self) { _ = try journal.load(operation) }
        }
        if invalidParent || variant == "KnownValid" {
            try #require((parent.operationID != operation) == wrongOperation)
            try #require((parent.kind != "move") == (variant == "KnownParentKind"))
            try #require((parent.source != source) == (variant == "KnownParentSource"))
            try #require((parent.destinationFolder != folder) == (variant == "KnownParentDestination"))
            try #require(parent.topLevel == (variant != "KnownParentLevel"))
            try #require(parent.childOperationID == child)
            try #require((parent.batchID != job.cloudBatchID) == invalidBatch)
            if invalidBatch { try #require(parent.batchID == (variant == "KnownMissingBatch" ? nil : independent)) }
        }
        if invalidParent {
            job.beforeCloudRecovery = { record in
                #expect(mixed && record.operationID == valid?.operationID && record.batchID == batch && record.source == goodSource)
            }
        }
        let priorNames = invalidParent ? try FileManager.default.contentsOfDirectory(atPath: journal.folder.path).sorted() : []
        var protectedFiles = invalidParent ? [parentFile, childFile, file] : []
        if variant == "KnownParentSource" && source.isFileURL { protectedFiles.append(otherFile) }
        let fingerprints = try protectedFiles.map { url in try #require(JobJournal.Fingerprint(url)) }
        if invalidParent || variant == "ParentGone" || variant == "KnownDirectoryDenied" || variant == "KnownValid" {
            job.cloudOperations[source] = operation
        }
        let replacements = Locked<[CloudTransferRecord.Phase]>([])
        let goodWrites = Locked<[CloudTransferRecord.Phase]>([])
        let observe: (CloudTransferRecord, URL) -> Void = { record, url in
            if let valid, record.operationID == valid.operationID {
                #expect(url == goodJournal.folder.appendingPathComponent(valid.operationID.uuidString + ".json"))
                #expect(record.batchID == batch && record.source == goodSource && record.destinationFolder == folder)
                #expect(record.childOperationID == valid.childOperationID && record.targetURL == goodTarget)
                goodWrites.append(record.phase)
            } else {
                #expect(url == parentFile && record.operationID == operation)
                replacements.append(record.phase)
            }
        }
        journal.observeReplacement = observe
        if goodJournal !== journal { goodJournal.observeReplacement = observe }
        defer {
            journal.observeReplacement = nil
            if goodJournal !== journal { goodJournal.observeReplacement = nil }
        }
        let sessionKey = config.appKey + ".upload-session"
        if variant.hasPrefix("Cancel") {
            try #require(try memory.read(clientID: sessionKey, accountID: child) == "fixture")
            let saved = root.appendingPathComponent("cancelled-evidence")
            let current = [prior, try #require(evidence), try Data(contentsOf: file)]
            if env["M10_STAGE"] == "cancel" {
                let reached = Locked(false)
                job.beforeCloudRecovery = { record in
                    #expect(record.operationID == operation && record.childOperationID == child)
                    reached.change { $0 = true }
                    control.cancel()
                }
                #expect(throws: (any Error).self) { _ = try job.transfer(source, into: folder) }
                try #require(reached.value && control.isCancelled && !control.isInterrupted)
                #expect(replacements.value.isEmpty && job.completed.isEmpty && job.movedItems.isEmpty)
                #expect(try memory.read(clientID: sessionKey, accountID: child) == "fixture")
                #expect(try Data(contentsOf: childFile) == evidence)
                #expect(try Data(contentsOf: parentFile) == prior)
                #expect(try Data(contentsOf: file) == bytes)
                #expect(dispatches.value.isEmpty && requests.value.isEmpty && removals.value == 0 && remoteBytes.value == bytes)
                try JSONEncoder().encode(current).write(to: saved)
                return
            }
            try #require(try JSONDecoder().decode([Data].self, from: Data(contentsOf: saved)) == current)
        }
        // Controller retries enter run() before transfer(). Exercise its inventory and dispatch
        // boundary in a separate process, preserving the direct transfer cases as independent controls.
        if throughRun {
            try #require(job.cloudOperations[source] == operation)
            job.run()
            if invalidParent {
                #expect(job.remaining == [source] && job.failedSources == [source])
                if let valid {
                    #expect(job.results == [goodTarget] && job.completed == [goodSource: goodTarget])
                    #expect(job.movedItems == [goodSource: goodTarget])
                    #expect(!FileManager.default.fileExists(atPath: goodSource.path))
                    let finished = try #require(try goodJournal.load(valid.operationID))
                    #expect(finished.phase == .done && finished.receipt?.url == goodTarget && finished.targetURL == goodTarget)
                    #expect(goodWrites.value.filter { $0 == .sourceRemovalPending }.count == 1)
                    #expect(goodWrites.value.filter { $0 == .done }.count == 1 && goodWrites.value.last == .done)
                } else {
                    #expect(job.results.isEmpty)
                }
                #expect(job.errors.count == 1 && job.firstError != nil)
                #expect(job.failures.count == 1 && job.failures.first?.source == source)
                #expect(job.cloudOperations[source] == operation)
                #expect(job.totals[source] == nil && job.listings.isEmpty)
            } else {
                #expect(job.errors.isEmpty && job.firstError == nil && job.failures.isEmpty)
                #expect(job.failedSources.isEmpty && job.remaining.isEmpty)
                #expect(job.results == [target] && job.completed == [source: target] && job.movedItems == [source: target])
            }
        }
        let afterCrash = variant.hasPrefix("Crash") && env["M10_STAGE"] == "reopen"
        if sameAccount
            && (afterCrash || variant == "KnownValid" || variant == "MixedValid" || variant == "MoveV2Valid" || variant == "NestedValid"
                || variant == "ScopedNativeValid")
        {
            try #require(sameAccount)
            if !throughRun { #expect(try job.transfer(source, into: folder) == target) }
            #expect(dispatches.value == successfulDispatches)
            #expect(requests.value.count == 2 && removals.value == 0)
            if nested { #expect(folderReads.value == 2) }
            let saved = try #require(try journal.load(parent.operationID))
            #expect(saved.phase == .done && saved.receipt?.sourceRemoved == true)
            #expect(saved.targetURL == target && job.completed[source] == target)
            #expect(replacements.value.last == .done && !replacements.value.contains(.sourceRemovalPending))
        } else if afterCrash || variant == "CancelDone" || variant == "KnownValid" || variant == "MixedValid" || variant == "ReplaceValid"
            || variant == "Valid" || variant == "NestedValid" || variant == "ScopedStageValid"
        {
            if !throughRun { #expect(try job.transfer(source, into: folder) == target) }
            #expect(dispatches.value == successfulDispatches)
            if staged {
                #expect(removals.value == 1 && remoteBytes.value == nil)
                #expect(originReads.value == 2)
            } else {
                #expect(!FileManager.default.fileExists(atPath: file.path))
            }
            #expect(requests.value.count == 2)
            if nested { #expect(folderReads.value == 2) }
            #expect(try journal.load(parent.operationID)?.phase == .done)
            #expect(replacements.value.filter { $0 == .sourceRemovalPending }.count == 1 && replacements.value.last == .done)
        } else {
            if !throughRun { #expect(throws: (any Error).self) { _ = try job.transfer(source, into: folder) } }
            if inaccessible { try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: denied.path) }
            if invalidParent {
                if variant == "KnownParentSource" && source.isFileURL { #expect(try Data(contentsOf: otherFile) == bytes) }
                #expect(try FileManager.default.contentsOfDirectory(atPath: journal.folder.path).sorted() == priorNames)
                for (url, fingerprint) in zip(protectedFiles, fingerprints) {
                    #expect(JobJournal.Fingerprint(url) == fingerprint)
                }
            }
            if unavailable || invalidParent {
                #expect(dispatches.value == (mixed ? ["target-token", "sibling", "sibling"] : []))
                #expect(requests.value.isEmpty && originReads.value == 0 && folderReads.value == 0)
                if variant == "ParentGone" { #expect(try journal.all().isEmpty) }
            }
            if variant.hasPrefix("Cancel") {
                #expect(try memory.read(clientID: sessionKey, accountID: child) == "fixture")
            }
            #expect(replacements.value.isEmpty)
            #expect(removals.value == 0 && remoteBytes.value == bytes)
            if variant == "MissingStage" {
                #expect(!FileManager.default.fileExists(atPath: file.path))
            } else {
                let changed = ["LateSource", "ChangedStage", "FinalStage"].contains(variant)
                #expect(try Data(contentsOf: file) == (changed ? altered : stagedBytes))
                if changed { #expect(JobJournal.Fingerprint(file) == (staged ? parent.stagingFingerprint : parent.sourceFingerprint)) }
            }
            if unreadable {
                #expect(throws: (any Error).self) { _ = try Data(contentsOf: childFile) }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: childFile.path)
            }
            if let evidence { #expect(try Data(contentsOf: childFile) == evidence) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: targetClient.journal.folder.path).sorted() == files)
            if variant == "ParentGone" {
                #expect(!FileManager.default.fileExists(atPath: parentFile.path))
            } else {
                #expect(try Data(contentsOf: parentFile) == prior)
            }
            if ["LateInode", "LateTime", "FinalInode", "FinalTime"].contains(variant) {
                let after = try #require(changedIdentity.value)
                #expect(JobJournal.Fingerprint(file) == after)
            }
            if variant.hasPrefix("HardLink") {
                let fingerprint = try #require(parent.stagingFingerprint)
                #expect(JobJournal.Fingerprint(file) == fingerprint && JobJournal.Fingerprint(externalLink) == fingerprint)
                #expect(try Data(contentsOf: externalLink) == bytes)
                let links = try FileManager.default.attributesOfItem(atPath: file.path)[.referenceCount] as? NSNumber
                #expect(links?.intValue == 2)
                let expected: [String: [Int]] = [
                    "HardLinkSeed": [0, 0, 0], "HardLinkFirstSource": [1, 0, 0], "HardLinkSource": [2, 0, 2],
                    "HardLinkFirstTarget": [1, 0, 1], "HardLinkTarget": [1, 0, 2],
                    "HardLinkFirstParent": [1, 1, 0], "HardLinkParent": [1, 2, 1],
                    "HardLinkNestedFirstTarget": [1, 1, 1], "HardLinkNestedTarget": [1, 2, 2],
                ]
                let allowed: [String: [String]] = [
                    "HardLinkSeed": [], "HardLinkFirstSource": sourceStart, "HardLinkSource": bothConfirmations + ["source"],
                    "HardLinkFirstParent": Array(firstConfirmation.dropLast()), "HardLinkParent": Array(bothConfirmations.dropLast()),
                    "HardLinkFirstTarget": firstConfirmation, "HardLinkTarget": bothConfirmations,
                    "HardLinkNestedFirstTarget": firstConfirmation, "HardLinkNestedTarget": bothConfirmations,
                ]
                #expect(readCounts() == expected[variant])
                #expect(dispatches.value == allowed[variant])
            }
            if variant == "LinkedFile" {
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == linkName)
                #expect(try Data(contentsOf: linkTarget) == bytes)
            }
            if variant == "LinkedSources" {
                #expect(
                    try FileManager.default.destinationOfSymbolicLink(atPath: owned.deletingLastPathComponent().path)
                        == root.appendingPathComponent("separate").path)
            }
            if variant == "LinkedStage" {
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: owned.path) == sibling.path)
                #expect(try Data(contentsOf: sibling.appendingPathComponent("source.txt")) == bytes)
            }
            if variant.hasPrefix("Fresh") || variant.hasPrefix("First") {
                #expect(requests.value.contains("/files/get_metadata"))
            }
            if variant.hasPrefix("Late") { #expect(requests.value.count == 2) }
            if variant.hasPrefix("Interrupt") {
                let counts = try #require(stopped.value)
                #expect(control.isInterrupted && readCounts() == counts)
            }
            if variant.hasPrefix("OriginFirst") { #expect(originReads.value >= 1) }
            if variant.hasPrefix("OriginFinal") || variant == "FinalStage" { #expect(originReads.value == 2) }
            if variant.hasPrefix("NestedPartFirst") { #expect(requests.value.count >= 1) }
            if variant.hasPrefix("NestedPartFinal") { #expect(requests.value.count == 2) }
            if variant.hasPrefix("NestedParentPartFirst") { #expect(folderReads.value >= 1) }
            if variant.hasPrefix("NestedParentPartFinal") { #expect(folderReads.value == 2) }
            if variant.hasPrefix("MixedFirst") || variant.hasPrefix("NestedTargetFirst") { #expect(requests.value.count >= 1) }
            if variant.hasPrefix("MixedFinal") || variant.hasPrefix("NestedTargetFinal") { #expect(requests.value.count == 2) }
            if variant.hasPrefix("NestedLate") { #expect(folderReads.value == 2) }
            if variant.hasPrefix("NestedFirst") { #expect(folderReads.value >= 1) }
            if !mixed { #expect(job.completed.isEmpty && job.movedItems.isEmpty) }
        }
    }
}
#endif

#if M10_OUTAGES
private enum UploadWire {
    static func argument(_ request: URLRequest, route: String) -> [String: Any]? {
        guard ["start", "append_v2", "finish"].contains(route), request.httpMethod == "POST",
            request.url?.absoluteString == "https://fixture.invalid/files/upload_session/" + route,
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
            let url = try #require(URL(string: "https://fixture.invalid" + suffix))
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
            for bad in ["https://fixture.invalid/wrong/" + route, "https://other.invalid" + suffix, url.absoluteString + "?wrong=1"] {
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

extension ConnectedMatrixTests {
    private nonisolated static var freshCases: [String] {
        let fields = [
            "ID", "Name", "Lower", "Display", "Size", "Hash", "Revision", "Folder", "Deleted",
            "CaseLower", "CaseDisplay", "MissingID", "MissingName", "MissingLower", "MissingDisplay", "MissingSize", "MissingHash", "MissingRevision",
        ]
        let ordinary =
            ["start", "valid", "untagged", "identity", "lost"]
            + ["Finish", "First", "Final"].flatMap { point in
                fields.filter { point != "Finish" || $0 != "ID" }.map { point + $0 }
            }
        let nested = ["Finish", "First", "Final"].flatMap { point in
            (0..<3).flatMap { index in ["Display", "Lower"].map { point + "Part" + String(index) + $0 } }
        }
        return ordinary + (ordinary + nested).map { "Nested" + $0 }
    }

    @Test(arguments: [false, true], ConnectedMatrixTests.freshCases)
    func dropboxIntentPrecedesUpload(_ replacing: Bool, _ scenario: String) async throws {
        try await offThePool { try Self.attemptMove(replacing, scenario) }
    }

    nonisolated private static func matchesMoveRPC(_ request: URLRequest, route: String, path: String) -> Bool {
        guard request.httpMethod == "POST", request.url?.absoluteString == "https://fixture.invalid/files/" + route,
            request.value(forHTTPHeaderField: "Content-Type") == "application/json",
            request.value(forHTTPHeaderField: "Dropbox-API-Path-Root") == nil,
            let data = request.httpBody, let object = try? JSONSerialization.jsonObject(with: data) as? NSDictionary
        else { return false }
        let expected: [String: Any] =
            route == "list_folder"
            ? ["path": path, "recursive": false, "include_deleted": true, "limit": 2000]
            : ["path": path, "include_deleted": false]
        for key in ["include_deleted", "recursive"] where expected[key] != nil {
            guard let value = object[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        }
        return object.isEqual(to: expected)
    }

    @Test(arguments: ["list_folder", "get_metadata"])
    func moveRequestIdentity(_ route: String) throws {
        try UploadWire.controls()
        for target in ["", "id:selected", "id:existing"] {
            var request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/files/" + route)))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] =
                route == "list_folder"
                ? ["path": target, "recursive": false, "include_deleted": true, "limit": 2000]
                : ["path": target, "include_deleted": false]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            #expect(Self.matchesMoveRPC(request, route: route, path: target))
            #expect(!Self.matchesMoveRPC(request, route: route, path: "id:wrong"))
            request.httpMethod = "GET"
            #expect(!Self.matchesMoveRPC(request, route: route, path: target))
            request.httpMethod = "POST"
            request.url = URL(string: "https://other.invalid/files/" + route)
            #expect(!Self.matchesMoveRPC(request, route: route, path: target))
        }
    }

    nonisolated private static func attemptMove(_ replacing: Bool, _ fixture: String) throws {
        let nested = fixture.hasPrefix("Nested")
        let scenario = nested ? String(fixture.dropFirst("Nested".count)) : fixture
        let success = scenario == "valid" || scenario == "untagged"
        let scratch = try Scratch(), account = UUID(), batch = UUID()
        let source = try scratch.file("Source.TXT", "incoming")
        let selected = DropboxItem(id: "id:selected", name: "Selected", tag: "folder", path: "/Docs/Selected")
        let folder = DropboxLocation(accountID: account, itemID: nested ? selected.id : "").url
        let existing = DropboxItem(
            id: "id:existing", name: "Source.TXT", path: nested ? "/Docs/Selected/Source.TXT" : "/Source.TXT", rev: "old",
            size: 3, contentHash: DropboxContentHash.hash(Data("old".utf8)))
        let target = DropboxLocation(accountID: account, itemID: existing.id).url
        let base = URL(string: "https://fixture.invalid")!
        let config = DropboxConfiguration(
            appKey: "fixture", loopbackPort: 0, authorizationURL: base,
            tokenURL: base.appendingPathComponent("token"), apiURL: base,
            contentURL: base, notifyURL: base)
        let storage = Locked<URL?>(nil)
        let starts = Locked(0), finishes = Locked(0), confirmations = Locked(0)
        let uploaded = Locked(Data())
        let bytes = Data("incoming".utf8)
        let accepted = DropboxItem(
            id: replacing && scenario != "identity" ? existing.id : "id:created",
            name: existing.name, path: existing.pathDisplay, rev: "new", size: Int64(bytes.count),
            contentHash: DropboxContentHash.hash(bytes))
        let reply: @Sendable (String) throws -> Data = { point in
            var item = accepted
            let field = scenario.hasPrefix(point) ? String(scenario.dropFirst(point.count)) : ""
            switch field {
            case "ID": item.id = "id:unrelated"
            case "Name": item.name = "renamed.txt"
            case "CaseLower": item.pathLower = existing.pathDisplay
            case "CaseDisplay": item.pathDisplay = existing.pathLower
            case "Lower": item.pathLower = "/other/source.txt"
            case "Display": item.pathDisplay = "/other/source.txt"
            case "Size": item.size = Int64(bytes.count + 1)
            case "Hash": item.contentHash = DropboxContentHash.hash(Data("mismatch".utf8))
            case "Revision": item.rev = point == "Finish" ? "" : "changed"
            case "Folder": item.tag = "folder"
            case "Deleted": item.tag = "deleted"
            case "MissingLower": item.pathLower = nil
            case "MissingDisplay": item.pathDisplay = nil
            case "MissingSize": item.size = nil
            case "MissingHash": item.contentHash = nil
            case "MissingRevision": item.rev = nil
            default: break
            }
            if scenario == "identity" && !replacing && point != "Finish" { item.id = "id:unrelated" }
            if field.hasPrefix("Part") {
                let original = ["Docs", "Selected", "Source.TXT"]
                for index in original.indices {
                    if field == "Part" + String(index) + "Display" {
                        var parts = original
                        parts[index] = parts[index].lowercased()
                        item.pathDisplay = "/" + parts.joined(separator: "/")
                    }
                    if field == "Part" + String(index) + "Lower" {
                        var parts = original.map { $0.lowercased() }
                        parts[index] = original[index]
                        item.pathLower = "/" + parts.joined(separator: "/")
                    }
                }
                try #require(item != accepted)
            }
            let data = try JSONEncoder().encode(item)
            if point == "Finish" && scenario == "untagged" {
                var raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                let removed = raw.removeValue(forKey: ".tag") as? String
                try #require(removed == "file" && raw[".tag"] == nil)
                return try JSONSerialization.data(withJSONObject: raw)
            }
            if field == "MissingName" || field == "MissingID" {
                var raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                raw.removeValue(forKey: field == "MissingName" ? "name" : "id")
                return try JSONSerialization.data(withJSONObject: raw)
            }
            return data
        }
        let http = CloudHTTPTransport(send: { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            try #require(request.httpMethod == "POST" && url.absoluteString == "https://fixture.invalid" + url.path)
            try #require(request.value(forHTTPHeaderField: "Dropbox-API-Path-Root") == nil)
            switch url.path {
            case "/token": return (Data(#"{"access_token":"fixture","token_type":"bearer","expires_in":3600}"#.utf8), response)
            case "/files/list_folder":
                try #require(Self.matchesMoveRPC(request, route: "list_folder", path: nested ? selected.id : ""))
                let files = try JSONSerialization.jsonObject(with: JSONEncoder().encode(replacing ? [existing] : []))
                let page: [String: Any] = ["entries": files, "cursor": "end", "has_more": false]
                return (try JSONSerialization.data(withJSONObject: page), response)
            case "/files/get_metadata":
                if nested && Self.matchesMoveRPC(request, route: "get_metadata", path: selected.id) {
                    return (try JSONEncoder().encode(selected), response)
                }
                if finishes.value == 0 {
                    try #require(replacing && Self.matchesMoveRPC(request, route: "get_metadata", path: existing.id))
                    return (try JSONEncoder().encode(existing), response)
                }
                let read = confirmations.change {
                    $0 += 1; return $0
                }
                try #require(read <= 2)
                let directory = try #require(storage.value)
                let records = try CloudJournal<CloudTransferRecord>(folder: directory).all()
                let parent = try #require(records.first { $0.batchID == batch })
                try #require(parent.phase != .done && parent.phase != .sourceRemovalPending)
                try #require(try Data(contentsOf: source) == bytes)
                try #require(Self.matchesMoveRPC(request, route: "get_metadata", path: accepted.id))
                return (try reply(read == 1 ? "First" : "Final"), response)
            case "/files/upload_session/start":
                _ = try #require(UploadWire.argument(request, route: "start"))
                try #require(request.httpBody?.isEmpty == true)
                let directory = try #require(storage.value)
                let saved = try CloudJournal<CloudTransferRecord>(folder: directory).all()
                let parent = try #require(saved.first { $0.batchID == batch })
                let child = try #require(parent.childOperationID)
                let operation = try #require(try CloudJournal<DropboxOperation>(folder: directory.deletingLastPathComponent()).load(child))
                try #require(parent.source == source && parent.destinationFolder == folder && parent.name == existing.name)
                try #require(parent.dropboxReplacing == replacing)
                try #require(parent.dropboxReplacement == (replacing ? target : nil))
                try #require(parent.dropboxExpectedRevision == (replacing ? existing.rev : nil))
                try #require(operation.path == existing.pathDisplay && operation.revision == parent.dropboxExpectedRevision)
                starts.change { $0 += 1 }
                if scenario == "start" { throw DropboxError.sourceChanged }
                return (Data(#"{"session_id":"fixture-session"}"#.utf8), response)
            case "/files/upload_session/append_v2", "/files/upload_session/finish":
                let route = url.path.hasSuffix("append_v2") ? "append_v2" : "finish"
                let argument = try #require(UploadWire.argument(request, route: route))
                let cursor = try #require(argument["cursor"] as? [String: Any])
                try #require(cursor["session_id"] as? String == "fixture-session")
                try #require(cursor["offset"] as? Int == uploaded.value.count)
                let payload = try #require(request.httpBody)
                try #require(payload == (url.path.hasSuffix("append_v2") ? bytes : Data()))
                try #require(argument["content_hash"] as? String == DropboxContentHash.hash(payload))
                uploaded.change { $0.append(payload) }
                if url.path.hasSuffix("append_v2") { return (Data("null".utf8), response) }
                let commit = try #require(argument["commit"] as? [String: Any])
                let mode = try #require(commit["mode"] as? [String: String])
                let expected = replacing ? [".tag": "update", "update": "old"] : [".tag": "add"]
                try #require(mode == expected && commit["path"] as? String == existing.pathDisplay)
                try #require(uploaded.value == bytes && starts.value == 1)
                finishes.change { $0 += 1 }
                if scenario == "lost" { throw URLError(.networkConnectionLost) }
                return (try reply("Finish"), response)
            default:
                Issue.record("Unexpected dispatch")
                throw DropboxError.invalidResponse
            }
        })
        let memory = MemoryCredentials()
        try memory.save("fixture", clientID: config.appKey, accountID: account)
        let tokens = DropboxTokens.session(configuration: config, accountID: account, credentials: memory, http: http)
        let client = DropboxClient(accountID: account, configuration: config, tokens: tokens, directory: scratch.url, http: http)
        let provider = DropboxProvider(client: client)
        let journal = try provider.transferJournal(folder)
        let replacements = Locked<[CloudTransferRecord.Phase]>([])
        journal.observeReplacement = { record, url in
            replacements.append(record.phase)
            let persisted = try? JSONDecoder().decode(CloudTransferRecord.self, from: Data(contentsOf: url))
            #expect(persisted?.operationID == record.operationID && persisted?.phase == record.phase)
        }
        defer { journal.observeReplacement = nil }
        storage.change { $0 = journal.folder }
        RemoteFS.use(provider, for: folder)
        defer { RemoteFS.use(nil, for: folder) }
        let job = RemoteTransferJob(
            kind: .move, sources: [source], destination: folder,
            control: JobControl(), rule: .replace, options: .init())
        job.cloudBatchID = batch
        if success {
            let destination = DropboxLocation(accountID: account, itemID: accepted.id).url
            #expect(try job.transfer(source, into: folder) == destination)
            #expect(job.completed[source] == destination && job.movedItems[source] == destination)
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(confirmations.value == 2)
            let records = try journal.all()
            let parent = try #require(records.first { $0.batchID == batch })
            let child = try #require(parent.childOperationID)
            let url = client.journal.folder.appendingPathComponent(child.uuidString + ".json")
            let data = try Data(contentsOf: url)
            let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let persisted = try #require(raw["result"] as? [String: Any])
            #expect(raw["phase"] as? String == "done" && persisted[".tag"] as? String == "file")
            #expect(persisted["id"] as? String == accepted.id && persisted["rev"] as? String == accepted.rev)
            #expect(replacements.value.filter { $0 == .sourceRemovalPending }.count == 1 && replacements.value.last == .done)
        } else {
            #expect(throws: (any Error).self) { _ = try job.transfer(source, into: folder) }
            if scenario == "lost" { #expect(job.publicationUncertain) }
            #expect(job.completed.isEmpty && job.movedItems.isEmpty)
            #expect(scratch.read("Source.TXT") == "incoming")
            let records = try journal.all()
            let parent = try #require(records.first { $0.batchID == batch })
            #expect(parent.phase != .done && parent.phase != .sourceRemovalPending)
            #expect(!replacements.value.isEmpty && !replacements.value.contains(.sourceRemovalPending) && !replacements.value.contains(.done))
            if scenario.hasPrefix("First") || (!replacing && scenario == "identity") {
                #expect(confirmations.value >= 1)
            }
            if scenario.hasPrefix("Final") { #expect(confirmations.value == 2) }
        }
        #expect(starts.value == 1 && finishes.value == (scenario == "start" ? 0 : 1))
    }
}
#endif

#if M10_OUTAGES
extension ConnectedMatrixTests {
    @Test(arguments: ["sftp", "ftp", "ftps", "adb", "s3-endpoint", "s3-account", "s3-bucket", "s3-region"])
    func remoteListingReconnectsThroughDirectoryModel(_ scenario: String) async throws {
        let scheme = scenario.hasPrefix("s3-") ? "s3" : scenario
        let primary = UUID(), secondary = UUID()
        let scratch = try Scratch(), state = Locked(0), requests = Locked<[String]>([])
        let expectedPath = Locked("data")
        let old = UUID().uuidString + ".txt", fresh = UUID().uuidString + ".txt"
        func make(_ other: Bool) throws -> URL {
            let host = other && (scheme != "s3" || scenario == "s3-endpoint") ? "other.invalid" : "example.invalid"
            let bucket = other && scenario == "s3-bucket" ? "alternate" : "fixture"
            let account = other && scenario == "s3-account" ? secondary : primary
            let region = other && scenario == "s3-region" ? "us-west-2" : "us-east-1"
            let location = S3Location(bucket: bucket, key: "data/", endpoint: URL(string: "https://" + host), region: region, accountID: account)
            let root = scheme == "s3" ? location.url : URL(string: scheme + "://" + host + "/data/")!
            let list: @Sendable () throws -> String = {
                requests.append(other ? "control" : "primary")
                if other { return "other.txt" }
                if state.value == 1 { throw URLError(.notConnectedToInternet) }
                return state.value == 0 ? old : fresh
            }
            let adapter: any RemoteProvider
            if scheme == "s3" {
                adapter = try ConnectedOutageTests.s3Adapter(location: location, directory: scratch.path(other ? "control" : "primary")) { request in
                    let url = try #require(request.url)
                    let prefix = expectedPath.value + "/"
                    try #require(Self.matchesS3(request, location.replacingKey(prefix), method: "GET", listing: true))
                    let name = try list()
                    let xml =
                        "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>\(prefix)\(name)</Key><Size>1</Size><ETag>\"first\"</ETag></Contents></ListBucketResult>"
                    return (Data(xml.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
                }
                try #require((adapter as? S3Provider)?.client.location == location)
            } else {
                adapter = try ConnectedOutageTests.adapter(
                    root: root, scratch: scratch.url,
                    extract: { _, _ in
                        Issue.record("Unexpected extraction")
                    }
                ) { action, arguments in
                    try #require(action == "list")
                    try #require(
                        Self.matchesRemote(arguments, scheme: scheme, host: host, folder: expectedPath.value, file: nil, scratch: scratch.url))
                    let name = try list()
                    let entry =
                        scheme == "sftp"
                        ? "ff\t1\t1680000000.0\t644\towner\tgroup\t\t\(name)\0__GNU__\n"
                        : "-rw-r--r-- 1 owner group 1 Jan 12 2025 \(name)\n"
                    return Data(entry.utf8)
                }
                try #require(scheme == "sftp" ? adapter is SSHProvider : scheme == "adb" ? adapter is ADBProvider : adapter is FTPProvider)
            }
            RemoteFS.use(adapter, for: root)
            return root
        }
        let a = try make(false)
        defer { RemoteFS.use(nil, for: a) }
        let b = try make(true)
        defer { RemoteFS.use(nil, for: b) }
        let left = DirectoryModel(location: a, prefetchFolders: false), right = DirectoryModel(location: b, prefetchFolders: false)
        left.reload()
        right.reload()
        try #require(await poll { left.items.map(\.name) == [old] && right.items.map(\.name) == ["other.txt"] })
        #expect(requests.value.sorted() == ["control", "primary"])
        let selected = try #require(left.items.first?.url)
        if scheme == "s3" {
            let other = try #require(right.items.first?.url)
            #expect(S3Location(url: selected) == S3Location(url: a)?.replacingKey("data/" + old))
            #expect(S3Location(url: other) == S3Location(url: b)?.replacingKey("data/other.txt"))
        }
        left.selection = [selected]
        requests.change { $0.removeAll() }
        state.change { $0 = 1 }
        left.reload()
        try #require(await poll { !left.isLoading && left.loadError != nil })
        #expect(left.items.map(\.name) == [old] && left.selection == [selected])
        #expect(right.loadError == nil && right.items.map(\.name) == ["other.txt"])
        #expect(!requests.value.isEmpty && requests.value.allSatisfy { $0 == "primary" })
        requests.change { $0.removeAll() }
        state.change { $0 = 2 }
        left.reload()
        try #require(await poll { !left.isLoading && left.items.map(\.name) == [fresh] })
        #expect(left.loadError == nil && left.selection.isEmpty)
        #expect(requests.value == ["primary"])
        #expect(right.loadError == nil && right.items.map(\.name) == ["other.txt"])
        let previous = try #require(right.items.first?.url)
        right.selection = [previous]
        state.change { $0 = 1 }
        requests.change { $0.removeAll() }
        right.setLocation(a)
        try #require(await poll { !right.isLoading && !right.isRefreshing && right.loadError != nil })
        #expect(right.location == a && right.items.isEmpty && right.rows.isEmpty && right.selection.isEmpty)
        #expect(!requests.value.isEmpty && requests.value.allSatisfy { $0 == "primary" })
        #expect(left.items.map(\.name) == [fresh])
        let sibling: URL
        if scheme == "s3" {
            sibling = try #require(S3Location(url: a)).replacingKey("sibling/").url
        } else {
            sibling = a.deletingLastPathComponent().appendingPathComponent("sibling", isDirectory: true)
        }
        left.selection = [try #require(left.items.first?.url)]
        requests.change { $0.removeAll() }
        expectedPath.change { $0 = "sibling" }
        left.setLocation(sibling)
        try #require(await poll { !left.isLoading && !left.isRefreshing && left.loadError != nil })
        #expect(left.location == sibling && left.items.isEmpty && left.rows.isEmpty && left.selection.isEmpty)
        #expect(!requests.value.isEmpty && requests.value.allSatisfy { $0 == "primary" })
    }
}
#endif

#if M10_OUTAGES
@Suite(.isolatedSettings)
struct DriveEditRestartTests {
    private static func upload(_ request: URLRequest) throws -> Data {
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 128)
        while true {
            let count = stream.read(&buffer, maxLength: 128)
            try #require(count >= 0 && result.count + count <= 256)
            if count == 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    @Test func driveConflictSurvivesRestart() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["M10_RESTART_DIRECTORY"]), isDirectory: true)
        let account = try #require(UUID(uuidString: env["M10_ACCOUNT"] ?? ""))
        let scenario = try #require(env["M10_DRIVE_SCENARIO"])
        try #require(["stale", "race"].contains(scenario))
        let stage = try #require(env["M10_STAGE"])
        let remote = root.appendingPathComponent("remote"), retained = root.appendingPathComponent("retained")
        let marker = root.appendingPathComponent("session")
        let name = "fixture.txt", item = "fixture-" + account.uuidString
        let original = Data(("baseline-" + item).utf8), mine = Data(("mine-" + item).utf8), theirs = Data(("remote-" + item).utf8)
        let actions = Locked<[String]>([]), calls = Counter()
        let token = ConnectedCloudRequest.fixtureMarker(.googleDrive, account)
        let config = DriveOAuthConfiguration(clientID: "offline", tokenURL: URL(string: "https://fixture.invalid/token")!)
        let http = DriveHTTP { request in
            calls.add()
            let url = try #require(request.url)
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            func reply(_ data: Data, _ code: Int = 200) -> (Data, HTTPURLResponse) {
                (data, HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
            }
            func json(_ fields: [String: Any]) throws -> (Data, HTTPURLResponse) {
                reply(try JSONSerialization.data(withJSONObject: fields))
            }
            if url == config.tokenURL {
                try #require(request.httpMethod == "POST")
                return try json(["access_token": token, "expires_in": 3600, "token_type": "Bearer", "scope": "https://www.googleapis.com/auth/drive"])
            }
            try #require(parts.scheme == "https" && parts.percentEncodedHost == "www.googleapis.com")
            try #require(parts.user == nil && parts.password == nil && parts.port == nil && parts.fragment == nil)
            try #require(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
            try #require(request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil)
            let bytes = try Data(contentsOf: remote)
            let version = bytes == original ? "1" : bytes == theirs ? "2" : "3"
            try #require(bytes == original || bytes == theirs || bytes == mine)
            let revision = "r" + version, tag = "\"etag-" + version + "\""
            let path = "/drive/v3/files/" + item
            switch (request.httpMethod, parts.percentEncodedPath) {
            case ("GET", path):
                let media = try #require(
                    ConnectedCloudRequest.preview(
                        request, provider: .googleDrive, account: account,
                        item: item, revision: revision, size: bytes.count))
                if media {
                    actions.append("read-" + revision)
                    return reply(bytes)
                }
                return try json([
                    "id": item, "name": name, "parents": ["root"], "mimeType": "text/plain",
                    "headRevisionId": revision, "version": version, "size": String(bytes.count),
                    "md5Checksum": try DriveClient.md5(remote), "capabilities": ["canDownload": true, "canEdit": true],
                ])
            case ("GET", "/drive/v2/files/" + item):
                actions.append("tag-" + revision)
                return try json(["id": item, "headRevisionId": revision, "etag": tag])
            case ("PATCH", path + "/revisions/r2"):
                try #require(stage == "resolve" && bytes == theirs && actions.value.isEmpty)
                let body = try #require(request.httpBody)
                let object = try JSONSerialization.jsonObject(with: body) as? [String: Bool]
                try #require(object == ["keepForever": true])
                try bytes.write(to: retained, options: .withoutOverwriting)
                actions.append("retain")
                return try json(["keepForever": true])
            case ("PUT", "/upload/drive/v2/files/" + item):
                try #require(request.value(forHTTPHeaderField: "If-Match") == tag)
                try #require(parts.queryItems?.filter { $0.name == "uploadType" }.map(\.value) == ["media"])
                let uploaded = try Self.upload(request)
                try #require(uploaded == mine)
                if stage == "reopen" && scenario == "race" {
                    try #require(bytes == original && actions.value == ["tag-r1"])
                    try theirs.write(to: remote, options: .atomic)
                    actions.append("refused")
                    return reply(Data(), 412)
                }
                try #require(stage == "resolve" && bytes == theirs && actions.value == ["retain", "tag-r2"])
                try #require(try Data(contentsOf: retained) == theirs)
                try uploaded.write(to: remote, options: .atomic)
                actions.append("publish")
                return try json(["id": item, "md5Checksum": try DriveClient.md5(remote)])
            default:
                Issue.record("Unexpected Drive request")
                throw DriveError.invalidResponse
            }
        }
        let credentials = MemoryCredentials()
        try credentials.save("fixture", clientID: config.clientID, accountID: account)
        let tokens = DriveTokenManager(configuration: config, accountID: account, credentials: credentials, http: http)
        let client = DriveClient(
            accountID: account, tokens: tokens, http: http,
            mutationJournal: .init(folder: root.appendingPathComponent("journal")),
            metadataDirectory: root.appendingPathComponent("metadata"))
        defer { withExtendedLifetime(client) {} }
        let store = client.edits
        let pending = await store.pending()
        try #require(calls.value == 0)
        if stage == "seed" {
            try #require(pending.isEmpty)
            try original.write(to: remote, options: .withoutOverwriting)
            let session = try await store.open(client.file(item))
            try #require(try Data(contentsOf: session.localURL) == original)
            try #require(actions.value == ["read-r1"])
            try JSONEncoder().encode(session).write(to: marker)
            try mine.write(to: session.localURL, options: .atomic)
            client.setOffline(true)
            let before = calls.value
            await #expect(throws: DriveError.offline) { try await store.save(session.id) }
            #expect(calls.value == before)
            #expect(try Data(contentsOf: session.localURL) == mine)
            #expect(try Data(contentsOf: remote) == original)
            #expect(await store.pending().map(\.id) == [session.id])
            return
        }
        let originalSession = try JSONDecoder().decode(DriveEditSession.self, from: Data(contentsOf: marker))
        let id = originalSession.id
        let restored = await store.session(id)
        let session = try #require(restored)
        try #require(session.localURL == originalSession.localURL && session.file.id == item)
        try #require(try Data(contentsOf: session.localURL) == mine)
        if stage != "resolved" {
            try #require(pending.map(\.id) == [id] && session.sentHash == originalSession.sentHash)
            try #require(session.file.headRevisionId == "r1" && !FileManager.default.fileExists(atPath: retained.path))
        }
        if stage == "reopen" {
            guard case .unsent = session.state else { Issue.record("Missing durable unsent edit"); return }
            try #require(try Data(contentsOf: remote) == original)
            if scenario == "stale" { try theirs.write(to: remote, options: .atomic) }
            await #expect(throws: DriveMutationError.conflict) { try await store.save(id) }
            let conflict = await store.session(id)
            let copy = try #require(conflict?.conflictURL)
            #expect(conflict?.state == .conflict && conflict?.sentHash == originalSession.sentHash)
            #expect(try Data(contentsOf: copy) == theirs)
            #expect(try Data(contentsOf: remote) == theirs)
            #expect(try Data(contentsOf: session.localURL) == mine)
            #expect(actions.value == (scenario == "race" ? ["tag-r1", "refused", "read-r2"] : ["read-r2"]))
            return
        }
        if stage == "resolve" {
            try #require(session.state == .conflict)
            let copy = try #require(session.conflictURL)
            try #require(try Data(contentsOf: copy) == theirs)
            try #require(try Data(contentsOf: remote) == theirs)
            try #require(calls.value == 0)
            let saved = try await store.replaceWithMine(id)
            #expect(saved.id == item && saved.headRevisionId == "r3")
            #expect(actions.value == ["retain", "tag-r2", "publish"])
        } else {
            try #require(stage == "resolved" && calls.value == 0)
        }
        #expect(try Data(contentsOf: remote) == mine)
        #expect(try Data(contentsOf: retained) == theirs)
        #expect(try Data(contentsOf: session.localURL) == mine)
        #expect(await store.pending().isEmpty)
        let current = await store.session(id)
        let saved = try #require(current)
        #expect(saved.state == .saved && saved.file.headRevisionId == "r3" && saved.file.id == item)
        #expect(saved.uploadOperation == nil && saved.conflictURL == nil)
        #expect(saved.sentHash == (try DriveClient.md5(remote)))
    }
}
#endif

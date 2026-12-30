import CryptoKit
import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct CloudOfflineStoreTests {
    func store(
        _ source: FakeContentSource, _ scratch: Scratch, limit: Int64? = nil,
        free: @escaping @Sendable () -> (Int64, Int64) = { (100_000_000_000, 200_000_000_000) },
        held: @escaping @Sendable (CloudItemRef) async -> Bool = { _ in false }
    ) throws -> CloudOfflineStore {
        try CloudOfflineStore(
            source: source, directory: scratch.url.appendingPathComponent("Offline"), recentLimit: limit,
            freeSpace: free, held: held)
    }
    @Test func verifiedFetchRelaunchAndCorruption() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), item = source.add("one")
        let store = try store(source, scratch)
        let url = try await store.fetch(item)
        #expect(try Data(contentsOf: url) == Data("hello".utf8))
        #expect(try await store.fetch(item) == url)
        #expect(source.downloads == 1)
        #expect(try await store.localCopy(item.ref, revision: "wrong") == nil)
        #expect(await store.snapshot().usage == CloudOfflineUsage(recent: 5))
        let relaunched = try self.store(source, scratch)
        #expect(try await relaunched.localCopy(item.ref, revision: "r1") == url)
        #expect(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == 5)
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) == 0o600)
        try Data("bad".utf8).write(to: store.directory.appendingPathComponent("index.json"))
        let rebuilt = try self.store(source, scratch)
        #expect(await rebuilt.snapshot().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
    @Test func checksumMismatchNeverPublishesAndPartialResumes() async throws {
        let source = FakeContentSource(), scratch = try Scratch()
        var item = source.add("one")
        let store = try store(source, scratch)
        source.failAfterPartial = true
        await #expect(throws: CancellationError.self) { try await store.fetch(item, keep: true) }
        #expect(await store.snapshot().pins.contains("one"))
        _ = try await store.fetch(item)
        #expect(source.offsets == [0, 2])
        item.revision = "r2"; item.checksum = .md5("bad")
        await #expect(throws: CloudContentError.checksum) { try await store.fetch(item) }
        #expect(await store.snapshot().entries["one"]?.item.revision == "r1")
        #expect(await store.snapshot().errors["one"] != nil)
    }
    @Test func inheritanceLRUAndHeldEdits() async throws {
        let source = FakeContentSource(), scratch = try Scratch()
        let folder = source.add("folder", folder: true)
        let kept = source.add("kept", parent: "folder"), held = source.add("held"), recent = source.add("recent")
        let store = try store(source, scratch, limit: 0, held: { $0.item == "held" })
        try await store.remember([folder]); try await store.pin([folder.ref])
        _ = try await store.fetch(kept); _ = try await store.fetch(held); _ = try await store.fetch(recent)
        #expect(await store.snapshot().inheritedPin("kept") == "folder")
        #expect(await store.snapshot().usage.kept == 5)
        await #expect(throws: CloudContentError.heldForEditing) { try await store.remove([held.ref]) }
        await #expect(throws: CloudContentError.self) { try await store.remove([kept.ref]) }
        try await store.setRecentLimit(0)
        #expect(await store.snapshot().entries["recent"] == nil)
        #expect(await store.snapshot().entries["held"] != nil)
        #expect(await store.snapshot().entries["kept"] != nil)
        try await store.unpin([folder.ref])
        #expect(await store.snapshot().entries["kept"] == nil)
    }
    @Test func lowSpacePausesAndResumesWithoutLosingPin() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), item = source.add("one")
        let space = Locked(Int64(0))
        let store = try store(source, scratch, free: { (space.value, 20_000_000_000) })
        await #expect(throws: CloudContentError.lowSpace) { try await store.fetch(item, keep: true) }
        #expect(source.downloads == 0)
        #expect(await store.snapshot().pins.contains("one"))
        space.change { $0 = 10_000_000_000 }
        _ = try await store.fetch(item)
        #expect(source.downloads == 1)
        try await store.wipe()
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
        #expect(await store.snapshot().entries.isEmpty)
    }
    /// A "/" in a cloud name (also one a combining mark hides) becomes ":": one file, inside the store.
    @Test func cloudNamesStayOneFileInsideTheStore() async throws {
        let source = FakeContentSource(), scratch = try Scratch()
        let store = try store(source, scratch)
        let input = scratch.url.appendingPathComponent("input")
        try Data("hello".utf8).write(to: input)
        for (i, (name, local)) in [("../escape", "..:escape"), ("../\u{301}x", "..:\u{301}x"), ("back\\slash", "back\\slash")].enumerated() {
            var odd = source.add("odd\(i)"); odd.name = name
            let copy = try await store.adopt(file: input, as: odd)
            #expect(copy.lastPathComponent == local, "\(name)")
            #expect(copy.resolvingSymlinksInPath().path.hasPrefix(store.directory.resolvingSymlinksInPath().path + "/objects/"), "\(name)")
        }
    }
    @Test func adoptUsesIndependentInodeAndRejectsWrongSize() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), item = source.add("one")
        let store = try store(source, scratch)
        let input = scratch.url.appendingPathComponent("edit")
        try Data("hello".utf8).write(to: input)
        let copy = try await store.adopt(file: input, as: item)
        let fm = FileManager.default
        #expect(
            try fm.attributesOfItem(atPath: input.path)[.systemFileNumber] as? Int != fm.attributesOfItem(atPath: copy.path)[.systemFileNumber]
                as? Int)
        try Data("modified".utf8).write(to: input)
        #expect(try Data(contentsOf: copy) == Data("hello".utf8))
        await #expect(throws: CloudContentError.checksum) { try await store.adopt(file: input, as: item) }
    }
}

extension CloudOfflineStoreTests {
    @Test func duplicateFetchesShareBytesAndPinsSurviveOfflineRelaunch() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), item = source.add("one")
        let store = try store(source, scratch)
        async let first = store.fetch(item)
        async let second = store.fetch(item)
        let (a, b) = try await (first, second)
        #expect(a == b && source.downloads == 1)
        #expect(await store.state(item.ref) == .downloaded)
        try await store.pin([item.ref])
        #expect(await store.state(item.ref) == .kept)
        source.isOffline = true
        #expect(try await store.fetch(item) == a)
        let next = source.add("next")
        await #expect(throws: CloudContentError.offline) { try await store.fetch(next, keep: true) }
        let relaunched = try self.store(source, scratch)
        #expect(await relaunched.snapshot().pins.contains("next"))
        #expect(await relaunched.usage().kept == 5)
        try FileManager.default.removeItem(at: a)
        #expect(try await store.localCopy(item.ref, revision: item.revision) == nil)
    }
    @Test func checksumsInvalidNamesAccountsAndChangedRevision() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), item = source.add("one")
        let store = try store(source, scratch)
        let input = scratch.url.appendingPathComponent("input")
        try Data("hello".utf8).write(to: input)
        let sha = SHA256.hash(data: Data("hello".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(try CloudChecksum.sha256(sha).verify(input))
        #expect(try !CloudChecksum.sha256("wrong").verify(input))
        #expect(try !CloudChecksum.dropbox("x").verify(input))
        #expect(try !CloudChecksum.quickXor("x").verify(input))  // OneDrive's: verified, as the others are
        #expect(try CloudChecksum.quickXor(CloudContentHash.quickXor(Data("hello".utf8))).verify(input))
        var other = item; other.ref.account = "other"
        await #expect(throws: CloudContentError.unsupported) { try await store.fetch(other) }
        await #expect(throws: CloudContentError.unsupported) { try await store.remember([other]) }
        for name in ["", ".", "..", "bad\0name", "new\nline"] {
            var bad = item; bad.name = name
            await #expect(throws: CloudContentError.unsupported) { try await store.adopt(file: input, as: bad) }
        }
        #expect(await store.state(item.ref) == .cloudOnly)
        let url = try await store.fetch(item)
        try Data("truncated".utf8).write(to: url)
        let relaunched = try self.store(source, scratch)
        #expect(await relaunched.snapshot().entries.isEmpty)
        for error in [CloudContentError.unsupported, .offline, .notFound, .changed, .checksum, .lowSpace, .heldForEditing, .unavailable("Reason")] {
            #expect(error.errorDescription?.isEmpty == false)
        }
    }
}

extension CloudOfflineStoreTests {
    @Test(.timeLimit(.minutes(5))) func aNewRevisionWaitsForOldFlightAndStillDeduplicates() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), first = source.add("one")
        var captures = source.capturedDownloads.makeAsyncIterator()
        source.holdsDownloads = true
        let store = try store(source, scratch)
        let firstFetch = Task { try await store.fetch(first) }
        defer { firstFetch.cancel(); source.holdsDownloads = false }
        // Only the fake's byte-capture event permits replacing r1. A timed-out poll used to continue anyway,
        // swapping in r2 before the queued r1 flight had started, and triggering a real checksum rejection.
        try #require(await captures.next() == first)
        let updated = source.add("one", text: "updated", revision: "r2")
        async let a = store.fetch(updated)
        async let b = store.fetch(updated)
        // Both wait for the first flight, then share one download (whether or not they came while it ran).
        source.holdsDownloads = false
        _ = try await firstFetch.value
        let (one, two) = try await (a, b)
        #expect(one == two && source.downloads == 2)
        #expect(try Data(contentsOf: one) == Data("updated".utf8))
        #expect(await store.snapshot().entries["one"]?.item.revision == "r2")
        #expect(await store.state(updated.ref) == .downloaded)
    }
}

extension CloudOfflineStoreTests {
    @Test(.timeLimit(.minutes(5))) func concurrentDownloadsReserveSpaceUntilTheirCopyCommits() async throws {
        let source = FakeContentSource(), scratch = try Scratch()
        var captures = source.capturedDownloads.makeAsyncIterator()
        let first = source.add("first"), second = source.add("second")
        source.holdsDownloads = true
        let store = try store(source, scratch, free: { (2_000_000_008, 20_000_000_000) })
        let running = Task { try await store.fetch(first) }
        defer { running.cancel(); source.holdsDownloads = false }
        try #require(await captures.next() == first)
        await #expect(throws: CloudContentError.lowSpace) { try await store.fetch(second, keep: true) }
        #expect(await store.state(second.ref) == .error(CloudContentError.lowSpace.localizedDescription))
        source.holdsDownloads = false
        _ = try await running.value
        _ = try await store.fetch(second)
        #expect(source.downloads == 2 && source.maximum == 1)
        #expect(await store.state(second.ref) == .kept)
    }
}

extension CloudOfflineStoreTests {
    @Test(.timeLimit(.minutes(5))) func removalAndWipeDrainFlightsAndDeletePartialBytes() async throws {
        let source = FakeContentSource(), scratch = try Scratch(), item = source.add("one")
        var captures = source.capturedDownloads.makeAsyncIterator()
        let store = try store(source, scratch)
        source.failAfterPartial = true
        await #expect(throws: CancellationError.self) { try await store.fetch(item, keep: true) }
        try #require(await captures.next() == item)
        let object = store.directory.appendingPathComponent("objects").appendingPathComponent(cloudObjectKey(item.ref.item))
        #expect(FileManager.default.fileExists(atPath: object.path))
        try await store.remove([item.ref])
        #expect(!FileManager.default.fileExists(atPath: object.path))
        source.holdsDownloads = true
        let task = Task { try await store.fetch(item, keep: true) }
        defer { task.cancel(); source.holdsDownloads = false }
        try #require(await captures.next() == item)
        try await store.wipe()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
        await #expect(throws: CancellationError.self) { try await store.fetch(item) }
        await #expect(throws: CancellationError.self) { try await store.unpin([item.ref]) }
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    }
}

extension CloudOfflineStoreTests {
    @Test func namedPartialInputsAndPayloadsAreNeverStagingFiles() async throws {
        let scratch = try Scratch(), source = FakeContentSource()
        let store = try store(source, scratch)
        let bytes = Data("hello".utf8)
        let input = scratch.url.appendingPathComponent(".partial")
        try bytes.write(to: input)
        var item = source.add("one")
        item.name = ".partial"
        let first = try await store.fetch(item)
        #expect(try Data(contentsOf: first) == bytes)
        item.name = ".partial.cloud-operation"
        let renamed = try await store.adopt(file: input, as: item)
        #expect(try Data(contentsOf: input) == bytes)
        #expect(try Data(contentsOf: renamed) == bytes)
        #expect(try await store.localCopy(item.ref, revision: item.revision) == renamed)
    }

    @Test func changedMetadataCannotRemoveAnUnrelatedOfflinePartial() async throws {
        let server = try FakeBoxServer()
        let client = try server.client(), source = client.contentSource
        let store = try CloudOfflineStore(
            source: source, directory: server.fixture.scratch.url.appendingPathComponent("local-cache"),
            freeSpace: { (100_000_000_000, 200_000_000_000) })
        var item = source.remoteItem(try await client.metadata("21"))
        let folder = store.directory.appendingPathComponent("objects").appendingPathComponent(cloudObjectKey(item.ref.item))
            .appendingPathComponent(cloudObjectKey((item.revision ?? "") + ":" + (item.export ?? "")))
        let foreign = folder.appendingPathComponent(".partial").appendingPathComponent("keep")
        try FileManager.default.createDirectory(at: foreign.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("unrelated".utf8)
        try bytes.write(to: foreign)
        item.size = 0
        await #expect(throws: CloudContentError.changed) { try await store.fetch(item) }
        #expect(try Data(contentsOf: foreign) == bytes)
    }

    @Test func lateArrivalCannotBeReplacedByOfflinePublication() async throws {
        let server = try FakeDropboxServer()
        let client = try server.client(), source = client.contentSource
        let item = source.remoteItem(try await client.metadata("id:hello"))
        let partial = server.fixture.scratch.url.appendingPathComponent("partial")
        let bytes = Data("unrelated".utf8)
        await #expect(throws: CloudContentError.changed) {
            try await source.download(
                item, to: partial,
                checkpoint: {
                    if try client.journal.all().contains(where: { $0.stagedComplete }) {
                        try bytes.write(to: partial, options: .withoutOverwriting)
                    }
                }, progress: { _, _ in })
        }
        #expect(try Data(contentsOf: partial) == bytes)
        try await source.discardPartial(at: partial)
        #expect(try Data(contentsOf: partial) == bytes)
    }
}

extension CloudOfflineStoreTests {
    @Test(arguments: [false, true])
    func serialAndRangedCheckpointsCannotAdoptAReplacement(_ ranged: Bool) async throws {
        let scratch = try Scratch()
        let journal = CloudJournal<DropboxOperation>(folder: scratch.url)
        let unrelated = Data("unrelated".utf8)
        for interrupted in [false, true] {
            let id = UUID(), partial = journal.partial(id)
            await #expect(throws: CloudTransferError.sourceChanged) {
                try await CloudStagedDownload.run(
                    journal: journal, operationID: id, context: .init(), transfer: .binary(total: 4, connections: 1, ranges: ranged),
                    checksum: nil, prepare: { _ in DropboxOperation(operationID: id, kind: "download", path: "test") },
                    fetch: { _, receive in
                        try unrelated.write(to: partial, options: .atomic)
                        if interrupted { throw URLError(.networkConnectionLost) }
                        let response = try #require(
                            HTTPURLResponse(
                                url: URL(string: "https://fixture.invalid")!, statusCode: ranged ? 206 : 200,
                                httpVersion: nil, headerFields: ["Content-Range": "bytes 0-3/4"]))
                        try await receive(Data("test".utf8), response)
                        return response
                    }, verify: {}, finish: { _, _ in })
            }
            #expect(try journal.load(id)?.fingerprint != JobJournal.Fingerprint(partial))
            #expect(throws: CloudTransferError.sourceChanged) { try CloudStagedDownload.discard(id, journal: journal) }
            #expect(try Data(contentsOf: partial) == unrelated)
        }
    }

    @Test func corruptOneDrivePartialIsDiscardedBeforeRetry() async throws {
        let server = try FakeGraphServer()
        let client = try server.client(), source = client.contentSource
        let file = try await client.metadata("FIXTURE!hello")
        let item = source.remoteItem(file), partial = server.fixture.scratch.url.appendingPathComponent("partial")
        try await server.configure(["corruptDownload": true])
        await #expect(throws: CloudContentError.checksum) { try await source.download(item, to: partial, progress: { _, _ in }) }
        try await server.configure(["corruptDownload": false])
        try await source.download(item, to: partial, progress: { _, _ in })
        #expect(try OneDriveContentHash.hash(partial) == file.quickXorHash)
    }
}

extension CloudOfflineStoreTests {
    @Test(arguments: [0, 4])
    func rangeWritersCannotTruncateLinks(_ total: Int) async throws {
        let scratch = try Scratch(), fm = FileManager.default
        let target = try scratch.file("target", "unrelated")
        for hardLink in [false, true] {
            let partial = scratch.url.appendingPathComponent(UUID().uuidString)
            if hardLink { try fm.linkItem(at: target, to: partial) } else { try fm.createSymbolicLink(at: partial, withDestinationURL: target) }
            let record = DropboxOperation(operationID: UUID(), kind: "download", path: "test")
            await #expect(throws: (any Error).self) {
                try await CloudRangeDownload.run(
                    total: Int64(total), partial: partial, record: record, context: .init(), maximumConnections: 1,
                    save: { _ in Issue.record("Unexpected journal checkpoint") },
                    fetch: { _, _ in
                        Issue.record("Unexpected network request"); throw URLError(.badServerResponse)
                    })
            }
            #expect(try Data(contentsOf: target) == Data("unrelated".utf8))
        }
    }
}

extension CloudOfflineStoreTests {
    @Test(.timeLimit(.minutes(1))) func sameRevisionDifferentFormatsCannotShareAFlight() async throws {
        let source = FakeContentSource(), scratch = try Scratch()
        let store = try store(source, scratch)
        var captures = source.capturedDownloads.makeAsyncIterator()
        var doc = source.add("one", text: "docx bytes")
        doc.name = "one.docx"; doc.export = "docx"
        let first = doc
        source.holdsDownloads = true
        let firstFetch = Task { try await store.fetch(first) }
        defer { firstFetch.cancel(); source.holdsDownloads = false }
        try #require(await captures.next() == first)
        var pdf = source.add("one", text: "pdf bytes")
        pdf.name = "one.pdf"; pdf.export = "pdf"
        let second = pdf
        let secondFetch = Task { try await store.fetch(second) }
        defer { secondFetch.cancel() }
        while await store.snapshot().items["one"]?.export != second.export {
            try Task.checkCancellation()
            await Task.yield()
        }
        source.holdsDownloads = false
        _ = try await firstFetch.value
        let copy = try await secondFetch.value
        #expect(source.downloads == 2 && copy.pathExtension == "pdf")
        #expect(try Data(contentsOf: copy) == Data("pdf bytes".utf8))
    }
}

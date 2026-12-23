import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct ReviewedTrashTests {
    private func copies(_ scratch: Scratch) throws -> ReviewedTrash {
        let urls = try ["keep", "first", "second"].map { try scratch.file($0, "contents") }
        let group = DuplicateGroup(
            digest: try FileChecksums.digest(urls[0]),
            files: try urls.map { DuplicateFile(entry: try PhysicalTreeScanner.entry($0)) })
        return try ReviewedTrash.duplicates([group], marked: Set(urls.dropFirst()), cancellation: DiskCancellation())
    }

    private func execute(_ review: ReviewedTrash, move: @escaping (URL) throws -> URL?) throws -> [URL] {
        let job = FileJob(kind: .trash, sources: review.urls)
        job.trashItem = move
        review.bind(to: job)
        let result = try job.run()
        #expect(job.denied.isEmpty)
        #expect(job.untrashable.isEmpty)
        var moved: [URL] = []
        if case .trashed(let pairs) = result { moved = pairs.map(\.original) }
        #expect(job.errors.isEmpty == (moved == review.urls))
        return moved
    }

    @Test func changedKeeperOrReplacedCopyStopsBeforeMove() throws {
        for target in ["keep", "first", "second"] {
            let scratch = try Scratch(physical: true)
            let review = try copies(scratch)
            try FileManager.default.moveItem(at: scratch.path(target), to: scratch.path("original"))
            try scratch.file(target, "contents")
            let moved = try execute(review) { _ in
                Issue.record("Unexpected dispatch"); return nil
            }
            #expect(moved.isEmpty)
        }
    }

    @Test func keeperCheckedBetweenMovesAndPartialReceiptRetained() throws {
        let scratch = try Scratch(physical: true)
        let review = try copies(scratch)
        let moved = try execute(review) { source in
            let destination = scratch.path("receipt")
            try FileManager.default.moveItem(at: source, to: destination)
            try scratch.file("keep", "modified")
            return destination
        }
        #expect(moved == [scratch.path("first")])
        #expect(scratch.read("second") == "contents")
    }

    @Test func trashRefusalNeverFallsBack() throws {
        let scratch = try Scratch(physical: true)
        let review = try copies(scratch)
        for refusal in [nil, NSFeatureUnsupportedError, NSFileWriteNoPermissionError] {
            var calls = 0
            let moved = try execute(review) { _ in
                calls += 1
                if let refusal { throw NSError(domain: NSCocoaErrorDomain, code: refusal) }
                return nil
            }
            #expect(calls == 1)
            #expect(moved.isEmpty)
        }
    }

    private func cleanup(_ scratch: Scratch, select: Bool, shared: Bool = false, running: @escaping () -> [URL] = { [] }) throws -> ReviewedTrash {
        try scratch.file("Example.app/Contents/Info.plist", "same")
        try scratch.file("Library/Caches/test.example/data", "personal")
        try scratch.file("Library/Caches/Example/data", "uncertain")
        let app = CleanupApplication(url: scratch.path("Example.app"), bundleID: "test.example", name: "Example")
        let other = CleanupApplication(url: scratch.path("Another.app"), bundleID: app.bundleID, name: "Another")
        let review = AppCleanupScanner.scan(
            applications: [app], installed: CleanupCatalog(applications: [app]),
            libraries: [scratch.path("Library")])
        let originals = try ReviewedTrash.Items([app.url])
        let candidates = try ReviewedTrash.Items(review.candidates.map(\.url))
        let item = try #require(review.candidates.first { $0.canRemove })
        let uncertain = try #require(review.candidates.first { !$0.canRemove })
        #expect(throws: (any Error).self) {
            try ReviewedTrash.cleanup(
                originals: originals, candidates: candidates, review: review,
                selected: [uncertain.url], running: running, catalog: { _, _ in CleanupCatalog(applications: [app]) })
        }
        return try ReviewedTrash.cleanup(
            originals: originals, candidates: candidates,
            review: review, selected: select ? [item.url] : [],
            running: running,
            catalog: { _, live in
                CleanupCatalog(applications: shared || live.contains(other.url) ? [app, other] : [app])
            })
    }

    @Test func cleanupRefusesSameIDReplacementAndNewSharedOwnership() throws {
        for change in ["replace", "appOnly", "modify", "related", "shared"] {
            let scratch = try Scratch(physical: true)
            let review = try cleanup(scratch, select: change != "appOnly", shared: change == "shared")
            switch change {
            case "replace", "appOnly":
                try FileManager.default.moveItem(at: scratch.path("Example.app"), to: scratch.path("old"))
                try scratch.file("Example.app/Contents/Info.plist", "same")
            case "modify": try scratch.file("Example.app/Contents/Info.plist", "changed")
            case "related": try scratch.file("Library/Caches/test.example/data", "changed")
            default: break
            }
            let moved = try execute(review) { _ in
                Issue.record("Unexpected dispatch"); return nil
            }
            #expect(moved.isEmpty)
        }
    }

    @Test func cleanupMovesOnlyReviewedItemsWithReceipts() throws {
        let scratch = try Scratch(physical: true)
        let review = try cleanup(scratch, select: true)
        let moved = try execute(review) { source in
            let target = scratch.path("receipt-" + source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: target)
            return target
        }
        #expect(moved.map(\.lastPathComponent) == ["test.example", "Example.app"])
        #expect(scratch.read("Library/Caches/Example/data") == "uncertain")
    }

    @Test func nestedOwnerAndIncompleteCatalogKeepRelatedFiles() throws {
        let scratch = try Scratch(physical: true)
        let root = try scratch.folder("Apps")
        let app = CleanupApplication(url: scratch.path("Apps/Example.app"), bundleID: "test.example", name: "Example")
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": app.bundleID], format: .binary, options: 0)
        for folder in ["Example.app", "Vendor/Old/Example.app"] {
            let contents = try scratch.folder("Apps/\(folder)/Contents")
            try info.write(to: contents.appendingPathComponent("Info.plist"))
        }
        try scratch.file("Library/Caches/test.example/data", "shared")
        try scratch.symlink("Apps/loop", to: root.path)
        let catalog = AppCleanupScanner.catalog(roots: [root], signingInfo: { _ in ([], true) })
        #expect(catalog.identitiesComplete)
        #expect(catalog.groupOwnershipComplete)  // Optional helper folders are absent.
        let plugins = try scratch.folder("Apps/Example.app/Contents/PlugIns/Hidden")
        try scratch.folder("Apps/Example.app/Contents/PlugIns/Hidden/Helper.appex")
        try #require(chmod(plugins.path, 0o000) == 0)
        defer { chmod(plugins.path, 0o755) }
        let restricted = AppCleanupScanner.catalog(roots: [root], signingInfo: { _ in ([], true) })
        #expect(!restricted.groupOwnershipComplete)
        #expect(catalog.applications.count == 2)
        let libraries = [scratch.path("Library")]
        let shared = AppCleanupScanner.scan(applications: [app], installed: catalog, libraries: libraries)
        #expect(shared.candidates.isEmpty)

        try FileManager.default.moveItem(at: scratch.path("Apps/Vendor"), to: scratch.path("old"))
        try scratch.folder("Apps/Vendor/Malformed.app")
        let partial = AppCleanupScanner.catalog(roots: [root], signingInfo: { _ in ([], true) })
        #expect(!partial.identitiesComplete)
        let uncertain = AppCleanupScanner.scan(applications: [app], installed: partial, libraries: libraries)
        #expect(uncertain.candidates.count == 1)
        #expect(uncertain.candidates.filter { $0.canRemove }.isEmpty)
    }

    @Test func cleanupRefreshesRunningAppsBeforeDispatch() throws {
        let scratch = try Scratch(physical: true)
        var live: [URL] = []
        var snapshots = 0
        let reviewed = try cleanup(scratch, select: true) {
            snapshots += 1
            return live
        }
        #expect(snapshots == 0)
        live = [scratch.path("Another.app")]
        let moved = try execute(reviewed) { _ in
            Issue.record("Moved newly shared data"); return nil
        }
        #expect(snapshots == 1 && moved.isEmpty)
        #expect(scratch.read("Library/Caches/test.example/data") == "personal")
        #expect(scratch.read("Example.app/Contents/Info.plist") == "same")
    }

    @Test func reviewedUndoRequiresOriginalIdentity() throws {
        for change in ["none", "replacement", "linked", "during"] {
            let scratch = try Scratch(physical: true)
            let first = try scratch.file("a", "original")
            let second = try scratch.file("b", "second")
            let reviewed = try ReviewedTrash(ReviewedTrash.Items([first, second]))
            let one = scratch.path("receipt-a"), two = scratch.path("receipt-b")
            let fm = FileManager.default
            try fm.moveItem(at: first, to: one)
            try fm.moveItem(at: second, to: two)
            let record = UndoRecord.trashed([(first, one), (second, two)])
            let receipts = reviewed.receipts(for: record)
            func replace() throws {
                try fm.moveItem(at: one, to: scratch.path("elsewhere"))
                if change == "linked" {
                    try scratch.symlink("receipt-a", to: scratch.path("elsewhere").path)
                } else {
                    try scratch.file("receipt-a", "replacement")
                }
            }
            if change == "replacement" || change == "linked" { try replace() }
            var moves: [URL] = []
            do {
                _ = try receipts.restore(record) { from, to in
                    moves.append(from)
                    try fm.moveItem(at: from, to: to)
                    if change == "during" && from == two { try replace() }
                }
                #expect(change == "none")
                #expect(scratch.read("a") == "original" && scratch.read("b") == "second")
            } catch {
                #expect(change != "none")
                #expect(moves == (change == "during" ? [two, second] : []))
                #expect(scratch.read("elsewhere") == "original")
                #expect(scratch.read("receipt-b") == "second")
                #expect(scratch.read("a") == nil && scratch.read("b") == nil)
                #expect(scratch.read("receipt-a") == (change == "linked" ? "original" : "replacement"))
            }
        }
    }

    @Test func partialUndoPreventsPathOnlyRedoForEachReviewedPair() throws {
        let scratch = try Scratch(physical: true)
        var receipts = ReviewedTrash.Receipts()
        let first = scratch.path("original"), second = scratch.path("second")
        let one = scratch.path("receipt1"), two = scratch.path("receipt2")
        receipts.record(.trashed([(first, one), (second, two)]))
        let unrelated = receipts.consumed(by: .moved([(one, second)]))
        let partial = receipts.consumed(by: .moved([(two, second)]))
        let remaining = receipts.consumed(by: .moved([(one, first)]))
        let ordinary = receipts.consumed(by: .moved([(one, first)]))
        #expect(!unrelated && partial && remaining && !ordinary)
    }
}

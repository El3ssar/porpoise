#if M10_OUTAGES
import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@MainActor @Suite(.isolatedSettings, .serialized)
struct ConnectedDiscardTests {
    private func fixture(_ scratch: Scratch, kind: String = "move", stamp: Date? = nil, staged: URL? = nil) throws
        -> (FileOperationsController, CloudTransferJournal, CloudTransferRecord, RecoveryPlan)
    {
        let controller = makeController(ScriptedUI())
        controller.journals = JournalStore(folder: scratch.path("local"))
        controller.transferStages = TransferStageJournal(folder: scratch.path("stages"))
        controller.driveJournals = DriveMutationJournal(folder: scratch.path("drive"))
        controller.history = OperationHistory(file: scratch.path("history.jsonl"))
        let origin = CloudTransferJournal.at(scratch.path("original"))
        controller.cloudTransferJournals = [origin]
        let source = try scratch.file("source.txt", "keep the original")
        let folder = DropboxLocation(accountID: UUID()).url
        var record = CloudTransferRecord(operationID: UUID(), kind: kind, source: source, destinationFolder: folder)
        record.batchID = UUID()
        record.childOperationID = UUID()
        record.topLevel = true
        record.phase = .transferring
        if let staged {
            record.stagingURL = staged
            record.stagingFingerprint = try #require(JobJournal.Fingerprint(staged))
        }
        try origin.save(record)
        if let stamp {
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file(origin, record.operationID).path)
        }
        let plans = controller.recoveryPlans()
        try #require(plans.count == 1)
        let plan = try #require(plans.first)
        try #require(plan.id == record.operationID && plan.cloudBatchID == record.batchID)
        try #require(plan.cloudOperations == [source: record.operationID])
        try #require(plan.kind.rawValue == kind && plan.destination == folder)
        return (controller, origin, record, plan)
    }

    private func file(_ journal: CloudTransferJournal, _ id: UUID) -> URL {
        journal.folder.appendingPathComponent(id.uuidString + ".json")
    }

    @Test func stalePlanPreservesReplacement() throws {
        for changed in ["batch", "missingBatch", "operation", "kind", "source", "destination", "topLevel"] {
            let scratch = try Scratch()
            let (controller, origin, original, plan) = try fixture(scratch)
            let path = file(origin, original.operationID)
            var replacement = original
            switch changed {
            case "batch": replacement.batchID = UUID()
            case "missingBatch": replacement.batchID = nil
            case "kind": replacement.kind = "copy"
            case "source": replacement.source = try scratch.file("different.txt", "unrelated")
            case "destination": replacement.destinationFolder = DropboxLocation(accountID: UUID()).url
            case "topLevel": replacement.topLevel = false
            case "operation":
                var other = CloudTransferRecord(operationID: UUID(), kind: original.kind,
                                                source: original.source, destinationFolder: original.destinationFolder)
                other.batchID = original.batchID
                other.topLevel = true
                other.phase = original.phase
                other.childOperationID = original.childOperationID
                replacement = other
            default: throw CloudJournalError.invalidRecord
            }
            if changed == "operation" {
                try JSONEncoder().encode(replacement).write(to: path, options: .atomic)
            } else {
                try origin.save(replacement)
            }
            let before = try Data(contentsOf: path)
            let files = try FileManager.default.contentsOfDirectory(atPath: origin.folder.path).sorted()
            controller.discard(plan, confirmDeferred: true)
            #expect(try Data(contentsOf: path) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: origin.folder.path).sorted() == files)
            #expect(try Data(contentsOf: original.source) == Data("keep the original".utf8))
            if changed == "source" { #expect(try Data(contentsOf: replacement.source) == Data("unrelated".utf8)) }
        }
    }

    @Test(arguments: ["child", "missingChild", "sameStatChild", "download", "pendingRemoval", "committed",
                      "done", "staging", "revision", "receipt", "target", "native", "skip", "active"])
    func changedGenerationPreservesEvidence(_ change: String) throws {
        let scratch = try Scratch()
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let (controller, origin, original, plan) = try fixture(scratch, stamp: stamp)
        let path = file(origin, original.operationID)
        let staged = try scratch.file("separate/staged.txt", "keep the staged bytes")
        let other = DropboxLocation(accountID: UUID(), itemID: "id:changed").url
        let child = try #require(original.childOperationID)
        var replacement = original
        switch change {
        case "child", "sameStatChild": replacement.childOperationID = UUID()
        case "missingChild": replacement.childOperationID = nil
        case "download": replacement.downloadOperationID = UUID()
        case "pendingRemoval": replacement.phase = .sourceRemovalPending
        case "committed": replacement.phase = .committed
        case "done": replacement.phase = .done
        case "staging":
            replacement.stagingURL = staged
            replacement.stagingFingerprint = try #require(JobJournal.Fingerprint(staged))
        case "revision": replacement.sourceRevision = "newer"
        case "receipt": replacement.receipt = .init(url: other, snapshot: nil, sourceRemoved: true)
        case "target": replacement.targetURL = other
        case "native": replacement.native = true
        case "skip": replacement.skipped = true
        case "active": try origin.claim(original.operationID, accounts: [], control: JobControl())
        default: throw CloudJournalError.invalidRecord
        }
        defer { if change == "active" { origin.release(original.operationID) } }
        if change == "sameStatChild" {
            // An in-place child substitution can keep size, timestamp and inode unchanged.
            let initial = try #require(JobJournal.Fingerprint(path))
            let bytes = try Data(contentsOf: path)
            let range = try #require(bytes.range(of: Data(child.uuidString.utf8)))
            let handle = try FileHandle(forWritingTo: path)
            try handle.seek(toOffset: UInt64(range.lowerBound))
            try handle.write(contentsOf: Data(try #require(replacement.childOperationID).uuidString.utf8))
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path.path)
            try #require(JobJournal.Fingerprint(path) == initial)
            try #require(try origin.load(original.operationID)?.childOperationID == replacement.childOperationID)
        } else if change != "active" {
            try origin.save(replacement)
        }
        let current = try #require(try origin.load(original.operationID))
        try #require(current.operationID == original.operationID && current.batchID == original.batchID)
        try #require(current.kind == original.kind && current.source == original.source)
        try #require(current.destinationFolder == original.destinationFolder && current.topLevel)
        let evidence = [path, original.source, staged]
        let bytes = try evidence.map { try Data(contentsOf: $0) }
        let identities = try evidence.map { url in try #require(JobJournal.Fingerprint(url)) }
        let names = try FileManager.default.contentsOfDirectory(atPath: origin.folder.path).sorted()
        let writes = Counter()
        origin.observeReplacement = { _, _ in writes.add() }
        defer { origin.observeReplacement = nil }
        for confirmed in [false, true] {
            controller.discard(plan, confirmDeferred: confirmed)
            #expect(writes.value == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: origin.folder.path).sorted() == names)
            for (index, url) in evidence.enumerated() {
                #expect(try Data(contentsOf: url) == bytes[index])
                #expect(JobJournal.Fingerprint(url) == identities[index])
            }
        }
    }

    @Test(arguments: ["copy", "move"], ["removed", "unreadable", "inaccessibleFolder", "malformed"])
    func missingOrUnreadablePreservesEvidence(_ kind: String, _ change: String) throws {
        let scratch = try Scratch(), fm = FileManager.default
        let staged = try scratch.file("separate/staged.txt", "keep the staged bytes")
        let (controller, origin, record, plan) = try fixture(scratch, kind: kind, staged: staged)
        let path = file(origin, record.operationID)
        let original = try Data(contentsOf: path)
        // Keep the reviewed origin registered. A readable duplicate must never become a fallback.
        let other = CloudTransferJournal.at(scratch.path("duplicate"))
        try other.save(record)
        controller.cloudTransferJournals = [origin, other]
        let duplicate = file(other, record.operationID)
        let protected = [record.source, staged, duplicate]
        let bytes = try protected.map { try Data(contentsOf: $0) }
        let identities = try protected.map { url in try #require(JobJournal.Fingerprint.root(url)) }
        let bad = Data("{".utf8)
        let denied = change == "inaccessibleFolder" ? origin.folder : path
        let restricted = change == "unreadable" || change == "inaccessibleFolder"
        let permissions = try fm.attributesOfItem(atPath: denied.path)[.posixPermissions] as? NSNumber
        let restore = try #require(permissions)
        let modeWhileDenied = change == "unreadable" ? 0o200 : 0
        if restricted {
            try fm.setAttributes([.posixPermissions: modeWhileDenied], ofItemAtPath: denied.path)
        } else if change == "removed" {
            try fm.removeItem(at: path)
        } else {
            try bad.write(to: path)
        }
        defer {
            if restricted { try? fm.setAttributes([.posixPermissions: restore], ofItemAtPath: denied.path) }
        }
        let folders = [origin.folder, other.folder]
        let folderIDs = try folders.map { url in try #require(JobJournal.Fingerprint.root(url)) }
        let recordID = JobJournal.Fingerprint.root(path)
        func checkOrigin() throws {
            if restricted {
                let mode = try fm.attributesOfItem(atPath: denied.path)[.posixPermissions] as? NSNumber
                try #require(mode?.intValue == modeWhileDenied)
                #expect(throws: (any Error).self) { _ = try Data(contentsOf: path) }
            } else if change == "removed" {
                #expect(try fm.contentsOfDirectory(atPath: origin.folder.path).isEmpty)
                #expect(!fm.fileExists(atPath: path.path))
            } else {
                #expect(try Data(contentsOf: path) == bad)
            }
            #expect(JobJournal.Fingerprint.root(path) == recordID)
        }
        try checkOrigin()
        let writes = Counter()
        origin.observeReplacement = { _, _ in writes.add() }
        other.observeReplacement = { _, _ in writes.add() }
        defer { origin.observeReplacement = nil; other.observeReplacement = nil }
        for confirmed in [false, true] {
            controller.discard(plan, confirmDeferred: confirmed)
            #expect(writes.value == 0)
            try checkOrigin()
            for (index, url) in folders.enumerated() {
                #expect(JobJournal.Fingerprint.root(url) == folderIDs[index])
            }
            for (index, url) in protected.enumerated() {
                #expect(try Data(contentsOf: url) == bytes[index])
                #expect(JobJournal.Fingerprint.root(url) == identities[index])
            }
        }
        if restricted {
            try fm.setAttributes([.posixPermissions: restore], ofItemAtPath: denied.path)
            #expect(try Data(contentsOf: path) == original)
        }
    }

    @Test(arguments: ["copy", "move"])
    func identicalReplacementNeedsFreshReview(_ kind: String) throws {
        let scratch = try Scratch()
        let staged = try scratch.file("separate/staged.txt", "keep the staged bytes")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let (controller, origin, record, stale) = try fixture(scratch, kind: kind, stamp: stamp, staged: staged)
        let path = file(origin, record.operationID)
        let reviewed = try #require(JobJournal.Fingerprint.root(path))
        let bytes = try Data(contentsOf: path)
        // Keep the reviewed inode open so replacing the pathname cannot reuse it.
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        try bytes.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: stamp, .posixPermissions: 0o600], ofItemAtPath: path.path)
        let replacement = try #require(JobJournal.Fingerprint.root(path))
        try #require(replacement.inode != reviewed.inode && replacement.generation != reviewed.generation)
        try #require(replacement.modified == reviewed.modified && replacement.size == reviewed.size)
        try #require(try Data(contentsOf: path) == bytes)
        try #require(try handle.readToEnd() == bytes)
        let sourceID = try #require(JobJournal.Fingerprint.root(record.source))
        let stageID = try #require(JobJournal.Fingerprint.root(staged))
        let names = try FileManager.default.contentsOfDirectory(atPath: origin.folder.path).sorted()
        let writes = Counter()
        origin.observeReplacement = { _, _ in writes.add() }
        defer { origin.observeReplacement = nil }
        func checkFiles() throws {
            #expect(try Data(contentsOf: record.source) == Data("keep the original".utf8))
            #expect(try Data(contentsOf: staged) == Data("keep the staged bytes".utf8))
            #expect(JobJournal.Fingerprint.root(record.source) == sourceID)
            #expect(JobJournal.Fingerprint.root(staged) == stageID)
            #expect(try FileManager.default.contentsOfDirectory(atPath: origin.folder.path).sorted() == names)
        }
        for confirmed in [false, true] {
            controller.discard(stale, confirmDeferred: confirmed)
            #expect(writes.value == 0)
            #expect(try Data(contentsOf: path) == bytes)
            #expect(JobJournal.Fingerprint.root(path) == replacement)
            try checkFiles()
        }
        // The replacement is valid in its own right. Only reviewing it again authorizes discard.
        let plans = controller.recoveryPlans()
        try #require(plans.count == 1)
        let fresh = try #require(plans.first)
        try #require(fresh.id == stale.id && fresh.cloudBatchID == stale.cloudBatchID)
        // A later review of the same ID must not reauthorize a stale dialog.
        controller.discard(stale, confirmDeferred: true)
        #expect(writes.value == 0)
        #expect(try Data(contentsOf: path) == bytes)
        #expect(JobJournal.Fingerprint.root(path) == replacement)
        try checkFiles()
        controller.discard(fresh, confirmDeferred: true)
        #expect(writes.value == 1)
        let retired = try #require(try origin.load(record.operationID))
        #expect(retired.phase == .done && retired.childOperationID == record.childOperationID)
        #expect(retired.stagingURL == staged && retired.stagingFingerprint == record.stagingFingerprint)
        try checkFiles()
    }

    @Test func duplicateOperationPreservesUnrelatedJournal() throws {
        for scenario in ["differentBatch", "sameIdentity", "originAbsent", "originReplaced"] {
            let scratch = try Scratch()
            let (controller, origin, record, plan) = try fixture(scratch)
            let other = CloudTransferJournal.at(scratch.path("other"))
            var duplicate = record
            if scenario == "differentBatch" { duplicate.batchID = UUID() }
            try other.save(duplicate)
            let otherPath = file(other, record.operationID)
            let originalPath = file(origin, record.operationID)
            let before = try Data(contentsOf: otherPath)
            if scenario == "originReplaced" {
                var replacement = record
                replacement.batchID = UUID()
                try origin.save(replacement)
            }
            let retained = try Data(contentsOf: originalPath)
            controller.cloudTransferJournals = scenario == "originAbsent" ? [other] : [other, origin]
            controller.discard(plan)
            #expect(try Data(contentsOf: otherPath) == before)
            if scenario == "originAbsent" || scenario == "originReplaced" {
                #expect(try Data(contentsOf: originalPath) == retained)
            } else {
                let saved = try #require(try origin.load(record.operationID))
                #expect(saved.phase == .done)
            }
            #expect(try Data(contentsOf: record.source) == Data("keep the original".utf8))
        }
    }

    @Test func validDiscardRetiresOnlySelectedRecord() throws {
        for kind in ["copy", "move"] {
            let scratch = try Scratch()
            let (controller, origin, record, plan) = try fixture(scratch, kind: kind)
            var sibling = CloudTransferRecord(operationID: UUID(), kind: kind, source: record.source,
                                              destinationFolder: record.destinationFolder)
            sibling.batchID = record.batchID
            sibling.topLevel = true
            sibling.phase = .transferring
            try origin.save(sibling)
            let siblingPath = file(origin, sibling.operationID)
            let before = try Data(contentsOf: siblingPath)
            controller.discard(plan)
            let saved = try #require(try origin.load(record.operationID))
            #expect(saved.phase == .done && saved.topLevel && saved.operationID == record.operationID)
            #expect(saved.kind == kind && saved.batchID == record.batchID && saved.source == record.source)
            #expect(saved.destinationFolder == record.destinationFolder && saved.childOperationID == record.childOperationID)
            #expect(try Data(contentsOf: siblingPath) == before)
            #expect(controller.recoveryPlans().map { $0.id } == [sibling.operationID])
            #expect(try Data(contentsOf: record.source) == Data("keep the original".utf8))
        }
    }
}
#endif

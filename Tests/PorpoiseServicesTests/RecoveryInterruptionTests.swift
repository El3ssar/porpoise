import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings)
struct RecoveryInterruptionTests {
    private func controller(_ scratch: Scratch, ui: ScriptedUI = ScriptedUI()) -> FileOperationsController {
        let c = makeController(ui)
        c.journals = JournalStore(folder: scratch.path("jobs"))
        c.transferStages = TransferStageJournal(folder: scratch.path("stages"))
        c.driveJournals = DriveMutationJournal(folder: scratch.path("drive"))
        c.history = OperationHistory(file: scratch.path("history.jsonl"))
        c.cloudTransferJournals = []
        c.volumeRoots = { [] }
        c.prepareJob = { $0.allowsClone = false }
        return c
    }

    private func crashProbe(_ s: Scratch, mode: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/MoveRecoveryProbe")
        process.arguments = [s.url.path, mode]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        try #require(process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL)
    }

    @Test func durableCheckpointSurvivesProcessDeathExactlyOnce() async throws {
        let s = try Scratch()
        let source = try s.file("source", "move these bytes")
        let unrelated = try s.file("destination/unrelated", "keep")
        let target = s.path("destination/source")
        try await crashProbe(s, mode: "move-placed")
        let fresh = controller(s)
        let plan = try #require(fresh.recoveryPlans().first)
        try #require(plan.kind == .move && plan.unfinishedMoves.count == 1 && plan.canResume)
        #expect(plan.remainingCount == 1 && plan.completedCount == 0)
        #expect(s.read("source") == "move these bytes" && s.read("destination/source") == "move these bytes")
        let published = try #require(JobJournal.Fingerprint.snapshot(target))
        var results: [URL]?
        fresh.recover(plan, window: nil) { results = $0 }
        try #require(await poll { results != nil })
        #expect(results == [source] && !FileJob.itemExists(at: source))
        let again = controller(s)
        #expect(again.recoveryPlans().isEmpty)
        #expect(try again.transferStages.store.all().isEmpty)
        try s.file("source", "arrival")
        results = nil
        again.recover(plan, window: nil) { results = $0 }
        try #require(await poll { results != nil })
        #expect(results == [] && s.read("source") == "arrival")
        #expect(published.matches(target) && s.read("destination/source") == "move these bytes")
        #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
    }

    @Test(arguments: ["job-checkpoint", "mid-write"])
    func durableCopyPrefixSurvivesProcessDeath(_ mode: String) async throws {
        let s = try Scratch()
        let source = try s.randomFile("source", size: 32 << 20, seed: 39)
        let destination = try s.folder("destination")
        let unrelated = try s.file("destination/unrelated", "do not change")
        let bytes = try Data(contentsOf: source)
        try await crashProbe(s, mode: mode)
        let ui = ScriptedUI()
        let fresh = controller(s, ui: ui)
        let plan = try #require(fresh.recoveryPlans().first)
        let events = try Data(contentsOf: s.path("jobs/\(plan.id.uuidString).events.jsonl"))
        #expect(events.filter { $0 == 10 }.count == 2)
        #expect((events.last == 10) == (mode == "mid-write"))
        #expect(plan.journal?.items.first?.stagingWasAbsent == true)
        let point = try #require(plan.resumePoints[source])
        try #require(point.offset > 0 && point.offset < Int64(bytes.count))
        let partial = try Data(contentsOf: point.staging)
        #expect(partial == bytes.prefix(partial.count))
        #expect(partial.count < bytes.count)
        #expect((Int64(partial.count) > point.offset) == (mode == "mid-write"))
        let inode = try #require(JobJournal.Fingerprint(point.staging)?.inode)
        var starts = 0
        ui.onJobStarted = { job in
            starts += 1
            #expect(job.resumePoints[source] == point)
        }
        var results: [URL]?
        fresh.recover(plan, window: nil) { results = $0 }
        try #require(await poll { results != nil })
        let output = destination.appendingPathComponent("source")
        #expect(results == [output])
        #expect(JobJournal.Fingerprint(output)?.inode == inode)
        #expect(controller(s).recoveryPlans().isEmpty)
        var replayed = false
        fresh.recover(plan, window: nil) { _ in replayed = true }
        try #require(await poll { replayed })
        #expect(starts == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted() == ["source", "unrelated"])
        #expect(try Data(contentsOf: output) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try Data(contentsOf: unrelated) == Data("do not change".utf8))
    }

    @Test(arguments: ["intact", "damaged", "unrelatedTail", "afterPlan", "linked", "wrongBirth"])
    func discardChecksGrowingPartial(_ change: String) async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        let source = try s.file("source", "original bytes")
        let destination = try s.folder("out")
        let stage = s.path("out/.source.porpoise-12345678")
        var journal = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        journal.apply(.started(index: 0, staging: stage))
        try Data("orig".utf8).write(to: stage)
        journal.apply(.copied(index: 0, point: ResumePoint(staging: stage, offset: 4)))
        if change == "wrongBirth" { journal.items[0].stagingFingerprint?.birth = "different" }
        try c.journals.persist(journal)
        let handle = try FileHandle(forWritingTo: stage)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((change == "unrelatedTail" ? "mine" : "inal").utf8))
        if change == "damaged" {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data("EVIL".utf8))
        }
        if change == "linked" { try FileManager.default.linkItem(at: stage, to: s.path("alias")) }
        let plan = try #require(c.recoveryPlans().first)
        #expect((plan.resumePoints[source] != nil) == (change != "linked" && change != "wrongBirth"))
        if change == "afterPlan" { try handle.write(contentsOf: Data("!".utf8)) }
        try handle.close()
        let bytes = try Data(contentsOf: stage)
        c.discard(plan)
        try #require(await poll { c.journals.all().isEmpty })
        if change == "intact" {
            #expect(!FileJob.itemExists(at: stage))
        } else {
            #expect(try Data(contentsOf: stage) == bytes)
            #expect(await poll { (plan.notes + ui.errors).contains { $0.contains(stage.path) } })
        }
        #expect(s.read("source") == "original bytes")
    }

    @Test func generationsIgnoreMountDeviceNumbers() throws {
        let s = try Scratch()
        let folder = try s.folder("folder")
        let child = try s.file("folder/child", "bytes")
        for url in [folder, child] {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            let stamp = JobJournal.Fingerprint.metadata(info)
            info.st_dev ^= 1
            #expect(JobJournal.Fingerprint.metadata(info) == stamp)
            info.st_ctimespec.tv_nsec ^= 1
            #expect(JobJournal.Fingerprint.metadata(info) != stamp)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func missingOrRecreatedParentOnlyBlocksItsItem(_ afterPlanning: Bool, _ recreate: Bool) async throws {
        let s = try Scratch()
        let c = controller(s)
        let missing = try s.file("input/first", "original")
        let sibling = try s.file("available/second", "move")
        let destination = try s.folder("out")
        let job = JobJournal(id: UUID(), kind: .move, sources: [missing, sibling], destination: destination)
        try c.journals.persist(job)
        let before = try #require(c.recoveryPlans().first)
        try FileManager.default.moveItem(at: s.path("input"), to: s.path("elsewhere"))
        if recreate { try s.file("input/first", "arrival") }
        let current = try #require(c.recoveryPlans().first)
        #expect(!current.isDeferred && current.canResume && current.sources == [sibling])
        var finished = false
        c.recover(afterPlanning ? before : current, window: nil) { _ in finished = true }
        try #require(await poll { finished })
        let review = try #require(controller(s).recoveryPlans().first)
        #expect(review.remainingCount == 1 && review.completedCount == 1 && !review.canResume && !review.isDeferred)
        #expect(s.read("elsewhere/first") == "original" && s.read("out/second") == "move")
        if recreate { #expect(s.read("input/first") == "arrival") }
        #expect(!FileJob.itemExists(at: s.path("out/first")))
    }

    @Test func offlineSourceWaitsWhileVerifiedSiblingResumes() async throws {
        let s = try Scratch()
        let volume = try s.folder("volume")
        let first = try s.file("volume/first", "offline")
        let second = try s.file("local/second", "available")
        let destination = try s.folder("out")
        let lookup: JobJournal.VolumeLookup = { $0.path == volume.path ? "external" : "host" }
        let c = controller(s)
        c.transferStages = TransferStageJournal(folder: s.path("stages"), volumeUUID: lookup)
        try c.journals.persist(
            JobJournal(
                id: UUID(), kind: .copy, sources: [first, second], destination: destination, volumeUUID: lookup))
        try FileManager.default.moveItem(at: volume, to: s.path("detached"))
        let mixed = try #require(c.recoveryPlans().first)
        try #require(mixed.canResume && !mixed.isDeferred && mixed.sources == [second])
        #expect(mixed.remainingCount == 2)
        var finished = false
        c.recover(mixed, window: nil) { _ in finished = true }
        try #require(await poll { finished })
        let fresh = controller(s)
        fresh.transferStages = TransferStageJournal(folder: s.path("stages"), volumeUUID: lookup)
        let away = try #require(fresh.recoveryPlans().first)
        #expect(away.isDeferred && !away.canResume && away.completedCount == 1 && away.remainingCount == 1)
        #expect(s.read("out/second") == "available" && s.read("out/first") == nil)
        try FileManager.default.moveItem(at: s.path("detached"), to: volume)
        let back = try #require(fresh.recoveryPlans().first)
        try #require(back.canResume && back.sources == [first])
        var resumed = false
        fresh.recover(back, window: nil) { _ in resumed = true }
        try #require(await poll { resumed })
        #expect(s.read("out/first") == "offline" && s.read("out/second") == "available")
        #expect(fresh.recoveryPlans().isEmpty)
    }

    @Test(arguments: ["input", "out"])
    func uuidlessVolumeRecovery(_ mounted: String) async throws {
        let s = try Scratch()
        let source = try s.file("input/source", "original")
        let destination = try s.folder("out")
        let volume = s.path(mounted)
        // The parent exposed by disconnect belongs to the host filesystem.
        let lookup: JobJournal.VolumeLookup = { $0.path == volume.path ? nil : "host" }
        let job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination, volumeUUID: lookup)
        let identity = mounted == "out" ? job.destinationIdentity : job.items[0].parentIdentity
        #expect(identity?.volume.hasPrefix("mount:") == true)
        let c = controller(s)
        c.transferStages = TransferStageJournal(folder: s.path("stages"), volumeUUID: lookup)
        try c.journals.persist(job)
        let detached = s.path("offline")
        try FileManager.default.moveItem(at: volume, to: detached)
        let away = try #require(c.recoveryPlans().first)
        #expect(away.isDeferred && !away.canResume && away.remainingCount == 1)
        if mounted == "out" {
            #expect(away.notes.contains { $0.contains("drive") && $0.contains("offline") })
        }
        c.discard(away)
        #expect(c.journals.all() == [job])
        try FileManager.default.moveItem(at: detached, to: volume)
        let fresh = controller(s)
        fresh.transferStages = TransferStageJournal(folder: s.path("stages"), volumeUUID: lookup)
        let back = try #require(fresh.recoveryPlans().first)
        try #require(back.canResume && !back.isDeferred && back.sources == [source])
        var finished = false
        fresh.recover(back, window: nil) { _ in finished = true }
        try #require(await poll { finished })
        #expect(s.read("out/source") == "original" && s.read("input/source") == "original")
        #expect(fresh.recoveryPlans().isEmpty)
    }

    @Test(arguments: ["removed", "held", "changed"])
    func interruptionBeforeMoveFinished(_ state: String) throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let target = try s.file("out/source", "original")
        var job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        job.apply(.placed(index: 0, target: target))
        try c.journals.persist(job)
        let holding = s.path(".porpoise-removal-" + UUID().uuidString)
        let claimed = holding.appendingPathComponent("source")
        if state == "held" {
            try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: false)
            try c.transferStages.checkpoint(.claimed(holding: holding, source: source, target: target, verified: false))
            try FileManager.default.moveItem(at: source, to: claimed)
        } else {
            try FileManager.default.removeItem(at: source)
            if state == "changed" { try Data("arrival".utf8).write(to: target) }
        }
        let fresh = controller(s, ui: ScriptedUI(confirms: false))
        let plan = try #require(fresh.recoveryPlans().first)
        #expect(!plan.canResume && !plan.isDeferred)
        #expect(plan.completedCount == (state == "removed" ? 1 : 0))
        #expect(plan.remainingCount == (state == "removed" ? 0 : 1))
        if state == "held" {
            #expect(plan.notes.contains { $0.contains(claimed.path) })
            #expect(try Data(contentsOf: claimed) == Data("original".utf8))
        }
        fresh.discard(plan)
        #expect(fresh.recoveryPlans().isEmpty == (state == "removed"))
        #expect(s.read("out/source") == (state == "changed" ? "arrival" : "original"))
    }

    @Test func disconnectKeepsEvidenceUntilOriginalFolderReturns() async throws {
        let s = try Scratch()
        let c = controller(s)
        let sources = try (0..<5).map { try s.file("input/\($0)", "item \($0)") }
        let destination = try s.folder("volume")
        let original = try #require(JobJournal.FolderIdentity(destination))
        let lookup: JobJournal.VolumeLookup = { url in
            JobJournal.FolderIdentity(url) == original ? "backup" : "host"
        }
        c.transferStages = TransferStageJournal(folder: s.path("stages"), volumeUUID: lookup)
        var journal = JobJournal(id: UUID(), kind: .copy, sources: sources, destination: destination, volumeUUID: lookup)
        journal.apply(.finished(index: 0, outcome: .done))
        journal.apply(.finished(index: 1, outcome: .skipped))
        journal.apply(.finished(index: 2, outcome: .failed))
        journal.apply(.finished(index: 3, outcome: .cancelled))
        try c.journals.persist(journal)
        let before = try #require(c.recoveryPlans().first)
        let offline = s.path("detached")
        try FileManager.default.moveItem(at: destination, to: offline)
        c.recover(before, window: nil)
        let away = try #require(c.recoveryPlans().first)
        #expect(away.isDeferred && !away.canResume && away.remainingCount == 1)
        let direct = try #require(FileOperationsController.plan(journal, volumeUUID: lookup))
        #expect(direct.isDeferred && direct.notes == away.notes)
        #expect(away.notes.contains { $0.contains("offline") && $0.contains("Discard") })
        #expect(away.completedCount == 1 && away.skippedCount == 1 && away.failedCount == 1 && away.cancelledCount == 1)
        c.discard(away)
        try s.file("volume/4", "other drive")
        #expect(c.recoveryPlans().first?.isDeferred == true)
        try FileManager.default.moveItem(at: destination, to: s.path("other"))
        try FileManager.default.moveItem(at: offline, to: destination)
        let back = try #require(c.recoveryPlans().first)
        #expect(back.canResume && back.id == before.id && back.sources == [sources[4]])
        var done = false
        c.recover(back, window: nil) { _ in done = true }
        try #require(await poll { done })
        #expect(s.read("volume/4") == "item 4" && s.read("other/4") == "other drive")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["4"])
        #expect(c.recoveryPlans().isEmpty)
    }

    @Test func rejectedHandoffKeepsJournalWithoutReportingAWriteFailure() async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        let source = try s.file("source", "keep")
        let destination = try s.folder("out")
        let job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: destination)
        try c.journals.persist(job)
        c.volumeRoots = { [source.standardizedFileURL.path] }
        let plan = try #require(c.recoveryPlans().first)
        var finished = false
        c.recover(plan, window: nil) { _ in finished = true }
        try #require(await poll { finished })
        c.journals.flush()
        await Task.yield()
        #expect(ui.errors.count == 1 && ui.errors.first?.contains("Disks") == true)
        #expect(c.journals.all() == [job])
        #expect(s.read("source") == "keep")
    }

    @Test func replacementPublicationDoesNotClaimAMoveSource() throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let target = try s.file("out/source", "original")
        var job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        job.apply(.placed(index: 0, target: target))
        try c.journals.persist(job)
        let holding = try s.folder(".porpoise-replaced-" + UUID().uuidString)
        let incoming = try s.file("incoming", "replacement")
        try c.transferStages.publicationCheckpoint(.protecting(holding: holding, original: source, incoming: incoming))
        let plan = try #require(c.recoveryPlans().first)
        #expect(plan.unfinishedMoves.map(\.source) == [source])
        #expect(plan.notes.isEmpty)
        #expect(s.read("incoming") == "replacement" && s.read("source") == "original")
    }

    @Test func cancellingQueuedRecoveryCompletesOnceAndKeepsTheRecord() throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let folder = try s.folder("out")
        let journal = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: folder)
        try c.journals.persist(journal)
        let plan = try #require(c.recoveryPlans().first)
        c.concurrency = 1
        let busy = Activity(kind: .copy, sources: [], destination: folder, job: nil)
        busy.state = .running
        c.activities.append(busy)
        var completions: [[URL]] = []
        c.recover(plan, window: nil) { completions.append($0) }
        let queued = try #require(c.activities.last)
        try #require(queued.state == .queued)
        c.cancel(queued)
        c.startQueued()
        #expect(completions == [[]])
        #expect(c.journals.all() == [journal])
        #expect(s.read("source") == "original" && !FileJob.itemExists(at: s.path("out/source")))
    }

    @Test func cancellationBeforeHandoffKeepsCheckpoint() async throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let destination = try s.folder("destination")
        let journal = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        try c.journals.persist(journal)
        let plan = try #require(c.recoveryPlans().first)
        let reached = Flag(), go = DispatchSemaphore(value: 0)
        defer { go.signal() }
        c.journals.writeFault = { _ in
            reached.set()
            _ = go.wait(timeout: .now() + 30)
        }
        var completions: [[URL]] = []
        c.recover(plan, window: nil) { completions.append($0) }
        try #require(await poll { reached.isSet })
        let activity = try #require(c.activities.first)
        c.cancel(activity)
        go.signal()
        try #require(await poll { activity.state == .cancelled && !completions.isEmpty })
        #expect(completions == [[]])
        #expect(controller(s).recoveryPlans().map(\.id) == [plan.id])
        #expect(!FileJob.itemExists(at: s.path("destination/source")))
        #expect(s.read("source") == "original")
    }

    @Test func renameCheckpointsNeedOnlyTheRoot() throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.folder("source")
        try s.file("source/sub/child", "unchanged")
        let destination = try s.folder("out")
        let target = s.path("out/source")
        let job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: destination)
        let root = try #require(job.items.first?.fingerprint)
        #expect(root.directoryStamp != nil && root.generation == nil)
        try c.journals.persist(job)
        c.journals.record(.started(index: 0, staging: nil), id: job.id)
        try FileManager.default.moveItem(at: source, to: target)
        c.journals.record(.placed(index: 0, target: target), id: job.id)
        let plan = try #require(controller(s).recoveryPlans().first)
        #expect(plan.completedCount == 1 && plan.remainingCount == 0 && !plan.canResume)
        #expect(plan.journal?.items.first?.targetFingerprint == nil)
        #expect(s.read("out/source/sub/child") == "unchanged")
    }

    @Test(arguments: [FileOperationKind.trash, .delete, .move])
    func unverifiableTreeLeavesVerifiedSiblingResumable(_ kind: FileOperationKind) throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.folder("source")
        try s.file("source/child", "original")
        let sibling = try s.file("sibling", "known")
        let destination = try s.folder("out")
        let job = JobJournal(id: UUID(), kind: kind, sources: [source, sibling], destination: kind == .move ? destination : nil)
        try c.journals.persist(job)
        try s.file("source/child", "edited")
        let plan = try #require(c.recoveryPlans().first)
        #expect(!plan.isDeferred && plan.canResume && plan.remainingCount == 2)
        #expect(plan.sources == [sibling] && !plan.notes.isEmpty)
        let result = LocalRecoveryRunner(plan: plan, control: JobControl()).run()
        #expect(!result.stopped && result.sources == [sibling])
        #expect(s.read("source/child") == "edited")
    }

    @Test(arguments: [false, true])
    func intactClaimReturnsToOriginalPathWhenChildChanges(_ duringDeletionIntent: Bool) throws {
        let s = try Scratch()
        let source = try s.folder("source")
        try s.file("source/child", "old")
        try s.file("source/sibling", "keep")
        let target = s.path("copy")
        try FileManager.default.copyItem(at: source, to: target)
        let stages = TransferStageJournal(folder: s.path("stages"))
        let receipt = try LocalMoveRemovalReceipt(
            source: source,
            onCheckpoint: { checkpoint in
                try stages.checkpoint(checkpoint)
                let holding: URL
                switch checkpoint {
                case .claimed(let folder, _, _, true) where !duringDeletionIntent: holding = folder
                case .deleting(let folder) where duringDeletionIntent: holding = folder
                default: return
                }
                let handle = try FileHandle(forWritingTo: holding.appendingPathComponent("source/child"))
                try handle.write(contentsOf: Data("new".utf8))
                try handle.close()
            })
        #expect(throws: (any Error).self) { try receipt.removeSource(afterVerifying: target) }
        #expect(s.read("source/child") == "new" && s.read("source/sibling") == "keep")
        #expect(s.read("copy/child") == "old" && s.read("copy/sibling") == "keep")
        #expect(try stages.store.all().isEmpty)
    }

    @Test(arguments: [false, true])
    func stoppedReplayRestoresVerifiedClaimDuringSleepHold(_ interrupt: Bool) throws {
        let s = try Scratch()
        let source = try s.file("source", "original")
        let target = try s.file("out/source", "original")
        var journal = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        journal.apply(.placed(index: 0, target: target))
        let plan = try #require(FileOperationsController.plan(journal))
        let control = JobControl()
        let stages = TransferStageJournal(folder: s.path("stages"))
        var runner = LocalRecoveryRunner(plan: plan, control: control)
        runner.stageJournal = stages
        var claim: URL?
        runner.removalCheckpoint = { checkpoint in
            guard case .claimed(let holding, _, _, true) = checkpoint else { return }
            claim = holding
            control.setHold(.sleep, active: true)
            // Enter JobControl directly so even an early wake exercises the
            // paused checkpoint's error instead of DiskCancellation's fast path.
            Thread {
                if interrupt { control.interrupt() } else { control.cancel() }
            }.start()
            try control.checkpoint()
        }
        let result = runner.run()
        let holding = try #require(claim)
        #expect(result.stopped && result.removedOriginals.isEmpty && result.errors.isEmpty)
        let item = try #require(result.journal?.items.first)
        #expect(item.state == .placed && item.reviewReason == nil && item.reviewPath == nil)
        #expect(s.read("source") == "original" && s.read("out/source") == "original")
        #expect(!FileJob.itemExists(at: holding))
        #expect(try stages.store.all().isEmpty)
    }

    @Test(arguments: ["source", "target"], [false, true])
    func replayReportsDisputedPathAcrossLaunches(_ change: String, _ stopped: Bool) throws {
        let s = try Scratch()
        let source = try s.folder("source")
        try s.file("source/child", "old")
        let target = try s.folder("out/source")
        try s.file("out/source/child", "old")
        var journal = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        journal.apply(.placed(index: 0, target: target))
        let plan = try #require(FileOperationsController.plan(journal))
        let control = JobControl()
        var runner = LocalRecoveryRunner(plan: plan, control: control)
        runner.stageJournal = TransferStageJournal(folder: s.path("stages"))
        var path: URL?
        runner.removalCheckpoint = { checkpoint in
            guard case .claimed(let holding, _, _, true) = checkpoint else { return }
            let claimed = holding.appendingPathComponent("source")
            path = claimed
            let changed = (change == "source" ? claimed : target).appendingPathComponent("child")
            try Data("new".utf8).write(to: changed)
            if stopped {
                control.cancel()
                try control.checkpoint()
            }
        }
        let result = runner.run()
        let claimed = try #require(path)
        #expect(result.stopped == stopped)
        #expect(result.errors.contains { $0.contains(claimed.path) })
        #expect(!FileJob.itemExists(at: source))
        for _ in 0..<2 {
            let stages = TransferStageJournal(folder: s.path("stages"))
            let kept = try #require(stages.recover().first)
            #expect(kept.url.path == claimed.path && kept.message.contains(claimed.path))
            #expect(try stages.store.all().count == 1)
        }
        #expect(try Data(contentsOf: claimed.appendingPathComponent("child")) == Data((change == "source" ? "new" : "old").utf8))
        #expect(s.read("out/source/child") == (change == "source" ? "old" : "new"))
        let reviewed = s.path("reviewed")
        let holding = claimed.deletingLastPathComponent()
        try FileManager.default.moveItem(at: claimed, to: reviewed)
        if change == "target" { try FileManager.default.removeItem(at: holding) }
        let fresh = TransferStageJournal(folder: s.path("stages"))
        #expect(fresh.recover().isEmpty)
        #expect(try fresh.store.all().isEmpty)
        #expect(!FileJob.itemExists(at: holding))
        #expect(s.read("reviewed/child") == (change == "source" ? "new" : "old"))
    }

    @Test func liveRollbackNeverOverwritesAnArrival() throws {
        let s = try Scratch()
        let source = try s.file("source", "original")
        let target = try s.file("target", "original")
        let stages = TransferStageJournal(folder: s.path("stages"))
        let receipt = try LocalMoveRemovalReceipt(
            source: source,
            onCheckpoint: { checkpoint in
                try stages.checkpoint(checkpoint)
                if case .claimed(_, _, _, true) = checkpoint {
                    try Data("arrival".utf8).write(to: source, options: .withoutOverwriting)
                    try Data("changed".utf8).write(to: target)
                }
            })
        #expect(throws: LocalMoveRemovalReceipt.Retained.self) { try receipt.removeSource(afterVerifying: target) }
        let record = try #require(try stages.store.all().first)
        #expect(try Data(contentsOf: record.holding.appendingPathComponent("source")) == Data("original".utf8))
        #expect(s.read("source") == "arrival" && s.read("target") == "changed")
    }

    @Test func pendingFolderSurvivesSiblingHandoff() async throws {
        let s = try Scratch()
        let c = controller(s)
        let folder = try s.folder("folder")
        try s.file("folder/child", "keep")
        let sibling = try s.file("sibling", "move")
        let destination = try s.folder("out")
        try c.journals.persist(JobJournal(id: UUID(), kind: .move, sources: [folder, sibling], destination: destination))
        let plan = try #require(c.recoveryPlans().first)
        try #require(plan.canResume && plan.sources == [sibling])
        var done = false
        c.recover(plan, window: nil) { _ in done = true }
        try #require(await poll { done })
        let fresh = controller(s, ui: ScriptedUI(confirms: false))
        let review = try #require(fresh.recoveryPlans().first)
        #expect(!review.canResume && !review.isDeferred && review.completedCount == 1 && review.remainingCount == 1)
        fresh.discard(review)
        #expect(fresh.recoveryPlans().count == 1)
        #expect(s.read("folder/child") == "keep" && s.read("out/sibling") == "move")
    }

    @Test func changedPlacedTreeDoesNotBlockAnotherMove() async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        let source = try s.folder("tree")
        try s.file("tree/child", "old")
        let sibling = try s.file("sibling", "known")
        let destination = try s.folder("out")
        let target = s.path("out/tree")
        try FileManager.default.copyItem(at: source, to: target)
        var job = JobJournal(id: UUID(), kind: .move, sources: [source, sibling], destination: destination)
        job.apply(.placed(index: 0, target: target))
        try c.journals.persist(job)
        let plan = try #require(c.recoveryPlans().first)
        try #require(plan.unfinishedMoves.count == 1 && plan.sources == [sibling])
        try Data("new".utf8).write(to: target.appendingPathComponent("child"))
        var done = false
        c.recover(plan, window: nil) { _ in done = true }
        try #require(await poll { done })
        #expect(!ui.errors.isEmpty)
        #expect(s.read("out/sibling") == "known" && !FileJob.itemExists(at: sibling))
        #expect(s.read("tree/child") == "old" && s.read("out/tree/child") == "new")
        let remaining = try #require(controller(s).recoveryPlans().first)
        #expect(remaining.completedCount == 1 && remaining.remainingCount == 1)
        #expect(!remaining.canResume && !remaining.notes.isEmpty)
    }

    @Test func pendingCopyWithIncompleteSnapshotStaysRecoverable() async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        let source = try s.folder("source")
        try s.file("source/child", "unchanged")
        let pipe = s.path("source/pipe")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        let destination = try s.folder("out")
        let job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        try c.journals.persist(job)
        let plan = try #require(c.recoveryPlans().first)
        try #require(plan.canResume)
        c.recover(plan, window: nil)
        try #require(await poll { !ui.errors.isEmpty })
        #expect(controller(s).recoveryPlans().map(\.id) == [job.id])
        #expect(!FileJob.itemExists(at: s.path("out/source")))
        #expect(s.read("source/child") == "unchanged")
    }

    @Test(arguments: ["fifo", "unreadable"])
    func incompletePlacedTreeIsLeftAlone(_ problem: String) async throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.folder("source")
        try s.file("source/child", "original")
        let target = try s.folder("out/source")
        try s.file("out/source/child", "original")
        let nested = try s.folder("out/source/nested")
        defer { chmod(nested.path, 0o755) }
        if problem == "fifo" {
            try #require(mkfifo(nested.appendingPathComponent("pipe").path, 0o600) == 0)
        } else {
            try #require(chmod(nested.path, 0) == 0)
        }
        let job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        let store = c.journals
        try store.persist(job)
        let stage = s.path("out/.source.porpoise-12345678")
        await Task.detached {
            store.record(.started(index: 0, staging: stage), id: job.id)
            store.record(.placed(index: 0, target: target), id: job.id)
        }.value
        let plan = try #require(c.recoveryPlans().first)
        #expect(plan.journal?.items.first?.fingerprint?.generation != nil)
        #expect(plan.journal?.items.first?.targetFingerprint == nil)
        #expect(!plan.isDeferred && !plan.canResume && plan.remainingCount == 1)
        #expect(!plan.notes.isEmpty)
        c.discard(plan)
        #expect(s.read("source/child") == "original" && s.read("out/source/child") == "original")
    }

    @Test(arguments: ["source", "out/source", "unchanged"])
    func copiedTreeIsVerifiedOnWorker(_ change: String) async throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.folder("source")
        try s.file("source/child", "old")
        let target = try s.folder("out/source")
        try s.file("out/source/child", "old")
        let job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        let store = c.journals
        try store.persist(job)
        let stage = s.path("out/.source.porpoise-12345678")
        await Task.detached {
            store.record(.started(index: 0, staging: stage), id: job.id)
            store.record(.placed(index: 0, target: target), id: job.id)
        }.value
        if change != "unchanged" {
            let handle = try FileHandle(forWritingTo: s.path(change + "/child"))
            try handle.write(contentsOf: Data("new".utf8))
            try handle.close()
        }
        let plan = try #require(c.recoveryPlans().first)
        // The root is unchanged. Only the worker should notice the edit.
        try #require(plan.canResume && plan.unfinishedMoves.count == 1)
        let stages = c.transferStages
        let result = await Task.detached {
            var runner = LocalRecoveryRunner(plan: plan, control: JobControl())
            runner.stageJournal = stages
            return runner.run()
        }.value
        if change == "unchanged" {
            #expect(result.removedOriginals == [source] && result.errors.isEmpty)
            #expect(!FileJob.itemExists(at: source))
        } else {
            #expect(result.removedOriginals.isEmpty && !result.errors.isEmpty)
            #expect(s.read("source/child") == (change == "source" ? "new" : "old"))
        }
        #expect(s.read("out/source/child") == (change == "out/source" ? "new" : "old"))
    }

    @Test(arguments: [false, true], ["source", "target", "stage"])
    func editsInsideDirectoriesArePreserved(_ afterPlan: Bool, _ location: String) throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.folder("source")
        let target = try s.folder("out/target")
        let stage = s.path("out/.source.porpoise-12345678")
        for folder in [source, target] { try Data("old".utf8).write(to: folder.appendingPathComponent("child")) }
        let staging = location == "stage"
        let job = JobJournal(id: UUID(), kind: staging ? .copy : .move, sources: [source], destination: s.path("out"))
        try c.journals.persist(job)
        if staging {
            c.journals.record(.started(index: 0, staging: stage), id: job.id)
            try s.file("out/.source.porpoise-12345678/child", "old")
        } else {
            c.journals.record(.placed(index: 0, target: target), id: job.id)
        }
        let initial = try #require(c.recoveryPlans().first)
        if staging { #expect(initial.partials.isEmpty && !initial.notes.isEmpty) }
        let changed = (staging ? stage : location == "source" ? source : target).appendingPathComponent("child")
        let handle = try FileHandle(forWritingTo: changed)
        try handle.write(contentsOf: Data("new".utf8))
        try handle.close()
        let plan = try #require(afterPlan ? initial : c.recoveryPlans().first)
        if staging {
            c.discard(plan)
        } else {
            if !afterPlan { #expect(!plan.canResume) }
            let out = LocalRecoveryRunner(plan: plan, control: JobControl()).run()
            #expect(out.removedOriginals.isEmpty)
        }
        #expect(try Data(contentsOf: changed) == Data("new".utf8))
        #expect(s.read("source/child") == (location == "source" ? "new" : "old"))
        #expect(s.read("out/target/child") == (location == "target" ? "new" : "old"))
    }

    @Test(arguments: [false, true])
    func identicalReplacementOfPlacedTargetCannotAuthorizeRemoval(_ afterPlan: Bool) throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "same")
        let target = try s.file("out/source", "same")
        let job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: s.path("out"))
        try c.journals.persist(job)
        c.journals.record(.placed(index: 0, target: target), id: job.id)
        let initial = try #require(c.recoveryPlans().first)
        #expect(initial.remainingCount == 1 && initial.completedCount == 0 && initial.canResume)
        try FileManager.default.moveItem(at: target, to: s.path("previous"))
        try s.file("out/source", "same")
        let plan = try #require(afterPlan ? initial : c.recoveryPlans().first)
        let result = LocalRecoveryRunner(plan: plan, control: JobControl()).run()
        #expect(result.removedOriginals.isEmpty)
        #expect(s.read("source") == "same" && s.read("out/source") == "same" && s.read("previous") == "same")
    }

    @Test func transferRechecksGenerationAfterJobStart() async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        c.prepareJob = nil
        let source = try s.file("source", "old")
        let destination = try s.folder("out")
        try c.journals.persist(JobJournal(id: UUID(), kind: .move, sources: [source], destination: destination))
        let plan = try #require(c.recoveryPlans().first)
        ui.onJobStarted = { _ in
            do {
                let handle = try FileHandle(forWritingTo: source)
                try handle.write(contentsOf: Data("new".utf8))
                try handle.close()
            } catch { Issue.record(error) }
        }
        var completions: [[URL]] = []
        c.recover(plan, window: nil) { completions.append($0) }
        try #require(await poll { c.activities.last?.state == .interrupted && !completions.isEmpty })
        #expect(completions == [[]])
        #expect(s.read("source") == "new" && !FileJob.itemExists(at: s.path("out/source")))
        let next = try #require(controller(s).recoveryPlans().first)
        #expect(!next.canResume && next.remainingCount == 1)
    }

    @Test func deletionChecksAgainAfterJobStart() async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        let source = try s.file("source", "old")
        try c.journals.persist(JobJournal(id: UUID(), kind: .delete, sources: [source], destination: nil))
        let plan = try #require(c.recoveryPlans().first)
        ui.onJobStarted = { _ in
            do { try Data("new".utf8).write(to: source) } catch { Issue.record(error) }
        }
        c.recover(plan, window: nil)
        try #require(await poll { c.activities.last?.state == .interrupted })
        #expect(s.read("source") == "new")
        #expect(controller(s).recoveryPlans().first?.canResume == false)
    }

    @Test func destructiveHandoffRechecksAfterPersistence() async throws {
        let s = try Scratch()
        let ui = ScriptedUI()
        let c = controller(s, ui: ui)
        let file = try s.file("draft", "old")
        let job = JobJournal(id: UUID(), kind: .delete, sources: [file], destination: nil)
        try c.journals.persist(job)
        let plan = try #require(c.recoveryPlans().first)
        try #require(plan.canResume)
        c.journals.writeFault = { _ in
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data("new".utf8))
            try handle.close()
        }
        c.recover(plan, window: nil)
        try #require(await poll { !ui.errors.isEmpty })
        #expect(s.read("draft") == "new")
        #expect(c.activities.count == 1)
        #expect(c.recoveryPlans().first?.canResume == false)
    }

    @Test func legacyEvidenceCannotAuthorizeRemovalOrCleanup() throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "keep")
        var removal = JobJournal(id: UUID(), kind: .delete, sources: [source], destination: nil)
        removal.items[0].fingerprint = JobJournal.Fingerprint(source)
        removal.items[0].parentIdentity = nil
        try c.journals.persist(removal)
        let old = try #require(c.recoveryPlans().first)
        #expect(!old.canResume && old.remainingCount == 1)
        c.recover(old, window: nil)
        #expect(s.read("source") == "keep")
        let partial = try s.file("out/.source.porpoise-12345678", "keep")
        var copy = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: s.path("out"))
        copy.apply(.copied(index: 0, point: ResumePoint(staging: partial, offset: 4)))
        copy.items[0].stagingFingerprint = JobJournal.Fingerprint(partial)
        try c.journals.persist(copy)
        let plan = try #require(c.recoveryPlans().first { $0.id == copy.id })
        #expect(plan.resumePoints.isEmpty && plan.partials.isEmpty)
        c.discard(plan)
        #expect(try Data(contentsOf: partial) == Data("keep".utf8))
    }

    @Test func baseFormatCopyCanBeForgottenWithoutTouchingItsFiles() throws {
        let s = try Scratch()
        let ui = ScriptedUI(confirms: false)
        let c = controller(s, ui: ui)
        let id = UUID()
        let source = try s.file("source", "original")
        let destination = try s.folder("out")
        let stage = try s.file("out/.source.porpoise-12345678", "orig")
        func oldFingerprint(_ url: URL) throws -> [String: Any] {
            let f = try #require(JobJournal.Fingerprint(url))
            return ["size": f.size, "modified": f.modified, "inode": f.inode]
        }
        let item: [String: Any] = [
            "source": source.absoluteString, "state": "started", "fingerprint": try oldFingerprint(source),
            "staging": stage.absoluteString, "offset": 4, "stagingFingerprint": try oldFingerprint(stage),
        ]
        let json: [String: Any] = [
            "version": 1, "kind": FileOperationKind.copy.rawValue, "id": id.uuidString,
            "created": Date().timeIntervalSinceReferenceDate, "destination": destination.absoluteString, "items": [item],
        ]
        try s.folder("jobs")
        try JSONSerialization.data(withJSONObject: json).write(to: s.path("jobs/\(id.uuidString).json"))
        let old = try #require(c.recoveryPlans().first)
        #expect(old.id == id && !old.isDeferred && !old.canResume && old.remainingCount == 1)
        #expect(old.notes.first?.contains("lacks the original destination identity") == true)
        c.discard(old)
        #expect(ui.questions.map(\.confirmTitle) == ["Discard"])
        #expect(c.recoveryPlans().map(\.id) == [id])
        try FileManager.default.moveItem(at: destination, to: s.path("offline"))
        let offline = try #require(c.recoveryPlans().first)
        #expect(!offline.isDeferred && !offline.canResume)
        #expect(offline.notes.contains { $0.contains("lacks the original destination identity") })
        ui.confirms = true
        c.discard(offline)
        #expect(c.recoveryPlans().isEmpty)
        #expect(s.read("source") == "original" && s.read("offline/.source.porpoise-12345678") == "orig")
    }

    @Test func completedRecordCanBeRetiredWhileDestinationIsAway() throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let destination = try s.folder("out")
        try s.file("out/source", "published")
        var job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        job.apply(.finished(index: 0, outcome: .done))
        try c.journals.persist(job)
        try FileManager.default.moveItem(at: destination, to: s.path("offline"))
        let plan = try #require(c.recoveryPlans().first)
        #expect(!plan.destinationAvailable && plan.remainingCount == 0 && plan.completedCount == 1)
        c.discard(plan)
        #expect(c.recoveryPlans().isEmpty)
        #expect(s.read("source") == "original" && s.read("offline/source") == "published")
    }

    @Test func confirmedDiscardWhileDriveIsOfflineOnlyForgetsTheRecord() throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let folder = try s.folder("drive")
        let other = try s.file("drive/unrelated", "keep")
        let journal = JobJournal(
            id: UUID(), kind: .copy, sources: [source], destination: folder,
            volumeUUID: { $0.path == folder.path ? "backup" : "host" })
        try c.journals.persist(journal)
        c.transferStages = TransferStageJournal(folder: s.path("stages"), volumeUUID: { _ in "host" })
        let plan = try #require(c.recoveryPlans().first)
        try #require(plan.isDeferred && !plan.canResume)
        c.discard(plan)
        #expect(c.journals.all() == [journal])
        c.discard(plan, confirmDeferred: true)
        #expect(c.recoveryPlans().isEmpty)
        #expect(s.read("source") == "original")
        #expect(try Data(contentsOf: other) == Data("keep".utf8))
    }

    @Test(arguments: ["deleted", "renamed", "replaced"])
    func missingDestinationWaitsForOriginalFolder(_ change: String) throws {
        let s = try Scratch()
        let c = controller(s, ui: ScriptedUI(confirms: false))
        let source = try s.file("source", "original")
        let destination = try s.folder("out")
        try c.journals.persist(JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination))
        if change == "deleted" {
            try FileManager.default.removeItem(at: destination)
        } else {
            try FileManager.default.moveItem(at: destination, to: s.path("moved"))
            if change == "replaced" { _ = try s.folder("out") }
        }
        let plan = try #require(c.recoveryPlans().first)
        #expect(plan.isDeferred == (change != "replaced"))
        #expect(!plan.canResume && plan.remainingCount == 1)
        let journal = try #require(plan.journal)
        let direct = try #require(FileOperationsController.plan(journal))
        #expect(direct.isDeferred == plan.isDeferred && direct.notes == plan.notes)
        let note = try #require(plan.notes.first)
        #expect(note.contains(destination.path) && note.contains("Discard") && !note.contains("offline"))
        if change == "replaced" {
            #expect(note.contains("changed"))
        } else {
            #expect(note.contains("mounted") && note.contains("missing"))
        }
        c.discard(plan)
        #expect(c.recoveryPlans().map(\.id) == [plan.id])
        if change == "renamed" {
            try FileManager.default.moveItem(at: s.path("moved"), to: destination)
            let back = try #require(controller(s).recoveryPlans().first)
            #expect(back.id == plan.id && back.canResume && !back.isDeferred && back.sources == [source])
            return
        }
        try s.file("out/source", "unrelated")
        c.discard(plan, confirmDeferred: true)
        #expect(c.recoveryPlans().isEmpty)
        #expect(s.read("source") == "original" && s.read("out/source") == "unrelated")
    }

    @Test(arguments: ["prefix", "unrelated", "preexisting"])
    func beforeFirstCheckpoint(_ scenario: String) throws {
        let s = try Scratch()
        let c = controller(s)
        let source = try s.file("source", "original")
        let destination = try s.folder("out")
        let path = "out/.source.porpoise-12345678"
        let stage = s.path(path)
        let job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        try c.journals.persist(job)
        if scenario == "preexisting" { try s.file(path, "orig") }
        c.journals.record(.started(index: 0, staging: stage), id: job.id)
        if scenario != "preexisting" { try s.file(path, scenario == "prefix" ? "orig" : "mine") }
        let plan = try #require(c.recoveryPlans().first)
        let reason = scenario == "preexisting" ? "already been in use" : "first verified checkpoint"
        #expect(plan.notes.contains { $0.contains(reason) && $0.contains(stage.path) })
        c.discard(plan)
        #expect(s.read(path) == (scenario == "unrelated" ? "mine" : "orig"))
        #expect(s.read("source") == "original")
    }

    @Test(arguments: [false, true])
    func interruptedProviderDownloadKeepsUnverifiedBytes(_ legacy: Bool) throws {
        let s = try Scratch(), server = try Scratch()
        let destination = try s.folder("out")
        try s.file("out/unrelated", "keep")
        try server.file("source", "download")
        let provider = CountingTransferProvider(root: server.url)
        let remote = URL(string: "sftp://\(UUID().uuidString)/source")!
        RemoteFS.use(provider, for: remote)
        defer { RemoteFS.use(nil, for: remote) }
        let journal = TransferStageJournal(folder: s.path("stages"))
        let control = JobControl()
        let job = RemoteTransferJob(kind: .copy, sources: [remote], destination: destination, control: control, rule: .ask, options: .init())
        job.stageJournal = journal
        let detached = s.path("detached")
        provider.onDownload = {
            control.cancel()
            do { try FileManager.default.moveItem(at: destination, to: detached) } catch { Issue.record(error) }
        }
        job.run()
        try FileManager.default.moveItem(at: detached, to: destination)
        var record = try #require(try journal.store.all().first)
        let attempt = try #require(try FileManager.default.contentsOfDirectory(at: record.holding, includingPropertiesForKeys: nil).first)
        let partial = attempt.appendingPathComponent("source")
        #expect(try Data(contentsOf: partial) == Data("download".utf8))
        // Even a complete-looking download was written after registration.
        #expect(record.stageGeneration == nil)
        if legacy {
            try Data("down".utf8).write(to: partial)
            record.stageFolder = nil
            try journal.store.save(record)
        }
        let fresh = TransferStageJournal(folder: s.path("stages"))
        let warning = try #require(fresh.recover().first)
        #expect(warning.url == record.holding && warning.message.contains(record.holding.path))
        #expect(try fresh.store.all().count == 1)
        let expected = legacy ? "down" : "download"
        #expect(try Data(contentsOf: partial) == Data(expected.utf8))
        try FileManager.default.moveItem(at: attempt, to: s.path("reviewed"))
        #expect(fresh.recover().isEmpty)
        #expect(try fresh.store.all().isEmpty)
        #expect(!FileJob.itemExists(at: record.holding))
        #expect(s.read("reviewed/source") == expected)
        #expect(s.read("out/unrelated") == "keep" && server.read("source") == "download")
    }

    @Test func cloudDownloadCleanupLeavesLooseArrivalsAlone() throws {
        let s = try Scratch()
        let stage = try s.folder(".porpoise-transfer-" + UUID().uuidString)
        let journal = TransferStageJournal(folder: s.path("stages"))
        try journal.stage(stage)
        let attempt = stage.appendingPathComponent(".porpoise-download-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: attempt, withIntermediateDirectories: false)
        try Data("partial".utf8).write(to: attempt.appendingPathComponent("source"))
        let arrival = stage.appendingPathComponent("unrelated")
        try Data("keep".utf8).write(to: arrival)
        journal.release(stage)
        let fresh = TransferStageJournal(folder: s.path("stages"))
        #expect(fresh.recover().map(\.url) == [stage])
        #expect(try Data(contentsOf: attempt.appendingPathComponent("source")) == Data("partial".utf8))
        #expect(try Data(contentsOf: arrival) == Data("keep".utf8))
    }

    @Test(arguments: [false, true])
    func unknownDownloadContentsArePreserved(_ nested: Bool) throws {
        let s = try Scratch()
        let stage = try s.folder(".porpoise-transfer-" + UUID().uuidString)
        let journal = TransferStageJournal(folder: s.path("stages"))
        try journal.stage(stage)
        let attempt = stage.appendingPathComponent(UUID().uuidString)
        let folder = nested ? attempt.appendingPathComponent("folder") : attempt
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let arrival = folder.appendingPathComponent("arrival")
        try Data("keep".utf8).write(to: arrival)
        if !nested { try Data("partial".utf8).write(to: attempt.appendingPathComponent("part")) }
        journal.release(stage)
        let fresh = TransferStageJournal(folder: s.path("stages"))
        #expect(fresh.recover().map(\.url) == [stage])
        #expect(try Data(contentsOf: arrival) == Data("keep".utf8))
        #expect(try fresh.store.all().count == 1)
    }

    @Test(arguments: ["empty", "verified", "reviewed"])
    func stageCleanupOnlyCoversContentsRegisteredAtCreation(_ scenario: String) throws {
        let s = try Scratch()
        let stage = try s.folder(".porpoise-transfer-" + UUID().uuidString)
        let child = stage.appendingPathComponent("file")
        let journal = TransferStageJournal(folder: s.path("stages"))
        let unrelated = try s.file("arrival", "untouched")
        if scenario == "verified" { try Data("owned".utf8).write(to: child) }
        try journal.stage(stage)
        journal.release(stage)
        let fresh = TransferStageJournal(folder: s.path("stages"))
        if scenario == "reviewed" {
            try Data("arrival".utf8).write(to: child)
            let warning = try #require(fresh.recover().first)
            #expect(warning.url == stage && warning.message.contains(stage.path))
            try FileManager.default.moveItem(at: child, to: s.path("reviewed"))
        }
        #expect(fresh.recover().isEmpty)
        #expect(try fresh.store.all().isEmpty)
        #expect(!FileJob.itemExists(at: stage))
        #expect(try Data(contentsOf: unrelated) == Data("untouched".utf8))
        if scenario == "reviewed" { #expect(s.read("reviewed") == "arrival") }
    }

    @Test func changedDownloadStageKeepsNewDescendants() throws {
        let s = try Scratch()
        let stage = try s.folder(".porpoise-transfer-" + UUID().uuidString)
        let child = stage.appendingPathComponent("file")
        try Data("old".utf8).write(to: child)
        let journal = TransferStageJournal(folder: s.path("stages"))
        try journal.stage(stage)
        journal.release(stage)
        try Data("new".utf8).write(to: child)
        let fresh = TransferStageJournal(folder: s.path("stages"))
        #expect(fresh.recover().map(\.url) == [stage])
        #expect(try Data(contentsOf: child) == Data("new".utf8))
        #expect(try fresh.store.all().count == 1)
    }

    @Test(arguments: [false, true])
    func verifiedSourceWithUnverifiedPartialStartsFreshAndAsksAboutArrivals(_ conflict: Bool) async throws {
        let s = try Scratch()
        let ui = ScriptedUI(conflicts: [.init(.skip)])
        let c = controller(s, ui: ui)
        c.prepareJob = nil
        Settings.shared.transferConflictRule = .keepBoth
        var started = false
        ui.onJobStarted = { job in
            started = true
            #expect(job.conflictRule == .ask)
        }
        let source = try s.file("source", "original")
        let destination = try s.folder("out")
        let stage = try s.file("out/.source.porpoise-12345678", "orig")
        var job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        job.apply(.started(index: 0, staging: stage))
        job.apply(.copied(index: 0, point: ResumePoint(staging: stage, offset: 4)))
        job.items[0].stagingFingerprint = JobJournal.Fingerprint(stage)
        try c.journals.persist(job)
        let plan = try #require(c.recoveryPlans().first)
        #expect(plan.canResume && plan.resumePoints.isEmpty && plan.partials.isEmpty)
        #expect(plan.notes.contains { $0.contains(stage.path) })
        #expect(!FileJob.itemExists(at: s.path("out/source")))
        if conflict { try s.file("out/source", "arrival") }
        var finished = false
        c.recover(plan, window: nil) { _ in finished = true }
        try #require(await poll { finished })
        #expect(started && ui.conflicts.count == (conflict ? 1 : 0))
        #expect(c.prepareJob == nil)
        #expect(s.read("out/.source.porpoise-12345678") == "orig")
        #expect(s.read("out/source") == (conflict ? "arrival" : "original"))
        #expect(s.read("source") == "original")
        #expect(c.recoveryPlans().isEmpty)
    }
}

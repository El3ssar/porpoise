import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

/// Only tests that model an explicit decision install a risk presenter.
private final class RiskUI: FileOperationsUI {
    let script: ScriptedUI
    var pending: ((JobControl) -> Void)?
    var dismissed = false
    init(_ script: ScriptedUI) { self.script = script }

    func confirmTransferRisk(
        _ notice: TransferNotice, sources: [URL], window: AnyObject?, job: JobControl, completion: @escaping (Bool) -> Void
    ) {
        #expect(Thread.isMainThread)
        if let pending { pending(job); return }
        let question = PorpoiseServices.Confirmation(message: "Allow metadata loss?", detail: notice.message)
        completion(script.confirm(question, window: window).confirmed)
    }
    func cancelTransferRisk(for job: JobControl) { dismissed = true }
    func confirm(_ question: PorpoiseServices.Confirmation, window: AnyObject?) -> (confirmed: Bool, dontAskAgain: Bool) {
        script.confirm(question, window: window)
    }
    func showErrors(_ errors: [String], window: AnyObject?) { script.showErrors(errors, window: window) }
    func resolveConflict(_ info: ConflictInfo, kind: FileOperationKind) -> ConflictAnswer { script.resolveConflict(info, kind: kind) }
    func jobStarted(_ activity: Activity) { script.jobStarted(activity) }
    func jobProgressed(_ activity: Activity, _ progress: JobProgress) {}
    func jobFinished(_ activity: Activity) { script.jobFinished(activity) }
    func showAuthorizationError(_ message: String) { script.showAuthorizationError(message) }
}

@MainActor @Suite(.serialized, .isolatedSettings) struct TransferPreflightTests {
    private func controller(_ ui: ScriptedUI, _ scratch: Scratch) -> FileOperationsController {
        let controller = makeController(ui)
        controller.journals = JournalStore(folder: scratch.path("journals"))
        controller.volumeRoots = { [] }
        controller.transferProbe.crossVolume = { _, _ in
            #expect(!Thread.isMainThread)
            return true
        }
        controller.transferProbe.supportsMetadata = { _ in true }
        return controller
    }

    @Test func ordinaryCopiesSkipMoveProbesButKeepDestinationChecks() async throws {
        let scratch = try Scratch(), file = try scratch.file("src/a", "first")
        let tree = try scratch.folder("src/tree"), folder = try scratch.folder("dst")
        try scratch.file("src/tree/b", "second")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let checks = Locked<[String]>([])
        c.transferProbe.writable = { url in
            checks.change { $0.append(url.path) }
            return true
        }
        let copied = try await c.perform(.copy, [file, tree], to: folder)
        #expect(copied.count == 2 && scratch.read("dst/a") == "first" && scratch.read("dst/tree/b") == "second")
        #expect(!checks.value.contains(file.deletingLastPathComponent().path))
        #expect(checks.value.filter { $0 == folder.path }.count > 2)
        let activity = try #require(c.activities.last)
        try #require(activity.transferNotices.count == 2)
        #expect(activity.transferNotices.allSatisfy { $0.canProceed && !$0.canRemoveOriginal && !$0.verificationAvailable })

        // The default inspection used by administrator batches still checks the entire tree.
        let probe = TransferProbe()
        let target = folder.appendingPathComponent("another")
        #expect(probe.inspect(.copy, tree, target, scan: DiskCancellation()).verificationAvailable)
        try #require(mkfifo(scratch.path("src/tree/pipe").path, 0o600) == 0)
        #expect(!probe.inspect(.copy, tree, target, scan: DiskCancellation()).verificationAvailable)
    }

    @Test func largeNativeBatchMatchesSerialInspectionInSourceOrder() throws {
        let scratch = try Scratch(), folder = try scratch.folder("dst")
        let sources = try (0..<131).map { try scratch.file("src/item-\($0)") }
        for index in [1, 23, 71, 72, 128] { try scratch.file("dst/item-\(index)") }
        for index in [4, 33, 99] { try FileManager.default.removeItem(at: sources[index]) }
        let job = FileJob(kind: .copy, sources: sources, destinationFolder: folder)
        let ui = ScriptedUI(), c = controller(ui, scratch), probe = TransferProbe()
        func inspect(_ probe: TransferProbe) -> [TransferNotice]? {
            c.initialNotices(job, folder: folder, probe: probe, cancellation: DiskCancellation())
        }
        let expected = sources.map { source in
            probe.inspect(.copy, source, folder.appendingPathComponent(source.exactFileName, isDirectory: false), forFileJob: true)
        }
        #expect(inspect(probe) == expected)
        var override = probe
        var calls = [URL]()
        override.crossVolume = { source, folder in
            calls.append(source)
            return probe.crossVolume(source, folder)
        }
        #expect(inspect(override) == expected)
        #expect(calls == sources)
        job.cancel()
        #expect(inspect(probe) == nil)
    }

    @Test func nativeCopyChecksRefreshTheSourceAndParentAtEveryGate() throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "first")
        let folder = try scratch.folder("dst"), target = folder.appendingPathComponent("a", isDirectory: false)
        let probe = TransferProbe()
        var wrapped = probe
        wrapped.crossVolume = probe.crossVolume
        func inspect() -> TransferNotice {
            let current = probe.inspect(.copy, source, target, revalidating: true, forFileJob: true)
            #expect(current == wrapped.inspect(.copy, source, target, revalidating: true, forFileJob: true))
            return current
        }
        #expect(inspect().canProceed)
        try scratch.file("dst/a", "other")
        #expect(inspect().hasConflict)
        try FileManager.default.removeItem(at: folder)
        try scratch.file("dst", "no longer a directory")
        #expect(!inspect().destinationWritable)
        try FileManager.default.removeItem(at: source)
        #expect(!inspect().sourceReadable)
    }

    @Test(arguments: ["native", "crossVolume", "writable", "supportsMetadata"])
    func onlyUnmodifiedSystemChecksPermitConcurrentValidation(_ variant: String) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "first"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let original = TransferProbe()
        c.transferProbe = original
        switch variant {
        case "crossVolume": c.transferProbe.crossVolume = original.crossVolume
        case "writable": c.transferProbe.writable = original.writable
        case "supportsMetadata": c.transferProbe.supportsMetadata = original.supportsMetadata
        default: break
        }
        let observed = Locked<Bool?>(nil)
        ui.onJobStarted = { job in
            let forward = job.onEvent
            job.onEvent = { [weak job] event in
                if case .started = event { observed.change { $0 = job?.parallelValidationSafe } }
                forward(event)
            }
        }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(results.count == 1 && scratch.read("dst/a") == "first")
        #expect(observed.value == (variant == "native"))
    }

    @Test func cachedReviewTracksLateConflictAndMetadataDecisions() throws {
        let scratch = try Scratch(), file = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let activity = Activity(kind: .copy, sources: [file], destination: folder, job: nil)
        activity.transferNotices = [TransferProbe().inspect(.copy, file, folder.appendingPathComponent("a"), forFileJob: true)]
        let initial = try #require(activity.transferNoticeText)
        #expect(activity.transferNoticeText == initial)
        activity.transferNotices[0].replacing = true
        #expect(activity.transferNoticeText?.contains("Replace the existing item") == true)
        activity.transferNotices[0].metadataAtRisk = true
        #expect(activity.transferNoticeText?.contains("may lose metadata") == true)
        activity.transferNotices = []
        #expect(activity.transferNoticeText == nil)
    }

    @Test func verifiedMovePublishesConsequencesBeforeWriting() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let published = Locked(false)
        let observer = NotificationCenter.default.addObserver(
            forName: FileOperationsController.activityChanged, object: nil, queue: nil
        ) { notification in
            guard let controller = notification.object as? FileOperationsController else { return }
            if let activity = controller.activities.last, activity.transferNotices.first?.requiresCopyThenRemoval == true,
                let text = activity.notice, text.contains("verify"), text.contains("remove")
            {
                published.change { $0 = true }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        ui.onJobStarted = { job in
            let forward = job.onEvent
            job.onEvent = { event in
                if case .started = event { #expect(published.value) }
                forward(event)
            }
        }
        let results = try await c.perform(.move, [source], to: folder)
        #expect(results == [scratch.path("dst/a")])
        #expect(published.value && ui.questions.isEmpty && c.canUndo)
        #expect(scratch.read("src/a") == nil && scratch.read("dst/a") == "original")
        #expect((c.activities.last?.progress?.verifiedBytes ?? 0) > 0)
    }

    @Test func changedCopyFailsVerificationAndKeepsOriginal() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        ui.onJobStarted = { job in
            let forward = job.onEvent
            job.onEvent = { event in
                forward(event)
                if case .placed(_, let target) = event {
                    do { try Data("tampered".utf8).write(to: target) } catch { Issue.record(error) }
                }
            }
        }
        let results = try await c.perform(.move, [source], to: folder)
        #expect(results.isEmpty && !c.canUndo && !ui.errors.isEmpty)
        #expect(scratch.read("src/a") == "original" && scratch.read("dst/a") == "tampered")
    }

    @Test(arguments: [true, false])
    func readOnlySubfolderBlocksCrossVolumeMoveBeforeStaging(merge: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.folder("src/tree"), folder = try scratch.folder("dst")
        let nested = try scratch.folder("src/tree/cache")
        try scratch.file("src/tree/a", "first")
        try scratch.file("src/tree/cache/b", "second")
        if merge { try scratch.folder("dst/tree") }
        try #require(chmod(nested.path, 0o555) == 0)
        defer { _ = chmod(nested.path, 0o755) }
        let ui = ScriptedUI(conflicts: [.init(.writeInto)]), c = controller(ui, scratch)
        let started = Flag()
        ui.onJobStarted = { job in
            let forward = job.onEvent
            job.onEvent = { event in
                if case .started = event { started.set() }
                forward(event)
            }
        }
        let results = try await c.perform(.move, [source], to: folder)
        let notice = try #require(c.activities.last?.transferNotices.first)
        #expect(!notice.sourceWritable && !notice.canRemoveOriginal && !notice.canUndo)
        #expect(!started.isSet && results.isEmpty && !c.canUndo)
        #expect(scratch.listing("dst") == (merge ? ["tree"] : []))
        #expect(scratch.listing("dst/tree").isEmpty && scratch.listing("src") == ["tree"])
        #expect(scratch.read("src/tree/a") == "first" && scratch.read("src/tree/cache/b") == "second")
    }

    @Test func mergedChildRechecksNestedPermissionsBeforeStaging() async throws {
        let scratch = try Scratch(), source = try scratch.folder("src/tree")
        let nested = try scratch.folder("src/tree/child/cache")
        try scratch.file("src/tree/child/cache/a", "original")
        try scratch.folder("dst/tree")
        let ui = ScriptedUI(conflicts: [.init(.writeInto)]), c = controller(ui, scratch)
        let movingChild = Flag(), denied = Flag()
        c.transferProbe.crossVolume = { item, _ in
            if item.lastPathComponent == "child" { movingChild.set() }
            return true
        }
        c.transferProbe.writable = { folder in
            // Directory enumeration can return /private/var for a fixture under /var.
            if movingChild.isSet && FilePath.sameItem(folder, nested) {
                denied.set()
                return false
            }
            return true
        }
        _ = try await c.perform(.move, [source], to: scratch.path("dst"))
        #expect(denied.isSet && !ui.errors.isEmpty && !c.canUndo)
        #expect(scratch.listing("dst/tree").isEmpty && scratch.read("src/tree/child/cache/a") == "original")
    }

    @Test func resumeMarksFinishedMoveAndReviewsRemainingSource() async throws {
        let scratch = try Scratch(), previous = scratch.path("src/a"), completed = try scratch.file("dst/a", "first")
        let pending = try scratch.file("src/b", "second")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        c.run(.move, [previous, pending], to: scratch.path("dst"), window: nil, completedTransfers: [previous: completed])
        await ui.nextJobFinished()
        let activity = try #require(c.activities.last)
        try #require(activity.transferNotices.count == 2)
        #expect(activity.transferNotices[0].alreadyCompleted && activity.transferNotices[1].requiresCopyThenRemoval)
        #expect(activity.transferNoticeText?.contains("Already moved") == true)
        #expect(activity.transferNoticeText?.contains("blocked") == false)
        #expect(scratch.read("dst/a") == "first" && scratch.read("dst/b") == "second")
        #expect(scratch.listing("src").isEmpty && ui.errors.isEmpty)
    }

    @Test(arguments: [true, false])
    func administratorTrashRequiresSameVolume(crossing: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original")
        let target = try scratch.folder("trash").appendingPathComponent("a")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        ui.authenticates = true
        c.transferProbe.crossVolume = { _, _ in
            #expect(!Thread.isMainThread)
            return crossing
        }
        let dispatched = Flag(), real = FileOperationsController.elevate
        defer { FileOperationsController.elevate = real }
        FileOperationsController.elevate = { _, _, _ in
            dispatched.set(); return .cancelled
        }
        var result: Bool?
        c.authorize(
            verb: "move to the Trash", items: [source], commands: [["/bin/mv", "--", source.path, target.path]],
            handOver: [target.path], kind: .trash, window: nil
        ) { result = $0 }
        #expect(await eventually { result == false })
        #expect(dispatched.isSet == !crossing)
        if crossing {
            #expect(ui.authorizationErrors.first?.contains("Trash must be on the same volume") == true)
        } else {
            #expect(ui.authorizationErrors.isEmpty)
        }
        #expect(scratch.read("src/a") == "original" && scratch.listing("trash").isEmpty)
    }

    @Test func unsupportedNestedEntryBlocksVerificationBeforeStaging() async throws {
        let scratch = try Scratch(), source = try scratch.folder("src/tree"), folder = try scratch.folder("dst")
        try scratch.file("src/tree/a", "original")
        try #require(mkfifo(scratch.path("src/tree/pipe").path, 0o600) == 0)
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let results = try await c.perform(.move, [source], to: folder)
        let notice = try #require(c.activities.last?.transferNotices.first)
        #expect(!notice.verificationAvailable && !notice.canRemoveOriginal && !notice.canProceed)
        #expect(results.isEmpty && scratch.listing("dst").isEmpty && scratch.read("src/tree/a") == "original")
    }

    @Test(arguments: [true, false])
    func undoRechecksTheReverseMoveBeforeRemovingItsSource(denyRemoval: Bool) async throws {
        let scratch = try Scratch(), moved = try scratch.file("dst/a", "original")
        let folder = try scratch.folder("src"), original = folder.appendingPathComponent("a")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let previous = FileOperationsController.copiesData
        FileOperationsController.copiesData = { _ in true }
        defer { FileOperationsController.copiesData = previous }
        let rechecked = Flag()
        c.transferProbe.writable = { parent in
            if parent.path == moved.deletingLastPathComponent().path && FileJob.itemExists(at: original) {
                rechecked.set()
                return !denyRemoval
            }
            return true
        }
        c.pushUndo(.moved([(from: original, to: moved)]))
        c.undo(window: nil)
        await ui.nextJobFinished()
        #expect(rechecked.isSet && scratch.read("src/a") == "original")
        #expect(FileJob.itemExists(at: moved) == denyRemoval)
        #expect(c.canRedo == !denyRemoval)
        if denyRemoval { #expect(scratch.read("dst/a") == "original" && !ui.errors.isEmpty) }
    }

    @Test func deniedCrossVolumeMoveUsesParentPermissionsAndNeverElevates() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let parent = source.deletingLastPathComponent()
        try #require(chmod(parent.path, 0o500) == 0)
        defer { _ = chmod(parent.path, 0o700) }
        let ui = ScriptedUI(), c = controller(ui, scratch)
        ui.authenticates = true
        let dispatched = Locked(0)
        let original = FileOperationsController.elevate
        FileOperationsController.elevate = { _, _, _ in
            dispatched.change { $0 += 1 }; return .cancelled
        }
        defer { FileOperationsController.elevate = original }
        let results = try await c.perform(.move, [source], to: folder)
        let notice = try #require(c.activities.last?.transferNotices.first)
        #expect(!notice.sourceWritable && !notice.canProceed && notice.crossVolume)
        #expect(results.isEmpty && scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
        #expect(ui.questions.isEmpty && dispatched.value == 0)
        let copies = try await c.perform(.copy, [source], to: folder)
        #expect(copies == [scratch.path("dst/a")] && scratch.read("src/a") == "original")
    }

    @Test(arguments: [FileOperationKind.move, .copy])
    func helperRefusesCrossVolumeMoveOrMetadataRiskEvenWithWritableParents(kind: FileOperationKind) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original")
        let folder = try scratch.folder("dst"), target = folder.appendingPathComponent("a")
        let calls = Counter()
        var probe = TransferProbe()
        probe.crossVolume = { _, _ in kind == .move }
        probe.supportsMetadata = { _ in kind == .move }
        let command =
            kind == .move
            ? ["/bin/mv", "--", source.path, target.path]
            : ["/bin/cp", "-pR", "--", source.path, target.path]
        let batch = AdministratorTransferBatch(kind: kind, commands: [command], probe: probe) { _, _, _ in
            calls.add()
            return .cancelled
        }
        let outcome = await Task.detached { batch.run(viaHelper: true) }.value
        guard case .failed = outcome else { Issue.record("Expected administrator transfer refusal"); return }
        #expect(calls.value == 0 && batch.completion.targets.isEmpty)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test(arguments: [FileOperationKind.move, .copy])
    func administratorRevalidatesThePlannedCommandOnItsWorker(kind: FileOperationKind) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        ui.authenticates = true
        let plan = FileOperationsController.administratorCommands(kind, [source], targets: [:], to: folder)
        let checked = Flag(), dispatched = Flag()
        c.transferProbe.crossVolume = { _, _ in
            #expect(!Thread.isMainThread)
            checked.set()
            return kind == .move
        }
        c.transferProbe.supportsMetadata = { _ in false }
        let real = FileOperationsController.elevate
        defer { FileOperationsController.elevate = real }
        FileOperationsController.elevate = { _, _, _ in
            dispatched.set(); return .cancelled
        }
        var result: Bool?
        c.authorize(verb: kind.rawValue, items: [source], commands: plan.commands, kind: kind, window: nil) { result = $0 }
        #expect(await eventually { result == false })
        #expect(checked.isSet && !dispatched.isSet)
        #expect(ui.authorizationErrors.first?.contains("cannot bypass") == true)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test(arguments: [FileOperationKind.copy, .move])
    func operandFreeInvocationCannotExemptAnotherCommand(kind: FileOperationKind) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        ui.authenticates = true
        let tool = kind == .copy ? "/bin/cp" : "/bin/mv"
        let plan = FileOperationsController.administratorCommands(kind, [source], targets: [:], to: folder)
        let real = FileOperationsController.elevate, dispatched = Flag()
        defer { FileOperationsController.elevate = real }
        FileOperationsController.elevate = { _, _, _ in
            dispatched.set(); return .done
        }
        var result: Bool?
        c.authorize(verb: kind.rawValue, items: [source], commands: [[tool]] + plan.commands, kind: kind, window: nil) {
            result = $0
        }
        #expect(await eventually { result == false })
        #expect(!dispatched.isSet && c.activities.last?.state == .failed)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test func malformedExplicitTransfersNeverReachEitherBackend() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let calls = Counter()
        for command in [[], ["/bin/cp"], ["/bin/other", "--", source.path, folder.path]] {
            let batch = AdministratorTransferBatch(kind: .copy, commands: [command]) { _, _, _ in
                calls.add()
                return .done
            }
            for helper in [true, false] {
                let outcome = await Task.detached { batch.runExplicit(viaHelper: helper) }.value
                guard case .failed = outcome else { Issue.record("Expected invalid command refusal"); return }
            }
        }
        #expect(calls.value == 0 && scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test func metadataDeclineCancelsWholeBatchBeforeMutation() async throws {
        let scratch = try Scratch(), a = try scratch.file("src/a", "one"), b = try scratch.file("src/b", "two")
        let folder = try scratch.folder("dst")
        let ui = ScriptedUI(confirms: false), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        c.transferProbe.crossVolume = { source, _ in source == b }
        c.transferProbe.supportsMetadata = { _ in false }
        let results = try await c.perform(.move, [a, b], to: folder)
        #expect(c.activities.last?.transferNotices.map(\.metadataAtRisk) == [false, true])
        #expect(ui.questions.count == 1 && c.activities.last?.state == .cancelled)
        #expect(c.activities.last?.notice?.contains("Metadata loss was not approved") == true)
        #expect(results.isEmpty && scratch.listing("dst").isEmpty && scratch.listing("src") == ["a", "b"])
    }

    @Test func decliningMetadataLossCancelsCopy() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(confirms: false), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        c.transferProbe.supportsMetadata = { _ in false }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(results.isEmpty && ui.questions.count == 1 && ui.questions.first?.detail.contains("metadata") == true)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test func consentingToMetadataLossStillRequiresVerification() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        c.transferProbe.supportsMetadata = { _ in false }
        c.prepareJob = { job in
            job.allowsClone = false
            job.copyMetadata = { _, _ in false }
        }
        let results = try await c.perform(.move, [source], to: folder)
        #expect(ui.questions.count == 1 && ui.questions.first?.detail.contains("verify") == true)
        #expect(results == [scratch.path("dst/a")] && scratch.read("dst/a") == "original")
        #expect(scratch.read("src/a") == nil && (c.activities.last?.progress?.verifiedBytes ?? 0) > 0)
    }

    @Test func defaultPresenterDeclinesEvenWhenGeneralConfirmationWouldAccept() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        c.transferProbe.supportsMetadata = { _ in false }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(results.isEmpty && ui.questions.isEmpty && c.activities.last?.state == .cancelled)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test func interruptionReleasesUnansweredRiskPrompt() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch), presenter = RiskUI(ui)
        c.ui = presenter
        presenter.pending = { job in job.interrupt() }
        c.transferProbe.supportsMetadata = { _ in false }
        c.run(.move, [source], to: folder, window: nil)
        await ui.nextJobFinished()
        #expect(presenter.dismissed && c.activities.last?.state == .interrupted)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test func metadataConsentPreservesCopyUndoOnUnknownVolume() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        c.transferProbe.crossVolume = { _, _ in nil }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(results == [scratch.path("dst/a")] && ui.questions.count == 1)
        #expect(c.activities.last?.transferNotices.first?.canUndo == true)
        guard case .created(let targets)? = c.undoStack.last else { Issue.record("Missing copy record"); return }
        #expect(targets == results && scratch.read("src/a") == "original")
    }

    @Test(arguments: [true, false])
    func stopReleasesUnansweredRiskPrompt(beforeCopy: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch), presenter = RiskUI(ui)
        c.ui = presenter
        presenter.pending = { job in DispatchQueue.main.async { job.cancel() } }
        c.transferProbe.supportsMetadata = { _ in !beforeCopy }
        c.prepareJob = { job in
            job.resumableSize = 0
            job.allowsClone = false
            job.copyMetadata = { _, _ in false }
        }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(presenter.dismissed && results.isEmpty && c.activities.last?.state == .cancelled)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test(arguments: [FileOperationKind.copy, .move])
    func lateMetadataConsentKeepsUndoConsistentAcrossMergedChildren(kind: FileOperationKind) async throws {
        let scratch = try Scratch()
        try scratch.file("src/docs/a", "first")
        try scratch.file("src/docs/b", "second")
        try scratch.folder("dst/docs")
        let ui = ScriptedUI(conflicts: [.init(.writeInto)]), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        c.prepareJob = { job in
            job.resumableSize = 0
            job.allowsClone = false
            job.copyMetadata = { source, _ in source.lastPathComponent != "b" }
        }
        _ = try await c.perform(kind, [scratch.path("src/docs")], to: scratch.path("dst"))
        #expect(ui.questions.count == 1 && ui.errors.isEmpty)
        #expect(scratch.read("dst/docs/a") == "first" && scratch.read("dst/docs/b") == "second")
        #expect(c.activities.last?.transferNotices.first?.canUndo == (kind == .copy))
        if kind == .copy {
            guard case .created(let targets)? = c.undoStack.last else { Issue.record("Missing copy record"); return }
            #expect(targets == [scratch.path("dst/docs/a"), scratch.path("dst/docs/b")])
        } else {
            #expect(!c.canUndo)
        }
    }

    @Test func stopDuringPreflightPreventsMutation() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        ui.onJobStarted = { [weak c] job in
            c?.transferProbe.supportsMetadata = { [weak job] _ in
                job?.cancel()
                return true
            }
        }
        let results = try await c.perform(.move, [source], to: folder)
        #expect(results.isEmpty && c.activities.last?.state == .cancelled && !c.canUndo)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test(arguments: [true, false])
    func unexpectedMetadataFailureOffersAChoiceBeforePublication(accept: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(confirms: accept), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        let attempted = Locked(false)
        c.prepareJob = { job in
            job.resumableSize = 0
            job.allowsClone = false
            job.copyMetadata = { _, _ in
                attempted.change { $0 = true }; return false
            }
        }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(attempted.value && c.canUndo == accept && scratch.read("src/a") == "original")
        #expect(c.activities.last?.transferNotices.first?.metadataAtRisk == true)
        #expect(ui.questions.first?.detail.contains("metadata") == true)
        if accept {
            #expect(ui.questions.count == 1 && ui.errors.isEmpty)
            #expect(results == [scratch.path("dst/a")] && scratch.read("dst/a") == "original")
        } else {
            #expect(ui.questions.count == 1 && !ui.errors.isEmpty && results.isEmpty && scratch.listing("dst").isEmpty)
        }
    }

    @Test func deniedDestinationDoesNotAskToOverwrite() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original")
        try scratch.file("dst/a", "existing")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        c.transferProbe.writable = { _ in false }
        let results = try await c.perform(.copy, [source], to: scratch.path("dst"))
        #expect(results.isEmpty && ui.conflicts.isEmpty && !ui.errors.isEmpty)
        #expect(scratch.read("dst/a") == "existing" && scratch.read("src/a") == "original")
    }

    @Test(arguments: [true, false])
    func duplicateAndKeepBothRecordTheActualNewName(duplicate: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a.txt", "original")
        let folder = try scratch.folder(duplicate ? "src" : "dst")
        if !duplicate { try scratch.file("dst/a.txt", "existing") }
        let ui = ScriptedUI(conflicts: duplicate ? [] : [.init(.keepBoth)])
        let c = controller(ui, scratch)
        c.transferProbe.crossVolume = { _, _ in false }
        let results = try await c.perform(.copy, [source], to: folder)
        let expected = scratch.path(duplicate ? "src/a copy.txt" : "dst/a (1).txt")
        #expect(results == [expected] && c.canUndo)
        guard case .created(let targets)? = c.undoStack.last else { Issue.record("Missing copy record"); return }
        #expect(targets == [expected])
        #expect(c.activities.last?.transferNotices.first?.canUndo == true)
        let trash = try scratch.folder("trash")
        c.localUndo = { record, _ in
            try FileActions.undo(
                record,
                trash: { urls in
                    try urls.map { url in
                        let saved = trash.appendingPathComponent(url.lastPathComponent)
                        try FileManager.default.moveItem(at: url, to: saved)
                        return (original: url, inTrash: saved)
                    }
                })
        }
        c.undo(window: nil)
        #expect(c.canRedo && !FileJob.itemExists(at: expected))
        #expect(scratch.read("src/a.txt") == "original")
        if !duplicate { #expect(scratch.read("dst/a.txt") == "existing") }
    }

    @Test(arguments: [FileOperationKind.copy, .move])
    func writeIntoSkipsDestinationLinks(kind: FileOperationKind) async throws {
        let scratch = try Scratch(), folder = try scratch.folder("dst")
        try scratch.file("src/docs/new", "original")
        try scratch.file("outside/existing", "unchanged")
        let link = try scratch.symlink("dst/docs", to: "../outside")
        let ui = ScriptedUI(conflicts: [.init(.writeInto)]), c = controller(ui, scratch)
        let results = try await c.perform(kind, [scratch.path("src/docs")], to: folder)
        #expect(results.isEmpty && !c.canUndo && ui.conflicts.count == 1)
        #expect(scratch.listing("outside") == ["existing"] && scratch.read("src/docs/new") == "original")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "../outside")
    }

    @Test func mergeRecordsOnlyNewChildren() async throws {
        let scratch = try Scratch()
        try scratch.file("src/docs/new", "new")
        try scratch.file("dst/docs/existing", "old")
        let ui = ScriptedUI(conflicts: [.init(.writeInto)]), c = controller(ui, scratch)
        _ = try await c.perform(.copy, [scratch.path("src/docs")], to: scratch.path("dst"))
        guard case .created(let targets)? = c.undoStack.last else { Issue.record("Missing merge record"); return }
        #expect(targets == [scratch.path("dst/docs/new")])
        #expect(scratch.read("dst/docs/existing") == "old")
    }

    @Test func mixedBatchRecordsOnlyUndoableCreations() async throws {
        let scratch = try Scratch(), a = try scratch.file("src/a", "new"), b = try scratch.file("src/b", "other")
        try scratch.file("dst/a", "existing")
        let ui = ScriptedUI(conflicts: [.init(.overwrite)]), c = controller(ui, scratch)
        let results = try await c.perform(.copy, [a, b], to: scratch.path("dst"))
        let activity = try #require(c.activities.last)
        #expect(results.count == 2 && scratch.read("dst/a") == "new")
        #expect(activity.transferNotices.first?.hasConflict == true)
        #expect(activity.transferNotices.first?.message.contains("Replace the existing item") == true)
        #expect(activity.transferNotices.map(\.canUndo) == [false, true])
        let summary = try #require(activity.transferNoticeText)
        #expect(summary.contains(a.path) && summary.contains(b.path) && activity.notice == nil)
        guard case .created(let targets)? = c.undoStack.last else { Issue.record("Missing copy record"); return }
        #expect(targets == [scratch.path("dst/b")])
    }

    @Test func unknownVolumeBlocksRemovalAndUnattendedMetadataLoss() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let c = controller(ScriptedUI(), scratch)
        c.ui = nil
        c.transferProbe.crossVolume = { _, _ in nil }
        let moved = try await c.perform(.move, [source], to: folder)
        #expect(moved.isEmpty && c.activities.last?.transferNotices.first?.canRemoveOriginal == false)
        let copied = try await c.perform(.copy, [source], to: folder)
        #expect(copied.isEmpty && c.activities.last?.state == .cancelled)
        #expect(scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test(arguments: [true, false])
    func deniedCopyCannotBypassMetadataConsent(deniedAtPreflight: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original"), folder = try scratch.folder("dst")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        c.ui = RiskUI(ui)
        c.transferProbe.supportsMetadata = { _ in false }
        ui.authenticates = true
        let dispatched = Locked(0)
        let original = FileOperationsController.elevate
        FileOperationsController.elevate = { _, _, _ in
            dispatched.change { $0 += 1 }; return .cancelled
        }
        defer { FileOperationsController.elevate = original }
        let checks = Locked(0)
        c.transferProbe.writable = { url in
            if url.path != folder.path { return true }
            return checks.change {
                $0 += 1; return !deniedAtPreflight && $0 == 1
            }
        }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(results.isEmpty && dispatched.value == 0)
        if deniedAtPreflight {
            #expect(ui.questions.isEmpty && c.activities.last?.transferNotices.first?.metadataAtRisk == true)
        } else {
            #expect(checks.value > 1 && ui.questions.count == 1 && ui.questions.first?.detail.contains("metadata") == true)
        }
        #expect(c.activities.last?.job?.denied == [source] && scratch.listing("dst").isEmpty)
        #expect(scratch.read("src/a") == "original")
    }

    @Test func recoveredWritePermissionCannotAuthorizeAnUnreviewedCopy() async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "original")
        let folder = try scratch.folder("dst"), safe = try scratch.folder("safe")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let writable = Flag()
        c.transferProbe.writable = { $0.path != folder.path || writable.isSet }
        c.transferProbe.supportsMetadata = { $0.path == safe.path }
        let results = try await c.perform(.copy, [source], to: folder)
        #expect(results.isEmpty && c.activities.last?.job?.denied == [source] && ui.questions.isEmpty)
        writable.set()
        let commands: [[String]] = [safe, folder].flatMap { destination -> [[String]] in
            FileOperationsController.administratorCommands(.copy, [source], targets: [:], to: destination).commands
        }
        let calls = Counter()
        let batch = AdministratorTransferBatch(kind: .copy, commands: commands, probe: c.transferProbe) { _, _, _ in
            calls.add()
            return .done
        }
        let outcome = await Task.detached { batch.runExplicit(viaHelper: true) }.value
        guard case .failed(let reason) = outcome else { Issue.record("Expected refusal before the first copy"); return }
        #expect(reason.contains("cannot bypass") && calls.value == 0)
        #expect(scratch.listing("safe").isEmpty && scratch.listing("dst").isEmpty && scratch.read("src/a") == "original")
    }

    @Test(arguments: [true, false])
    func conflictRechecksPermissionAndVolumeBeforeReplacement(changeVolume: Bool) async throws {
        let scratch = try Scratch(), source = try scratch.file("src/a", "new")
        try scratch.file("dst/a", "existing")
        let ui = ScriptedUI(), c = controller(ui, scratch)
        let changed = Locked(false)
        c.transferProbe.writable = { _ in changeVolume || !changed.value }
        c.transferProbe.crossVolume = { _, _ in changeVolume && changed.value }
        ui.asyncConflict = { _, _, answer in
            changed.change { $0 = true }
            answer(.init(.overwrite))
        }
        let results = try await c.perform(.move, [source], to: scratch.path("dst"))
        #expect(changed.value && results.isEmpty && !ui.errors.isEmpty)
        #expect(scratch.read("src/a") == "new" && scratch.read("dst/a") == "existing")
        #expect(c.activities.last?.transferNotices.first?.canUndo == false)
    }
}

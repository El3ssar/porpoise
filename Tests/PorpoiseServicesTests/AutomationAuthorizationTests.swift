import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct AutomationAuthorizationTests {
    @Test func deniedAutomationNeverReachesAuthorization() {
        let controller = FileOperationsController()
        var completed = false
        // With normal retry this generates administrator commands and attempts authorization.
        // The automation guard must return before inspecting paths, prompting or invoking the helper.
        controller.retryDenied(
            .move, [URL(fileURLWithPath: "/nonexistent/automation")], targets: [:],
            to: URL(fileURLWithPath: "/Library"), window: nil, allowAuthorization: false
        ) { results in
            #expect(results.isEmpty)
            completed = true
        }
        #expect(completed && controller.activities.isEmpty)
    }

    @Test func realDeniedMoveNeverEntersHelperOrAdministratorPrompt() async throws {
        let scratch = try Scratch(), source = try scratch.file("source"), destination = try scratch.folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path) }
        let controller = FileOperationsController(), ui = ScriptedUI()
        controller.ui = ui
        var authorizationCalls = 0
        controller.authorizationAttempted = { authorizationCalls += 1 }
        // W-245: nor root by any path: the helper (or the administrator prompt) is never asked.
        let elevated = Locked(0)
        let real = FileOperationsController.elevate
        FileOperationsController.elevate = { _, _, _ in
            elevated.change { $0 += 1 }; return .cancelled
        }
        defer { FileOperationsController.elevate = real }
        controller.run(.move, [source], to: destination, window: nil, allowAuthorization: false)
        await ui.nextJobFinished()
        #expect(elevated.value == 0)
        #expect(controller.activities.last?.job?.denied == [source])
        #expect(authorizationCalls == 0 && ui.questions.isEmpty && ui.authorizationErrors.isEmpty)
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(controller.activities.last?.allowsAuthorization == false)
    }

    @Test func unapprovedQueueCannotRunAndRecoveryKeepsNoAuthorization() async throws {
        let scratch = try Scratch(), source = try scratch.file("source"), destination = try scratch.folder("destination")
        let controller = FileOperationsController()
        let pending = controller.queueAutomation(.move, sources: [source], destination: destination, window: nil)
        #expect(pending.state == .waiting && !pending.allowsAuthorization && pending.job == nil)
        controller.retry(pending, window: nil)
        #expect(controller.activities.count == 1)
        #expect(FileManager.default.fileExists(atPath: source.path))
        let snapshot = try #require(await AutomationTransferSnapshot.capture(sources: [source], destination: destination))
        await controller.finishAutomationApproval(pending, approved: false, snapshot: snapshot) { true }
        #expect(controller.activities.isEmpty && FileManager.default.fileExists(atPath: source.path))
        var journal = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        journal.allowsAuthorization = false
        let decoded = try JSONDecoder().decode(JobJournal.self, from: JSONEncoder().encode(journal))
        #expect(FileOperationsController.plan(decoded)?.allowsAuthorization == false)
        journal.allowsAuthorization = nil
        #expect(FileOperationsController.plan(journal)?.allowsAuthorization == true)
    }

    @Test func changedAutomationEntriesRefuseDispatch() async throws {
        for mutation in ["source", "edit", "missing", "destination", "linkTarget"] {
            let scratch = try Scratch()
            let first = try scratch.file("first", "a")
            let second = try scratch.file("second", "b")
            let folder = try scratch.folder("folder")
            let destination = mutation == "linkTarget" ? try scratch.symlink("out", to: folder.path) : folder
            let sources = [first, second]
            let snapshot = try #require(await AutomationTransferSnapshot.capture(sources: sources, destination: destination))
            let controller = FileOperationsController(), ui = ScriptedUI()
            controller.ui = ui
            controller.volumeRoots = { [] }
            let pending = controller.queueAutomation(.move, sources: sources, destination: destination, window: nil)
            switch mutation {
            case "source", "missing":
                try FileManager.default.moveItem(at: second, to: scratch.path("original"))
                if mutation == "source" { try scratch.file("second", "b") }
            case "edit":
                try Data("edited".utf8).write(to: second)
            default:
                try FileManager.default.moveItem(at: folder, to: scratch.path("original"))
                try scratch.folder("folder")
            }
            try #require(await AutomationTransferSnapshot.capture(sources: sources, destination: destination) != snapshot)
            await controller.finishAutomationApproval(pending, approved: true, snapshot: snapshot) { true }
            #expect(controller.activities.isEmpty && ui.errors.count == 1)
            #expect(ui.finishedJobs.isEmpty && ui.questions.isEmpty && ui.authorizationErrors.isEmpty)
            #expect(scratch.read("first") == "a" && scratch.listing("folder").isEmpty)
        }
    }

    @Test func approvalChecksCancellationAndLocalScope() async throws {
        let scratch = try Scratch()
        let source = try scratch.file("source"), destination = try scratch.folder("destination")
        let remote = try #require(URL(string: "sftp://example.invalid/item"))
        #expect(await AutomationTransferSnapshot.capture(sources: [source, remote], destination: destination) == nil)
        #expect(await AutomationTransferSnapshot.capture(sources: [source], destination: remote) == nil)
        #expect(await AutomationTransferSnapshot.capture(sources: [source], destination: source) == nil)
        let snapshot = try #require(await AutomationTransferSnapshot.capture(sources: [source], destination: destination))
        let controller = FileOperationsController(), ui = ScriptedUI()
        controller.ui = ui
        let pending = controller.queueAutomation(.copy, sources: [source], destination: destination, window: nil)
        controller.cancel(pending)
        await controller.finishAutomationApproval(pending, approved: true, snapshot: snapshot) { true }
        #expect(controller.activities.isEmpty && ui.errors.isEmpty && scratch.listing("destination").isEmpty)
    }

    @Test func stableAutomationPreservesLeafLinkAndNoAuthorization() async throws {
        let scratch = try Scratch()
        let target = try scratch.file("target"), link = try scratch.symlink("source", to: target.path)
        let destination = try scratch.folder("destination")
        let snapshot = try #require(await AutomationTransferSnapshot.capture(sources: [link], destination: destination))
        try Data("changed".utf8).write(to: target)
        #expect(await AutomationTransferSnapshot.capture(sources: [link], destination: destination) == snapshot)
        #expect(await AutomationTransferSnapshot.capture(sources: [target], destination: destination) != snapshot)
        let controller = FileOperationsController(), ui = ScriptedUI()
        controller.ui = ui
        let pending = controller.queueAutomation(.copy, sources: [link], destination: destination, window: nil)
        var consentChecks = 0
        // Revoke access while the verification worker is running. Never start a real transfer.
        await controller.finishAutomationApproval(pending, approved: true, snapshot: snapshot) {
            consentChecks += 1
            return consentChecks == 1
        }
        #expect(consentChecks == 2 && !pending.allowsAuthorization && pending.job == nil)
        #expect(controller.activities.isEmpty && ui.errors.count == 1 && scratch.listing("destination").isEmpty)
    }

    @Test func approvalRequiresReviewableLocalBatch() throws {
        let scratch = try Scratch()
        let files = try (1...11).map { try scratch.file("source-\($0)") }
        let folder = try scratch.folder("folder")
        let destination = try scratch.symlink("alias", to: folder.path)
        #expect(AutomationTransferSnapshot.sourceLimit == 100_000)
        #expect(AutomationTransferSnapshot.captureNow(sources: files, destination: destination) != nil)
        let batch = (0..<201).map { scratch.path("item-\($0)") }
        let review = AutomationTransferReview(sources: batch, destination: destination)
        #expect(review.pageCount == 3 && review.text(page: 3) == nil)
        var rendered = [String]()
        for page in 0..<review.pageCount {
            let text = try #require(review.text(page: page))
            let lines = text.components(separatedBy: "\n")
            #expect(lines[1] == AutomationDisplay.quotedPath(destination.path))
            rendered.append(contentsOf: lines.dropFirst(4))
        }
        #expect(rendered == batch.map { AutomationDisplay.quotedPath($0.path) })
        let maximum = AutomationTransferReview(sources: Array(repeating: files[0], count: 100_000), destination: destination)
        #expect(maximum.pageCount == 1000 && maximum.text(page: 999)?.contains("99901–100000") == true)
        // Simulate MNT_LOCAL being absent on the last source or the reached destination.
        for nonlocal in [files[10], destination, files[10].deletingLastPathComponent()] {
            let refused = AutomationTransferSnapshot.captureNow(sources: files, destination: destination) { $0 != nonlocal }
            #expect(refused == nil)
        }
    }

    @Test func workerRejectsReplacementAfterApproval() throws {
        for replaceSource in [true, false] {
            let scratch = try Scratch()
            let source = try scratch.file("source", "original")
            let destination = try scratch.folder("destination")
            let approved = try #require(AutomationTransferSnapshot.captureNow(sources: [source], destination: destination))
            let job = FileJob(kind: .move, sources: [source], destinationFolder: destination)
            approved.bind(to: job)
            let verify = try #require(job.checkAutomationApproval)
            try verify()
            let displaced = scratch.path("original")
            try FileManager.default.moveItem(at: replaceSource ? source : destination, to: displaced)
            if replaceSource { _ = try scratch.file("source", "original") }
            else { _ = try scratch.folder("destination") }
            // Invoke only the worker's admission check. No transfer or elevation.
            #expect(throws: FileOperationError.self) { try verify() }
            #expect(scratch.read("source") == "original" && scratch.listing("destination").isEmpty)
        }
    }

    @Test func automationRechecksEveryItemAfterWaits() throws {
        for conflict in [false, true] {
            for change in ["none", "source", "destination"] {
                let scratch = try Scratch()
                let first = try scratch.file("first", "one")
                let second = try scratch.file("second", "two")
                let folder = try scratch.folder("out")
                if conflict { _ = try scratch.file("out/second", "existing") }
                let job = FileJob(kind: .move, sources: [first, second], destinationFolder: folder)
                let snapshot = try #require(AutomationTransferSnapshot.captureNow(sources: job.sources, destination: folder))
                snapshot.bind(to: job)
                var waits = 0
                func afterWait() {
                    waits += 1
                    do {
                        if change == "source" {
                            try FileManager.default.moveItem(at: second, to: scratch.path("original"))
                            _ = try scratch.file("second", "replacement")
                        } else if change == "destination" {
                            try FileManager.default.moveItem(at: folder, to: scratch.path("previous"))
                            _ = try scratch.folder("out")
                        }
                    } catch { Issue.record(error) }
                }
                job.onEvent = { event in
                    if !conflict, event == .finished(index: 0, outcome: .done) { afterWait() }
                }
                job.resolveConflict = { _ in
                    if conflict { afterWait() }
                    return ConflictAnswer(.rename("renamed"))
                }
                _ = try job.run()
                #expect(waits == 1)
                let previous = change == "destination" ? "previous" : "out"
                #expect(scratch.read(previous + "/first") == "one")
                if conflict { #expect(scratch.read(previous + "/second") == "existing") }
                let result = conflict ? "out/renamed" : "out/second"
                if change == "none" {
                    #expect(job.errors.isEmpty && scratch.read(result) == "two")
                    #expect(scratch.read("second") == nil)
                } else {
                    #expect(job.failedSources == [second] && job.errors.count == 1)
                    #expect(scratch.read(result) == nil)
                    #expect(scratch.read("second") == (change == "source" ? "replacement" : "two"))
                    if change == "source" { #expect(scratch.read("original") == "two") }
                }
            }
        }
    }

    @Test func nestedMergeRejectsRootReplacement() throws {
        for swap in ["source", "out", "out/source", "link"] {
            let scratch = try Scratch()
            let source = try scratch.folder("source")
            let destination = try scratch.folder("out")
            _ = try scratch.file("source/data", "approved")
            _ = try scratch.file("out/source/data", "existing")
            let job = FileJob(kind: .move, sources: [source], destinationFolder: destination)
            let snapshot = try #require(AutomationTransferSnapshot.captureNow(sources: job.sources, destination: destination))
            snapshot.bind(to: job)
            var conflicts = 0
            job.resolveConflict = { _ in
                conflicts += 1
                if conflicts == 1 { return ConflictAnswer(.writeInto) }
                do {
                    try FileManager.default.moveItem(at: scratch.path(swap == "link" ? "out/source" : swap), to: scratch.path("original"))
                    if swap == "link" {
                        let other = try scratch.folder("other")
                        _ = try scratch.symlink("out/source", to: other.path)
                    }
                    _ = try scratch.file(swap == "source" ? "source/data" : "out/source/data", "replacement")
                } catch { Issue.record(error) }
                return ConflictAnswer(.rename("renamed"))
            }
            do { _ = try job.run() } catch { #expect(!job.errors.isEmpty) }
            #expect(conflicts == 2 && !job.errors.isEmpty)
            #expect(scratch.read("out/source/renamed") == nil)
            #expect(scratch.read("source/data") == (swap == "source" ? "replacement" : "approved"))
            #expect(scratch.read("out/source/data") == (swap == "source" ? "existing" : "replacement"))
        }
    }

    @Test func approvalPlaceholdersCannotBeRetried() async throws {
        for outcome in ["denied", "expired", "approved"] {
            let scratch = try Scratch()
            let source = try scratch.file("source", "original")
            let destination = try scratch.folder("out")
            let snapshot = try #require(AutomationTransferSnapshot.captureNow(sources: [source], destination: destination))
            let controller = FileOperationsController(), ui = ScriptedUI()
            controller.ui = ui
            controller.journals = JournalStore(folder: try scratch.folder("journals"))
            controller.environment = JobEnvironmentMonitor(monitorsNetwork: false)
            controller.concurrency = 1
            // Hold the queue so even a failed assertion cannot start a second worker.
            let blocker = controller.queueAutomation(.copy, sources: [source], destination: destination, window: nil)
            let pending = controller.queueAutomation(.copy, sources: [source], destination: destination, window: nil)
            await controller.finishAutomationApproval(pending, approved: outcome != "denied", snapshot: snapshot) {
                outcome != "expired"
            }
            let count = outcome == "approved" ? 2 : 1
            #expect(controller.activities.count == count && !pending.awaitingAutomationApproval)
            #expect(pending.retryUnsafe && pending.job == nil && !pending.allowsAuthorization)
            controller.retry(pending, window: nil)
            #expect(controller.activities.count == count && controller.activities.first === blocker)
            for activity in controller.activities where activity !== blocker {
                #expect(activity.state == .queued && activity.retryUnsafe && !activity.allowsAuthorization)
                controller.cancel(activity)
            }
            controller.journals.flush()
            #expect(scratch.listing("out").isEmpty && ui.finishedJobs.isEmpty)
        }
    }

    @Test func automationJournalKeepsApprovedEntriesAcrossQueueAndRestart() async throws {
        for replacement in ["source", "destination", "none"] {
            let scratch = try Scratch()
            let source = try scratch.file("source", "approved")
            let destination = try scratch.folder("out")
            let snapshot = try #require(AutomationTransferSnapshot.captureNow(sources: [source], destination: destination))
            let original = try #require(JobJournal.Fingerprint.root(source))
            let folderID = try #require(JobJournal.FolderIdentity(destination))
            let store = try scratch.folder("journals")
            let controller = FileOperationsController(), ui = ScriptedUI()
            controller.ui = ui
            controller.volumeRoots = { [] }
            controller.journals = JournalStore(folder: store)
            controller.history = OperationHistory(file: scratch.path("history"))
            controller.environment = JobEnvironmentMonitor(monitorsNetwork: false)
            controller.concurrency = 1
            let hold = controller.queueAutomation(.copy, sources: [source], destination: destination, window: nil)
            let pending = controller.queueAutomation(.move, sources: [source], destination: destination, window: nil)
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let sentinel = JobJournal(id: UUID(), kind: .copy, sources: [], destination: nil)
            controller.journals.begin {
                if gate.wait(timeout: .now() + 15) == .timedOut { Issue.record("Journal gate timed out") }
                return sentinel
            }
            await controller.finishAutomationApproval(pending, approved: true, snapshot: snapshot) { true }
            let job = try #require(controller.activities.last)
            try #require(job !== hold && job.state == .queued && job.kind == .move)
            if replacement == "source" {
                try FileManager.default.moveItem(at: source, to: scratch.path("saved"))
                _ = try scratch.file("source", "different")
            } else if replacement == "destination" {
                try FileManager.default.moveItem(at: destination, to: scratch.path("saved"))
                _ = try scratch.folder("out")
            }
            gate.signal()
            controller.interruptAll(timeout: 0)
            let cold = JournalStore(folder: store)
            let journal = try #require(cold.all().first { $0.id == job.id })
            #expect(journal.allowsAuthorization == false && journal.automationApproval == snapshot)
            #expect(journal.items.first?.fingerprint == original && journal.destinationIdentity == folderID)
            let plan = try #require(FileOperationsController.plan(journal, fromStore: true))
            #expect(plan.canResume == (replacement == "none") && !plan.allowsAuthorization)
            #expect(!plan.canResume ? plan.isDeferred : plan.sources == [source])
            #expect(cold.all().contains(journal) && ui.finishedJobs.isEmpty && scratch.listing("out").isEmpty)
            var older = journal
            older.automationApproval = nil
            #expect(FileOperationsController.plan(older)?.canResume == false)
        }
    }

    @Test func automationRecoveryRetainsConsentAndRejectsLateReplacement() async throws {
        let scratch = try Scratch()
        let first = try scratch.file("first", "one"), second = try scratch.file("second", "two")
        let folder = try scratch.folder("out")
        let approval = try #require(AutomationTransferSnapshot.captureNow(sources: [first, second], destination: folder))
        var original = try #require(approval.approvedJournal(kind: .move, sources: [first, second], destination: folder))
        try FileManager.default.moveItem(at: first, to: scratch.path("out/first"))
        original.apply(.finished(index: 0, outcome: .done))
        let directory = try scratch.folder("journals")
        try JournalStore(folder: directory).persist(original)
        let controller = FileOperationsController(), ui = ScriptedUI()
        controller.ui = ui
        controller.volumeRoots = { [] }
        controller.journals = JournalStore(folder: directory)
        controller.history = OperationHistory(file: scratch.path("history"))
        controller.environment = JobEnvironmentMonitor(monitorsNetwork: false)
        let stored = try #require(controller.journals.all().first)
        let plan = try #require(FileOperationsController.plan(stored, fromStore: true))
        try #require(plan.canResume && plan.sources == [second] && !plan.allowsAuthorization)
        var starts = 0
        ui.onJobStarted = { job in
            starts += 1
            #expect(job.sources == [second] && job.checkAutomationApproval != nil)
            do {
                try FileManager.default.moveItem(at: second, to: scratch.path("saved"))
                _ = try scratch.file("second", "replacement")
            } catch { Issue.record(error); job.cancel() }
        }
        var finished = false
        controller.recover(plan, window: nil) { _ in finished = true }
        try #require(await eventually(10) { finished })
        let failed = try #require(controller.activities.last)
        #expect(starts == 1 && failed.state == .failed && failed.job != nil)
        #expect(controller.activities.allSatisfy { !$0.allowsAuthorization && $0.retryUnsafe })
        let ids = controller.activities.map(\.id)
        for activity in controller.activities { controller.retry(activity, window: nil) }
        #expect(controller.activities.map(\.id) == ids && starts == 1)
        controller.journals.flush()
        controller.history.flush()
        let retained = try #require(JournalStore(folder: directory).all().first)
        #expect(retained.automationApproval == approval && retained.allowsAuthorization == false)
        #expect(retained.items.contains { $0.source == first && $0.state == .done })
        #expect(FileOperationsController.plan(retained)?.canResume == false)
        #expect(scratch.read("second") == "replacement" && scratch.read("saved") == "two")
        #expect(scratch.listing("out") == ["first"] && ui.authorizationErrors.isEmpty)
    }
}

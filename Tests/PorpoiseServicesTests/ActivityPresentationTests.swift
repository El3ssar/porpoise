import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import Testing

@testable import PorpoiseServices

struct ActivityPresentationTests {
    private func activity(destination: URL? = URL(fileURLWithPath: "/fixture/target"), pauseUnavailable: String? = nil) -> Activity {
        Activity(
            kind: .copy, sources: [URL(fileURLWithPath: "/fixture/report.txt")], destination: destination, job: nil,
            pauseUnavailable: pauseUnavailable)
    }

    @Test func blockedOutputHidesStaleEstimatesAndIncludesWaitInNextRate() throws {
        let a = activity()
        let job = FileJob(kind: .copy, sources: a.sources, destinationFolder: a.destination)
        let local = Activity(kind: .copy, sources: a.sources, destination: a.destination, job: job)
        local.state = .running
        var p = try #require(local.progress)
        p.totalBytes = 100_000
        local.updateProgress(p, at: 0)
        p.doneBytes = 10_000
        local.updateProgress(p, at: 1)
        #expect(local.transferSummary.bytesPerSecond == 10_000)
        let samples = local.transferSummary.speedSamples.count
        local.control.withDriveFlush {
            #expect(!local.refreshDriveWait(at: 1.1))
            #expect(local.refreshDriveWait(at: 1.5))
            #expect(!local.refreshDriveWait(at: 5))
            #expect(ActivityPresentation(local).detailLine == "Flushing to drive…")
            #expect(local.transferSummary.speedText == nil && local.transferSummary.timeLeftText == nil)
            #expect(local.transferSummary.speedSamples.count == samples)
            local.environmentNotice = "Waiting for power"
            #expect(local.statusText == "Waiting for power")
            local.environmentNotice = nil
        }
        #expect(local.refreshDriveWait(at: 6))
        #expect(local.statusText == "Waiting for progress…")
        p.doneBytes += 1_000
        local.updateProgress(p, at: 11)
        #expect(local.transferSummary.bytesPerSecond == 100)
        #expect(local.transferWait == nil)
        #expect(local.transferSummary.timeLeftText == "Estimating time…")
    }

    @Test func acceptedBytesAreNotCompletionUntilPublication() throws {
        let a = activity()
        let job = FileJob(kind: .move, sources: a.sources, destinationFolder: a.destination)
        let local = Activity(kind: .move, sources: a.sources, destination: a.destination, job: job)
        local.state = .running
        var p = try #require(local.progress)
        p.totalBytes = 100
        p.doneBytes = 100
        local.updateProgress(p, at: 0)
        #expect(local.statusText == "Finishing…")
        #expect(local.fraction < 1 && ActivityPresentation.aggregateFraction([local]) < 1)
        #expect(local.transferSummary.doneBytes == 100 && local.transferSummary.timeLeftText == nil)
        local.control.withDriveFlush {
            local.refreshDriveWait(at: 2)
            #expect(ActivityPresentation(local).isIndeterminate)
            local.state = .paused
            #expect(local.transferWait == nil)
        }
        local.state = .running
        p.phase = .verifying
        local.updateProgress(p, at: 4)
        #expect(local.statusText.contains("Verifying move"))
        local.state = .failed
        #expect(local.fraction < 1)
        local.state = .completed
        #expect(local.fraction == 1 && !ActivityPresentation(local).isIndeterminate)
    }

    @Test func transferCardAndStatusShareOneSnapshotAcrossWaitAndLateFailure() {
        let a = activity()
        let job = FileJob(kind: .copy, sources: a.sources, destinationFolder: a.destination)
        let local = Activity(kind: .copy, sources: a.sources, destination: a.destination, job: job)
        local.progress?.totalBytes = 512
        local.progress?.doneBytes = 512
        local.state = .running
        let pending = ActivityPresentation(local)
        #expect(pending.detailLine == "Finishing…" && pending.compactStatus == pending.detailLine)
        #expect(pending.isIndeterminate && pending.transfer.timeLeftText == nil)

        local.environmentNotice = "Waiting for power"
        let waiting = ActivityPresentation(local)
        #expect(waiting.compactStatus == "Waiting for power" && waiting.detailLine == waiting.compactStatus)
        local.state = .waiting
        #expect(ActivityPresentation(local).compactStatus == "Waiting for your answer")
        local.state = .paused
        #expect(ActivityPresentation(local).compactStatus == "Paused")
        local.environmentNotice = nil
        local.state = .completed
        local.errors = ["Could not publish the staged file"]
        let ended = ActivityPresentation(local)
        #expect(!ended.isIndeterminate && ended.fraction < 1)
        #expect(ended.progressActions.contains(.failures) && ended.compactStatus == "Completed with errors")
        #expect(ended.detailLine.contains(local.errors[0]))
        #expect(pending.isIndeterminate && pending.compactStatus == "Finishing…")
    }

    @Test func remotePublicationNeedsConfirmedSuccessBeforeShowingFullProgress() {
        let remote = activity(destination: URL(string: "sftp://fixture.invalid/target")!)
        remote.progress?.totalBytes = 100
        remote.progress?.doneBytes = 100
        for state: Activity.State in [.running, .paused, .waiting, .verifying, .interrupted, .cancelled, .failed] {
            remote.state = state
            #expect(remote.fraction == 0.99)
            #expect(ActivityPresentation.aggregateFraction([remote]) == 0.99)
            #expect(remote.transferSummary.fraction == 0.99)
            #expect(remote.transferSummary.doneBytes == 100)
        }
        remote.errors = ["Upload could not be committed"]
        remote.state = .completed
        #expect(ActivityPresentation(remote).fraction == 0.99)
        remote.errors = []
        #expect(ActivityPresentation(remote).fraction == 1)
    }

    @Test func progressActionsRespectReviewEvenWhenInterrupted() {
        let a = activity()
        a.state = .interrupted
        #expect(ActivityPresentation(a).progressActions == [.retry, .reveal])
        a.retryUnsafe = true
        a.errors = ["Review the remaining items"]
        #expect(ActivityPresentation(a).progressActions == [.failures])
        a.state = .failed
        #expect(ActivityPresentation(a).progressActions == [.failures])
    }

    @Test func lifecycleHasOneTypedActionPolicy() {
        let a = activity()
        a.progress?.totalBytes = 1024; a.progress?.doneBytes = 128
        let states: [(Activity.State, [ActivityAction])] = [
            (.queued, [.earlier, .later, .cancel]), (.running, [.pause, .cancel]), (.paused, [.resume, .cancel]),
            (.waiting, [.cancel]), (.verifying, [.cancel]), (.failed, [.failures, .retry]),
            (.completed, [.reveal]), (.cancelled, [.resume, .reveal]), (.interrupted, [.reveal]),
        ]
        for (state, expected) in states {
            a.state = state
            let presentation = ActivityPresentation(a)
            #expect(presentation.actions == expected)
            #expect(presentation.showsProgress == (state.isActive || state == .queued))
            #expect(presentation.isPaused == (state == .paused))
            #expect(presentation.title == "Copying “report.txt” to target")
            #expect(!presentation.detailLine.isEmpty)
        }
        a.state = .failed
        #expect(ActivityPresentation(a).compactAction == .failures)
        a.state = .paused
        #expect(ActivityPresentation(a).compactAction == .resume)
        a.state = .running
        #expect(ActivityPresentation(a).compactAction == .pause)
        a.errors = ["Unreadable"]
        #expect(ActivityPresentation(a).compactAction == .failures)
        #expect(ActivityPresentation(a).actions.contains(.pause))
        let unpausable = activity(destination: URL(string: "sftp://fixture.invalid/target")!, pauseUnavailable: "Unavailable")
        unpausable.state = .running
        #expect(ActivityPresentation(unpausable).actions == [.cancel])
        unpausable.state = .completed
        #expect(ActivityPresentation(unpausable).actions.isEmpty)
        unpausable.state = .interrupted
        #expect(ActivityPresentation(unpausable).actions.isEmpty)
        for action in ActivityAction.allCases { #expect(!action.symbol.isEmpty && !action.help.isEmpty) }
    }

    @Test func resultSummaryIncludesVerificationAndUsesTheSameDetailEverywhere() throws {
        let a = activity()
        a.state = .completed
        a.progress?.copiedItems = 3
        a.progress?.replacedItems = 1
        a.progress?.skippedIdenticalItems = 2
        a.errors = ["Unreadable"]
        a.failedSources = a.sources
        var verification = CopyVerification.Result()
        verification.files = 3; verification.bytes = 6
        a.verification = verification
        let presentation = ActivityPresentation(a)
        #expect(presentation.detailLine == ActivityPresentation.summary(a))
        #expect(presentation.detailLine.hasPrefix("Copied 3 items to target · 1 couldn’t be copied"))
        #expect(presentation.detailLine.contains("replaced 1") && presentation.detailLine.contains("skipped 2 identical (by size & date)"))
        #expect(presentation.detailLine.hasSuffix("Verified 3 files (6 B): identical to the originals."))
        #expect(presentation.hasFailures && presentation.actions == [.failures, .retry, .reveal])
        a.errors = []
        #expect(!ActivityPresentation(a).hasFailures)
        verification.mismatches = [.init(path: "report.txt", reason: "different")]
        a.verification = verification
        #expect(ActivityPresentation(a).hasFailures)
        a.progress = nil
        #expect(ActivityPresentation.summary(a) == a.statusText)
    }

    @Test(.isolatedSettings) func cancellationKeepsTheActualRetainedSourceFailureVisible() {
        let a = activity()
        a.state = .cancelled
        a.errors = ["Copy published; remaining source retained at an isolated holding folder."]
        a.progress?.retainedCopies = 1
        let presentation = ActivityPresentation(a)
        #expect(presentation.hasFailures)
        #expect(presentation.detailLine == a.errors[0])
        #expect(presentation.actions.contains(.failures))
    }

    @Test(.isolatedSettings) func noticePreparationTitlesAndUnicodeEmphasisStayConsistent() throws {
        let a = activity()
        a.state = .running
        a.notice = "Waiting for network"
        #expect(ActivityPresentation(a).detailLine.hasPrefix("Waiting for network"))
        a.progress?.phase = .preparing
        a.progress?.totalFiles = 12; a.progress?.totalFolders = 2
        #expect(ActivityPresentation(a).isIndeterminate)
        #expect(ActivityPresentation(a).detailLine.contains("Preparing… 12 files · 2 folders"))
        a.openingName = "😀résumé"
        #expect(a.title == "Opening “😀résumé”")
        let range = try #require(ActivityPresentation.quotedRange(in: a.title))
        #expect((a.title as NSString).substring(with: range) == "“😀résumé”")
        #expect(ActivityPresentation.quotedRange(in: "No quoted name") == nil)
        a.state = .completed
        a.progress?.doneBytes = 0
        #expect(ActivityPresentation.summary(a) == "Downloaded")  // not "Copied 0 items"
        a.progress?.doneBytes = 2048
        #expect(ActivityPresentation.summary(a) == "Downloaded \(FileFormat.size(2048))")
        a.cloudTitle = "Custom cloud operation"
        #expect(ActivityPresentation(a).title == "Custom cloud operation")
        let many = Activity(kind: .trash, sources: a.sources + a.sources, destination: nil, job: nil)
        #expect(many.title == "Moving 2 items to the Trash")
        many.state = .completed
        // The status names what went, not just "Done".
        #expect(ActivityPresentation.summary(many) == "Moved 2 items to the Trash")
        let one = Activity(kind: .trash, sources: a.sources, destination: nil, job: nil)
        one.state = .completed
        #expect(one.title == "Moving “report.txt” to the Trash")
        #expect(ActivityPresentation.summary(one) == "Moved “report.txt” to the Trash")
        let deleted = Activity(kind: .delete, sources: a.sources + a.sources, destination: nil, job: nil)
        deleted.state = .completed
        #expect(ActivityPresentation.summary(deleted) == "Deleted 2 items")
        deleted.errors = ["Permission denied"]
        #expect(ActivityPresentation.summary(deleted) == deleted.statusText)  // what failed is told instead
    }

    @Test func aggregatesUseBytesThenItemsWithoutIntegerOverflow() {
        let a = activity(), b = activity()
        #expect(ActivityPresentation.aggregateFraction([]) == 1)
        a.progress?.totalItems = 2; a.progress?.doneItems = 1
        b.progress?.totalItems = 4; b.progress?.doneItems = 1
        #expect(ActivityPresentation.aggregateFraction([a, b]) == 0.375)
        a.progress?.totalBytes = Int64.max; a.progress?.doneBytes = Int64.max / 2
        b.progress?.totalBytes = Int64.max; b.progress?.doneBytes = Int64.max / 2
        #expect(abs(ActivityPresentation.aggregateFraction([a, b]) - 0.5) < 0.00001)
        a.progress?.totalBytes = 1; a.progress?.doneBytes = 2
        #expect(ActivityPresentation.aggregateFraction([a]) < 1 && ActivityPresentation(a).fraction < 1)
        a.state = .completed
        #expect(ActivityPresentation.aggregateFraction([a]) == 1 && ActivityPresentation(a).fraction == 1)
    }

    @Test func cloudEditActionsKeepProviderHelpAndStateTogether() {
        #expect(EditActivityAction.actions(for: .conflict) == [.keepBoth, .openBoth, .replace])
        #expect(EditActivityAction.actions(for: .unsent("Offline")) == [.send])
        for mark: CloudEditMark in [.editing, .saving, .saved] { #expect(EditActivityAction.actions(for: mark) == [.show]) }
        for action in EditActivityAction.allCases {
            #expect(!action.title(service: "Dropbox").isEmpty && !action.help(service: "Dropbox").isEmpty)
            #expect(!action.title(service: "Dropbox").contains("Google") && !action.help(service: "Dropbox").contains("Google"))
        }
        #expect(EditActivityAction.allCases.allSatisfy { !$0.title(service: "Dropbox").contains("Copy") })
        #expect(EditActivityAction.send.help(service: "Dropbox").contains("Dropbox"))
    }
}

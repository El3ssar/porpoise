import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

#if FILE_SAFETY_RECOVERY
@MainActor @Suite(.serialized, .isolatedSettings) struct FileSafetyAcceptanceTests {
    @Test(arguments: [FileOperationKind.delete, .trash])
    func aSameInodeEditIsNeverOfferedForDestructiveRecovery(kind: FileOperationKind) throws {
        let scratch = try Scratch("recovery-same-inode")
        let file = try scratch.file("draft.txt", "yesterday")
        let job = JobJournal(id: UUID(), kind: kind, sources: [file], destination: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" and today".utf8))
        try handle.close()
        try #require(JobJournal.Fingerprint(file)?.inode == job.items[0].fingerprint?.inode)
        let plan = try #require(FileOperationsController.plan(job))
        #expect(plan.sources.isEmpty)
        #expect(!plan.notes.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8) == "yesterday and today")
    }

    @Test func aTemporarilyMissingDestinationRemainsRecoverable() throws {
        let scratch = try Scratch("recovery-away")
        let source = try scratch.file("draft.txt", "original")
        let destination = try scratch.folder("destination")
        let offline = scratch.path("offline")
        let job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
        try FileManager.default.moveItem(at: destination, to: offline)
        let away = try #require(FileOperationsController.plan(job))
        #expect(away.sources.isEmpty && !away.notes.isEmpty)
        #expect(away.isDeferred && !away.canResume)
        #expect(away.remainingCount == 1)
        try FileManager.default.moveItem(at: offline, to: destination)
        let back = try #require(FileOperationsController.plan(job))
        #expect(back.sources == [source])
        #expect(!back.isDeferred && back.canResume)
        #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    }
}

#endif

#if FILE_SAFETY_RULES
@Suite struct TransferNoticeAcceptanceTests {
    @Test func aMoveAcrossVolumesExplainsRemovalWithoutDemandingAnExtraClick() {
        let notice = TransferNotice(
            kind: .move, crossVolume: true, sourceWritable: true, destinationWritable: true,
            metadataAtRisk: false, verificationAvailable: true, canUndo: true)
        #expect(notice.requiresCopyThenRemoval && notice.canProceed && !notice.needsConfirmation)
        #expect(!notice.message.isEmpty)
        for risk in [true, false] {
            let unsafe = TransferNotice(
                kind: .move, crossVolume: true, sourceWritable: true, destinationWritable: true,
                metadataAtRisk: risk, verificationAvailable: risk, canUndo: false)
            #expect(unsafe.needsConfirmation || !unsafe.canProceed)
            #expect(!unsafe.canUndo && !unsafe.message.isEmpty)
            if !risk { #expect(!unsafe.canRemoveOriginal) }
        }
    }

    @Test func aReadOnlySourceAllowsCopyButNotMove() {
        for kind in [FileOperationKind.move, .copy] {
            for writable in [false, true] {
                let notice = TransferNotice(
                    kind: kind, crossVolume: true, sourceWritable: false, destinationWritable: writable,
                    metadataAtRisk: false, verificationAvailable: true, canUndo: true)
                #expect(notice.canProceed == (kind == .copy && writable))
                #expect(!notice.canRemoveOriginal)
            }
        }
    }
}
#endif

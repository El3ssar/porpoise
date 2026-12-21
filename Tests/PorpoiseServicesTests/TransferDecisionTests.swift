import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseTestSupport
import Testing

@Suite(.serialized) struct TransferDecisionTests {
    @Test func conflictChoiceCannotFollowReplacement() throws {
        for first in [true, false] {
            let scratch = try Scratch()
            let source = try scratch.folder("source")
            let destination = try scratch.folder("out")
            _ = try scratch.file("source/data", "approved")
            _ = try scratch.file("out/source/data", "existing")
            let job = FileJob(kind: .move, sources: [source], destinationFolder: destination)
            var conflicts = 0
            job.resolveConflict = { _ in
                conflicts += 1
                if first || conflicts == 2 {
                    do {
                        try FileManager.default.moveItem(at: scratch.path(first ? "out/source" : "out/source/data"), to: scratch.path("original"))
                        _ = try scratch.file("out/source/data", "replacement")
                    } catch { Issue.record(error) }
                }
                return ConflictAnswer(conflicts == 1 ? .writeInto : .overwrite)
            }
            _ = try? job.run()
            #expect(conflicts == (first ? 1 : 2) && !job.errors.isEmpty)
            #expect(scratch.read("source/data") == "approved")
            #expect(scratch.read("out/source/data") == "replacement")
        }
    }

    @Test func publicationRechecksBothNamesAfterStaging() throws {
        for replaceStage in [true, false] {
            let scratch = try Scratch()
            let source = try scratch.file("data", "approved")
            let destination = try scratch.folder("out")
            let target = try scratch.file("out/data", "existing")
            let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
            job.resolveConflict = { _ in ConflictAnswer(.overwrite) }
            var stage: URL?
            var swapped: URL?
            job.onEvent = { if case .started(_, let url) = $0 { stage = url } }
            job.validateTransfer = { _, _, _, _ in
                if let stage, FileManager.default.fileExists(atPath: stage.path), swapped == nil {
                    let victim = replaceStage ? stage : target
                    try FileManager.default.moveItem(at: victim, to: scratch.path("original"))
                    try Data("replacement".utf8).write(to: victim)
                    swapped = victim
                }
                return false
            }
            _ = try? job.run()
            let preserved = try #require(swapped)
            #expect(!job.errors.isEmpty)
            #expect(try Data(contentsOf: preserved) == Data("replacement".utf8))
            #expect(scratch.read("out/data") == (replaceStage ? "existing" : "replacement"))
        }
    }

    @Test func metadataCallbackCannotSubstituteStagingFile() throws {
        for success in [true, false] {
            let scratch = try Scratch()
            let source = try scratch.file("data", "approved")
            let destination = try scratch.folder("out")
            let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
            job.resumableSize = 0
            job.allowsClone = false
            job.validateTransfer = { _, _, _, _ in false }
            var swapped: URL?
            job.copyMetadata = { _, stage in
                do {
                    try FileManager.default.moveItem(at: stage, to: scratch.path("original"))
                    try Data("replacement".utf8).write(to: stage)
                    swapped = stage
                } catch { Issue.record(error) }
                return success
            }
            _ = try? job.run()
            let preserved = try #require(swapped)
            #expect(!job.errors.isEmpty)
            #expect(try Data(contentsOf: preserved) == Data("replacement".utf8))
            #expect(scratch.read("out/data") == nil)
        }
    }

    @Test func resumeChecksDescriptorBeforeTruncation() throws {
        for hardLink in [false, true] {
            let scratch = try Scratch()
            let source = try scratch.file("data", "approved")
            let destination = try scratch.folder("out")
            let stage = try scratch.file("out/.partial", "app")
            let other = try scratch.file("other", "unrelated")
            let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
            job.resumableSize = 0
            job.resumePoints[source] = ResumePoint(staging: stage, offset: 3)
            job.onEvent = { event in
                guard case .started = event else { return }
                do {
                    try FileManager.default.moveItem(at: stage, to: scratch.path("original"))
                    if hardLink { try FileManager.default.linkItem(at: other, to: stage) }
                    else { try Data("unrelated".utf8).write(to: stage) }
                } catch { Issue.record(error) }
            }
            _ = try? job.run()
            #expect(!job.errors.isEmpty)
            #expect(scratch.read("out/.partial") == "unrelated")
            #expect(scratch.read("other") == "unrelated")
            #expect(scratch.read("out/data") == nil)
        }
    }
}

import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

struct ParallelSelectionTests {
    @Test func progressJournalAndUndoAgreeAcrossWaves() throws {
        let s = try Scratch()
        let files = try (0..<80).map { try s.file("src/f\($0)", "v\($0)") }
        let job = FileJob(kind: .copy, sources: files, destinationFolder: try s.folder("out"))
        job.parallelLimit = 4
        job.publishInterval = 0
        var latest: JobProgress?
        var events = Array(repeating: "", count: files.count)
        job.onEvent = {
            switch $0 {
            case .started(let i, let stage):
                #expect(stage == nil || stage?.lastPathComponent.hasPrefix(".") == true)
                events[i] += "s"
            case .placed(let i, let target):
                #expect(files[i].lastPathComponent == target.lastPathComponent)
                events[i] += "p"
            case .finished(let i, let outcome):
                #expect(outcome == .done)
                events[i] += "f"
            case .copied: Issue.record("Unexpected resume point")
            }
        }
        job.onProgress = {
            #expect($0.doneBytes >= (latest?.doneBytes ?? 0))
            latest = $0
        }
        let undo = try #require(try job.run())
        #expect(events.allSatisfy { $0 == "spf" })
        #expect(job.results.map(\.lastPathComponent) == files.map(\.lastPathComponent))
        #expect(job.errors.isEmpty && job.remainingSources.isEmpty)
        let final = try #require(latest)
        #expect(final.doneBytes == final.totalBytes && final.doneFiles == 80 && final.doneItems == 80)
        for i in files.indices { #expect(s.read("out/f\(i)") == "v\(i)") }
        _ = try FileActions.undo(undo)
        #expect(s.listing("out").isEmpty)
    }

    @Test func lateWritersAndChangedSourcesRetainTheirContents() throws {
        let s = try Scratch()
        let files = try (0..<12).map { try s.file("src/f\($0)", "old") }
        let job = FileJob(kind: .copy, sources: files, destinationFolder: try s.folder("out"))
        job.parallelLimit = 4
        job.onEvent = {
            guard case .started(let i, _) = $0 else { return }
            do {
                if i == 2 { try s.file("out/f2", "won") }
                if i == 5 { try Data("changed".utf8).write(to: files[i], options: .atomic) }
            } catch { Issue.record(error) }
        }
        _ = try job.run()
        #expect(job.failedSources == [files[2], files[5]])
        #expect(job.results.count == 10 && s.listing("out").count == 11)
        #expect(s.read("out/f2") == "won" && s.read("src/f5") == "changed")
    }

    @Test func sameFolderDuplicateAndMixedLinksStayOnSerialPath() throws {
        let s = try Scratch()
        var files = try (0..<8).map { try s.file("src/f\($0)", "value") }
        let duplicate = FileJob(kind: .copy, sources: files, destinationFolder: s.path("src"))
        duplicate.parallelLimit = 4
        _ = try duplicate.run()
        #expect(duplicate.errors.isEmpty && s.listing("src").count == 16)
        files.append(try s.symlink("src/link", to: "missing"))
        let mixed = FileJob(kind: .copy, sources: files, destinationFolder: try s.folder("out"))
        mixed.parallelLimit = 4
        _ = try mixed.run()
        #expect(mixed.errors.isEmpty && mixed.results.count == files.count)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.path("out/link").path) == "missing")
    }

    @Test func reusedLanesKeepUndoEligibilityAndByteAccountingPerIndex() throws {
        let s = try Scratch()
        let files = try (0..<200).map { try s.file("src/f\($0)", String(repeating: "x", count: $0)) }
        let job = FileJob(kind: .copy, sources: files, destinationFolder: try s.folder("out"))
        job.parallelLimit = 4
        job.transferPlan = files.indices.map { (false, false, $0.isMultiple(of: 2)) }
        var final: JobProgress?
        job.onProgress = { final = $0 }
        guard case .created(let created)? = try job.run() else { Issue.record("Missing undo"); return }
        #expect(created == job.results.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil })
        #expect(final?.doneBytes == 19900 && final?.totalBytes == 19900)
        #expect(final?.doneItems == 200 && final?.doneFiles == 200)
        #expect(job.completedTransfers.count == 200 && job.failedSources.isEmpty)
    }

    @Test func replacedSourceAfterInventoryFailsClosed() throws {
        let s = try Scratch()
        let files = try (0..<140).map { try s.file("src/f\($0)", "v") }
        let job = FileJob(kind: .copy, sources: files, destinationFolder: try s.folder("out"))
        job.parallelLimit = 4
        var replaced = false
        job.onProgress = { update in
            guard update.phase == .transferring, !replaced else { return }
            replaced = true
            do { try Data("new".utf8).write(to: files[100], options: .atomic) } catch { Issue.record(error) }
        }
        _ = try job.run()
        #expect(replaced && job.failedSources == [files[100]])
        #expect(job.results.count == 139 && !s.listing("out").contains("f100"))
    }

    @Test(arguments: [true, false]) func replacedDestinationFolderCannotReceiveCopies(clone: Bool) throws {
        let s = try Scratch()
        let files = try (0..<8).map { try s.file("src/f\($0)", "v") }
        let folder = try s.folder("out")
        let job = FileJob(kind: .copy, sources: files, destinationFolder: folder)
        job.parallelLimit = 4
        job.allowsClone = clone
        var replaced = false
        job.onEvent = { event in
            guard case .started = event, !replaced else { return }
            replaced = true
            do {
                try FileManager.default.moveItem(at: folder, to: s.path("previous"))
                try s.folder("out")
            } catch { Issue.record(error) }
        }
        _ = try job.run()
        #expect(replaced && job.failedSources.count == files.count)
        #expect(s.listing("previous").isEmpty && s.listing("out").isEmpty)
    }

    @Test func cancelOnFirstStartDoesNotPublish() throws {
        let s = try Scratch()
        let files = try (0..<24).map { try s.file("src/f\($0)", "value") }
        let job = FileJob(kind: .copy, sources: files, destinationFolder: try s.folder("out"))
        job.parallelLimit = 4
        job.onEvent = { [weak job] event in if case .started = event { job?.cancel() } }
        _ = try job.run()
        #expect(job.isCancelled && job.results.isEmpty && s.listing("out").isEmpty)
    }
}

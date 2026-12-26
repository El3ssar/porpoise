import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseCore
@testable import PorpoiseFileSystem

@Suite struct BatchCopyTests {
    @Test func orderedCopiesKeepLateConflictsAndDanglingLinksIntact() throws {
        let s = try Scratch()
        let files = try ["first", "raced", "link", "last"].map { try s.file("source/\($0)", $0) }
        let destination = try s.folder("out")
        let link = try s.symlink("out/link", to: "missing")
        let job = FileJob(kind: .copy, sources: files, destinationFolder: destination)
        var events: [String] = []
        var conflicts: [String] = []
        job.resolveConflict = {
            conflicts.append($0.destination.name)
            return ConflictAnswer(.skip)
        }
        job.onEvent = { event in
            switch event {
            case .started(let index, let staging):
                events.append("start \(index)")
                #expect(staging?.exactFileName.hasPrefix(".") == true)
                if index == 1 {
                    // After resolution but before publication, another process creates the destination.
                    do { try s.file("out/raced", "another writer") } catch { Issue.record(error) }
                }
            case .placed(let index, _): events.append("place \(index)")
            case .finished(let index, let outcome): events.append("\(outcome) \(index)")
            case .copied: break
            }
        }
        let record = try job.run()
        #expect(events == ["start 0", "place 0", "done 0", "start 1", "failed 1", "skipped 2", "start 3", "place 3", "done 3"])
        #expect(conflicts == ["link"])
        #expect(job.failedSources == [files[1]])
        #expect(job.results.map(\.exactFileName) == ["first", "last"])
        guard case .created(let created)? = record else { Issue.record("Missing undo history"); return }
        #expect(created == job.results)
        #expect(s.read("out/first") == "first" && s.read("out/last") == "last")
        #expect(s.read("out/raced") == "another writer")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "missing")
        #expect(s.listing("out").sorted() == ["first", "last", "link", "raced"])
    }

    @Test func folderSubstitutedAfterCountingCannotCopyIntoItself() throws {
        let s = try Scratch()
        let first = try s.file("source/first", "first")
        let second = try s.file("source/second", "second")
        let destination = try s.folder("out")
        let job = FileJob(kind: .copy, sources: [first, second], destinationFolder: destination)
        job.onEvent = { event in
            guard case .finished(0, .done) = event else { return }
            do {
                try FileManager.default.removeItem(at: second)
                try FileManager.default.moveItem(at: destination, to: second)
                try s.symlink("out", to: second.path)
            } catch { Issue.record(error) }
        }
        _ = try job.run()
        #expect(job.errors == [FileOperationError.intoItself("second").errorDescription!])
        #expect(s.listing("source/second") == ["first"])
    }
}

import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

struct CopyInventoryTests {
    @Test func bulkCountsNestedFilesWithoutFollowingLinks() throws {
        let scratch = try Scratch()
        let root = try scratch.folder("tree")
        try scratch.folder("tree/sub/empty")
        try scratch.file("tree/sub/冬", "123")
        try scratch.file("tree/.hidden", "4567")
        try scratch.symlink("tree/sub/cycle", to: "..")
        let job = FileJob(kind: .copy, sources: [root], destinationFolder: try scratch.folder("out"))
        var final: JobProgress?
        job.onProgress = { final = $0 }
        _ = try job.run()
        #expect(job.errors.isEmpty)
        let counts = try #require(final)
        #expect(counts.countsAreComplete)
        #expect(counts.totalBytes == 7 && counts.doneBytes == 7)
        #expect(counts.totalFiles == 3 && counts.doneFiles == 3)
        #expect(counts.totalFolders == 3 && counts.doneFolders == 3)
        #expect(scratch.read("out/tree/sub/冬") == "123")
        #expect(scratch.read("out/tree/.hidden") == "4567")
    }
}

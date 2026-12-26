import Darwin
import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

struct CopyBytePipelineTests {
    @Test func largerBlocksMustEarnTheirPlaceAndSlowDevicesStayResponsive() {
        var sizing = CopyBlockSizer(initial: 512 << 10, maximum: 2 << 20)
        sizing.record(bytes: 8 << 20, nanos: 4_000_000)
        #expect(sizing.size == 1 << 20)
        sizing.record(bytes: 8 << 20, nanos: 3_900_000)
        #expect(sizing.size == 512 << 10)
        for _ in 0..<12 { sizing.record(bytes: 8 << 20, nanos: 4_000_000) }
        #expect(sizing.size <= sizing.capacity)
        var slow = CopyBlockSizer(initial: 4 << 20, maximum: 4 << 20)
        for _ in 0..<6 { slow.record(bytes: slow.size, nanos: 150_000_000) }
        #expect(slow.size == 128 << 10)
    }

    @Test func onePendingReadCannotAdvanceAnInterruptedCheckpoint() throws {
        let scratch = try Scratch()
        let input = try scratch.randomFile("input", size: (22 << 20) + 71)
        let destination = try scratch.folder("out")
        let first = FileJob(kind: .copy, sources: [input], destinationFolder: destination)
        first.allowsClone = false
        first.pipelineOverride = true
        first.publishInterval = 0
        var point: ResumePoint?
        first.onEvent = { if case .copied(_, let p) = $0 { point = p } }
        var interruptedAt: Int64 = 0
        first.onProgress = {
            if $0.doneBytes > 0 && interruptedAt == 0 {
                interruptedAt = $0.doneBytes
                first.interrupt()
            }
        }
        defer { first.onProgress = { _ in } }
        _ = try first.run()
        let saved = try #require(point)
        #expect(saved.offset == interruptedAt)
        #expect(saved.offset > 0 && saved.offset <= 4 << 20)
        #expect(try Data(contentsOf: saved.staging) == Data(contentsOf: input).prefix(Int(saved.offset)))
        #expect(!FileJob.itemExists(at: destination.appendingPathComponent("input")))
        let second = FileJob(kind: .copy, sources: [input], destinationFolder: destination)
        second.pipelineOverride = true
        second.resumePoints = [input: saved]
        _ = try second.run()
        #expect(second.errors.isEmpty)
        #expect(FileManager.default.contentsEqual(atPath: input.path, andPath: scratch.path("out/input").path))
        #expect(!FileJob.itemExists(at: saved.staging))
    }

    @Test func cancellingReadAheadLeavesTheOldDestinationAlone() throws {
        let scratch = try Scratch()
        let source = try scratch.randomFile("input", size: 17 << 20)
        let destination = try scratch.folder("out")
        try scratch.file("out/input", "previous")
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
        job.conflictRule = .replace
        job.pipelineOverride = true
        job.allowsClone = false
        job.publishInterval = 0
        job.onProgress = { [weak job] p in if p.doneBytes > 0 { job?.cancel() } }
        _ = try job.run()
        #expect(job.isCancelled && job.results.isEmpty)
        #expect(scratch.listing("out") == ["input"])
        #expect(scratch.read("out/input") == "previous")
    }

    @Test func unexpectedEofOnReadAheadDoesNotReportUnwrittenBytes() throws {
        let scratch = try Scratch()
        let source = try scratch.file("source", "abcd")
        let output = try scratch.file("output")
        let input = try FileHandle(forReadingFrom: source)
        let dest = try FileHandle(forWritingTo: output)
        defer { try? input.close(); try? dest.close() }
        var written = 0
        #expect(throws: POSIXError.self) {
            try CopyBytePipeline.transfer(
                input: input.fileDescriptor, output: dest.fileDescriptor, bytes: 8, initial: 4, maximum: 4, overlap: true,
                adaptive: false, checkpoint: {}, beforeWrite: { _ in }, didWrite: { written += $0 })
        }
        #expect(written == 4)
        #expect(scratch.read("output") == "abcd")
    }
}

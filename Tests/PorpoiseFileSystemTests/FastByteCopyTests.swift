import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

struct FastByteCopyTests {
    @Test func finalSyncPolicyTargetsSupportedUSBFormats() {
        for format in ["msdos", "exfat", "volisle", "extbridge"] { #expect(CopyStorage.requiresFlush(format: format)) }
        for format in ["apfs", "smbfs", "nfs", ""] { #expect(!CopyStorage.requiresFlush(format: format)) }
    }

    @Test(arguments: [false, true])
    func failedFinalSyncKeepsSourceAndPreviousDestination(_ overwrite: Bool) throws {
        let scratch = try Scratch()
        let source = try scratch.file("incoming", "new bytes")
        let folder = try scratch.folder("out")
        if overwrite { try scratch.file("out/incoming", "original") }
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: folder)
        job.conflictRule = .replace
        job.allowsClone = false
        job.resumableSize = 1
        var flushed = false
        let control = job.control
        job.copyMetadata = { _, _ in
            #expect(control.isFlushing)
            return true
        }
        job.flushCopyOutput = { fd in
            #expect(control.isFlushing)
            var info = stat()
            #expect(fstat(fd, &info) == 0 && info.st_size == 9)
            flushed = true
            throw POSIXError(.EIO)
        }
        let undo = try job.run()
        #expect(!control.isFlushing)
        #expect(flushed && job.errors.count == 1 && job.failedSources == [source])
        #expect(undo == nil && job.results.isEmpty && job.completedTransfers.isEmpty)
        #expect(scratch.read("incoming") == "new bytes")
        #expect(scratch.listing("out") == (overwrite ? ["incoming"] : []))
        if overwrite { #expect(scratch.read("out/incoming") == "original") }
    }

    @Test(arguments: [false, true])
    func delayedWriteFailurePreventsPublication(_ overwrite: Bool) throws {
        let scratch = try Scratch()
        let source = try scratch.file("incoming", "new bytes")
        let folder = try scratch.folder("out")
        if overwrite { try scratch.file("out/incoming", "original") }
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: folder)
        job.conflictRule = .replace
        job.allowsClone = false
        job.resumableSize = 1
        var closes = 0
        job.closeCopyOutput = { fd in
            closes += 1
            _ = Darwin.close(fd)
            errno = EIO
            return -1
        }
        let undo = try job.run()
        #expect(closes == 1 && job.errors.count == 1 && job.failedSources == [source])
        #expect(undo == nil && job.results.isEmpty && job.completedTransfers.isEmpty)
        #expect(scratch.read("incoming") == "new bytes")
        #expect(scratch.listing("out") == (overwrite ? ["incoming"] : []))
        if overwrite { #expect(scratch.read("out/incoming") == "original") }
    }

    @Test func aResumePointReferringToTheSourceCannotTruncateIt() throws {
        let scratch = try Scratch()
        let source = try scratch.file("input", "source bytes")
        let destination = try scratch.folder("out")
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
        job.resumableSize = 1
        job.resumePoints = [source: ResumePoint(staging: source, offset: 2)]
        _ = try job.run()
        #expect(!job.errors.isEmpty)
        #expect(scratch.read("input") == "source bytes")
        #expect(scratch.listing("out").isEmpty)
    }

    @Test(arguments: [false, true])
    func sourceReplacementBeforeOrDuringMetadataCannotBePublished(_ duringMetadata: Bool) throws {
        let scratch = try Scratch()
        let source = try scratch.randomFile("input", size: 9 << 20)
        let other = try scratch.randomFile("other", size: 9 << 20, seed: 2)
        let destination = try scratch.folder("out")
        try scratch.file("out/input", "original")
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
        job.conflictRule = .replace
        job.allowsClone = false
        job.publishInterval = 0
        var changed = false
        let replaceSource = {
            changed = rename(source.path, scratch.path("saved").path) == 0 && rename(other.path, source.path) == 0
        }
        var copiedMetadata = false
        let copy = job.copyMetadata
        job.copyMetadata = { src, dst in
            if duringMetadata { replaceSource() }
            copiedMetadata = true
            return copy(src, dst)
        }
        job.onProgress = { update in
            if !duringMetadata && update.doneBytes > 0 && !changed { replaceSource() }
        }
        _ = try job.run()
        #expect(changed)
        #expect(copiedMetadata == duringMetadata)
        #expect(!job.errors.isEmpty)
        #expect(job.results.isEmpty)
        #expect(scratch.listing("out") == ["input"])
        #expect(scratch.read("out/input") == "original")
    }

    @Test func directClonesKeepExplicitAccessControlEntries() throws {
        let scratch = try Scratch()
        let source = try scratch.file("tiny", "original")
        let destination = try scratch.folder("out")
        let set = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: ["+a", "everyone allow readattr", source.path])
        set.waitUntilExit()
        try #require(set.terminationStatus == 0)
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
        _ = try job.run()
        try #require(job.errors.isEmpty)
        let listing = Process()
        listing.executableURL = URL(fileURLWithPath: "/bin/ls")
        listing.arguments = ["-le", destination.appendingPathComponent("tiny").path]
        let output = Pipe()
        listing.standardOutput = output
        try listing.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        listing.waitUntilExit()
        #expect(listing.terminationStatus == 0)
        #expect(String(decoding: data, as: UTF8.self).contains("everyone allow readattr"))
    }

    @Test func unalignedTailAndMetadataSurvivePhysicalCopy() throws {
        let scratch = try Scratch()
        let count = (9 << 20) + 71
        let source = try scratch.randomFile("input", size: count)
        let destination = try scratch.folder("out")
        let date = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o640, .modificationDate: date], ofItemAtPath: source.path)
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
        job.allowsClone = false
        var updates: [Int64] = []
        job.publishInterval = 0
        job.onProgress = { updates.append($0.doneBytes) }
        _ = try job.run()
        #expect(job.errors.isEmpty)
        #expect(updates == updates.sorted())
        #expect(updates.last == Int64(count))
        #expect(updates.contains { $0 > 0 && $0 < 1 << 20 })
        let output = destination.appendingPathComponent("input")
        #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: output.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o640)
        #expect(attributes[.modificationDate] as? Date == date)
    }

    @Test(arguments: [0, 10 << 20])
    func sourceLengthChangesNeverPublishAPartialReplacement(_ changedSize: Int) throws {
        let scratch = try Scratch()
        let source = try scratch.randomFile("input", size: 9 << 20)
        let destination = try scratch.folder("out")
        try scratch.file("out/input", "original")
        let job = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
        job.conflictRule = .replace
        job.allowsClone = false
        job.publishInterval = 0
        var changed = false
        job.onProgress = { update in
            if update.doneBytes > 0 && !changed {
                changed = truncate(source.path, off_t(changedSize)) == 0
            }
        }
        _ = try job.run()
        #expect(changed)
        #expect(!job.errors.isEmpty)
        #expect(job.results.isEmpty)
        #expect(scratch.listing("out") == ["input"])
        #expect(scratch.read("out/input") == "original")
    }

    @Test func emptyAndTinyCopiesRemainIndependentOfSource() throws {
        let scratch = try Scratch()
        let empty = try scratch.file("empty")
        let tiny = try scratch.file("tiny", "original")
        let destination = try scratch.folder("out")
        let job = FileJob(kind: .copy, sources: [empty, tiny], destinationFolder: destination)
        _ = try job.run()
        #expect(job.errors.isEmpty)
        #expect(job.results.count == 2)
        try Data("changed".utf8).write(to: tiny)
        #expect(scratch.read("out/tiny") == "original")
        #expect(scratch.read("out/empty") == "")
    }
}

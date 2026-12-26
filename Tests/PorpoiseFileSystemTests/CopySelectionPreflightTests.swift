import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

/// Exercise the packed-volume rules on temporary files without mounting a disk.
struct CopySelectionPreflightTests {
    @Test func fatChecksIndividualLogicalLengthsBeforeWriting() throws {
        let s = try Scratch()
        let root = try s.folder("source")
        let large = try s.file("source/sub/large", "")
        let other = try s.file("source/other", "more")
        let output = try s.folder("out")
        let target = output.appendingPathComponent("source")
        let handle = try FileHandle(forWritingTo: large)
        defer { try? handle.close() }
        let selection = CopyNamePreflight.Selection([root])
        try handle.truncate(atOffset: UInt64(UInt32.max))
        try selection.validatePackedCopy(root, to: target, format: .fat)
        try handle.truncate(atOffset: 1 << 32)
        #expect(throws: FileOperationError.self) { try selection.validatePackedCopy(root, to: target, format: .fat) }
        try selection.validatePackedCopy(root, to: target, format: .exFAT)
        try selection.validatePackedCopy(root, to: target, excluded: { $0 == large }, format: .fat)
        #expect(s.listing("out").isEmpty)
        #expect(try Data(contentsOf: other).count == 4)
    }

    @Test func selectedNamesAreIndexedOnceAndUnrelatedSidecarsStayUnread() throws {
        let s = try Scratch(), destination = try s.folder("out")
        let files = try (0..<64).map { try s.file("source/entry-\($0)", "data") }
        let other = try s.file("other/._unrelated", "user data")
        let selection = CopyNamePreflight.Selection(files + [other])
        var checkpoints = 0, inspections = 0
        let cancellation = DiskCancellation(checkpoint: { checkpoints += 1 })
        for source in files {
            try selection.validatePackedCopy(
                source, to: destination.appendingPathComponent(source.exactFileName), cancellation: cancellation,
                isGenerated: { _ in
                    inspections += 1
                    return false
                })
        }
        #expect(checkpoints <= 3 * files.count)
        #expect(inspections == 0)
    }

    @Test func rechecksMatchingURLsWithDifferentParentsAndLiveExclusions() throws {
        let s = try Scratch(), destination = try s.folder("out")
        let file = try s.file("source/original", "data")
        let first = try s.file("one/._É", "metadata"), second = try s.file("two/._é", "metadata")
        let selection = CopyNamePreflight.Selection([file, first, second])
        let target = destination.appendingPathComponent("é")
        func validate(skipping excluded: URL? = nil) throws {
            try selection.validatePackedCopy(
                file, to: target, excluded: { $0 == excluded },
                isGenerated: { (try? String(contentsOf: $0, encoding: .utf8)) == "metadata" })
        }
        try validate()
        try Data("user data".utf8).write(to: first)
        try validate(skipping: first)
        #expect(throws: FileOperationError.self) { try validate(skipping: second) }
        #expect(throws: FileOperationError.self) { try validate() }
    }

    @Test func cancelledBuildCannotHideALaterCounterpart() throws {
        let s = try Scratch(), destination = try s.folder("out")
        let sidecar = try s.file("source/._file", "user data"), file = try s.file("other/File", "bytes")
        let selection = CopyNamePreflight.Selection([sidecar, file])
        let target = destination.appendingPathComponent("._file")
        var count = 0
        let cancellation = DiskCancellation(checkpoint: {
            count += 1
            if count == 3 { throw CancellationError() }
        })
        #expect(throws: CancellationError.self) { try selection.validatePackedCopy(sidecar, to: target, cancellation: cancellation) }
        try selection.validatePackedCopy(sidecar, to: target, excluded: { $0 == file })
        #expect(throws: FileOperationError.self) { try selection.validatePackedCopy(sidecar, to: target) }
    }
}

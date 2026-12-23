#if DEBUG || PORPOISE_TEST_HOOKS
import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct FilesystemImageTests {
    private func header(ntfs: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4096)
        if ntfs {
            bytes.replaceSubrange(3..<11, with: "NTFS    ".utf8)
            bytes[510] = 0x55
            bytes[511] = 0xaa
        } else {
            bytes[1080] = 0x53
            bytes[1081] = 0xef
            bytes[1082] = 1
            bytes[1120] = 0x40
        }
        return bytes
    }

    @Test(arguments: [true, false])
    func originalIsNeverPassedToTheEngine(ntfs: Bool) throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("Original image ü")
        let data = Data(header(ntfs: ntfs))
        try data.write(to: url)
        let session = try FilesystemImage.prepare(source: url, destination: scratch.url)
        #expect(session.format == (ntfs ? .ntfs : .ext4))
        #expect(session.arguments.first == session.copy.path)
        #expect(!session.arguments.contains(url.path))
        #expect(try Data(contentsOf: session.copy) == data)
        try Data([1]).write(to: session.copy)
        #expect(try Data(contentsOf: url) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: session.mountPoint.path).isEmpty)
    }

    @Test func rejectsInvalidAndUncleanImages() throws {
        for index in [1080, 1082, 1120, 1256] {
            var bytes = header(ntfs: false)
            bytes[index] ^= 4
            #expect(throws: FilesystemImage.Failure.self) { try FilesystemImage.Format.identify(bytes) }
        }
        #expect(throws: FilesystemImage.Failure.self) { try FilesystemImage.Format.identify([]) }
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("source")
        try Data(header(ntfs: true)).write(to: url)
        let link = scratch.url.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: (any Error).self) { try FilesystemImage.prepare(source: link, destination: scratch.url) }
    }
}
#endif

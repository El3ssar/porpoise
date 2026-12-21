import Foundation
import PorpoiseCore
import PorpoiseServices
import PorpoiseTestSupport
import Testing

struct ChecksumExportTests {
    @Test func redirectedParentCannotReplaceInput() throws {
        let scratch = try Scratch()
        let file = try scratch.file("nested/CHECKSUMS", "keep")
        let alias = scratch.path("alias")
        try scratch.symlink("alias", to: scratch.url.path)
        let entry = ChecksumEntry(path: "CHECKSUMS", algorithm: .sha256, digest: try FileChecksums.digest(file))
        var checks = 0
        let token = DiskCancellation(checkpoint: {
            checks += 1
            if checks == 4 {
                try FileManager.default.removeItem(at: alias)
                try scratch.symlink("alias", to: scratch.path("nested").path)
            }
        })
        #expect(throws: FileChecksumError.self) {
            try FileChecksums.exportManifest([(file, entry)], to: alias.appendingPathComponent("CHECKSUMS"), cancellation: token)
        }
        #expect(checks == 4)
        #expect(scratch.read("nested/CHECKSUMS") == "keep")
        #expect(!FileManager.default.fileExists(atPath: scratch.path("CHECKSUMS").path))
    }

    @Test func cancelledOrAliasedExportsPreserveInputs() throws {
        let scratch = try Scratch()
        let input = try scratch.file("nested/source", "data")
        let alias = scratch.path("same")
        try FileManager.default.linkItem(at: input, to: alias)
        let destination = try scratch.file("manifest", "original")
        let entry = ChecksumEntry(path: "source", algorithm: .sha256, digest: try FileChecksums.digest(input))
        let token = DiskCancellation()
        for target in [input, alias] {
            #expect(throws: ChecksumManifest.Invalid.self) {
                try FileChecksums.exportManifest([(input, entry)], to: target, cancellation: token)
            }
        }
        token.cancel()
        #expect(throws: CancellationError.self) {
            try FileChecksums.exportManifest([(input, entry)], to: destination, cancellation: token)
        }
        #expect(scratch.read("manifest") == "original")
        #expect(scratch.read("nested/source") == "data")
        try FileChecksums.exportManifest([(input, entry)], to: destination, cancellation: DiskCancellation())
        #expect(try FileChecksums.loadManifest(destination).first?.path == "nested/source")
    }
}

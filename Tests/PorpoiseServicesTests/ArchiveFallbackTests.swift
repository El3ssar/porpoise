import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct ArchiveFallbackTests {
    @Test func fallbackCancelsBeforePublicationAndReusesVerifiedCopy() async throws {
        let scratch = try Scratch()
        let url = scratch.path("example.zip")
        let bytes = Data(
            base64Encoded:
                "UEsDBBQAAAAAALNilV2GphA2BQAAAAUAAAAJAAAAaGVsbG8udHh0aGVsbG9QSwECFAMUAAAAAACzYpVdhqYQNgUAAAAFAAAACQAAAAAAAAAAAAAAgAEAAAAAaGVsbG8udHh0UEsFBgAAAAABAAEANwAAACwAAAAAAA=="
        )!
        try bytes.write(to: url)
        let item = FileItem(url: url, name: "example.zip", isDirectory: false)
        let cache = scratch.path("cache")
        func open(_ token: DiskCancellation) async throws -> URL {
            try await withCheckedThrowingContinuation { continuation in
                ArchiveBrowser.extractedFolder(for: item, in: cache, cancellation: token) {
                    continuation.resume(with: $0)
                }
            }
        }
        var visits = 0
        let interrupted = DiskCancellation(checkpoint: {
            visits += 1
            if visits == 2 { throw CancellationError() }
        })
        await #expect(throws: CancellationError.self) { try await open(interrupted) }
        #expect(
            !(try FileManager.default.subpathsOfDirectory(atPath: cache.path)).contains {
                $0.contains(".partial-") || $0.hasSuffix("hello.txt")
            })
        let first = try await open(DiskCancellation())
        #expect(try String(contentsOf: first.appendingPathComponent("hello.txt"), encoding: .utf8) == "hello")
        let hit = try await open(DiskCancellation())
        #expect(first == hit)
        let edit = first.appendingPathComponent("personal.txt")
        try "keep".write(to: edit, atomically: true, encoding: .utf8)
        try bytes.write(to: url, options: .atomic)
        let changed = try await open(DiskCancellation())
        #expect(changed != first)
        #expect(try String(contentsOf: edit, encoding: .utf8) == "keep")
        let token = DiskCancellation()
        token.cancel()
        await #expect(throws: CancellationError.self) { try await open(token) }
    }
}

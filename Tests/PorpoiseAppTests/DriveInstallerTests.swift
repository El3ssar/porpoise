import CryptoKit
import Foundation
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@MainActor
struct DriveInstallerTests {
    private func signedPackage(in scratch: Scratch) throws -> (URL, String) {
        let key = Curve25519.Signing.PrivateKey()
        let package = try scratch.file("bundled.pkg", "fixture")
        let signature = try key.signature(for: Data("fixture".utf8))
        try scratch.file("bundled.pkg.sig", signature.base64EncodedString() + "\n")
        return (package, key.publicKey.rawRepresentation.base64EncodedString())
    }

    @Test func onlyOneOfferUntilHandoffAndRetryAfterFailure() async throws {
        let scratch = try Scratch()
        let (package, key) = try signedPackage(in: scratch)
        let temporary = try scratch.folder("stage")
        let installer = DriveInstaller()
        var failures = 0
        var opened = [URL]()
        func start(accept: Bool) -> Task<Void, Never>? {
            installer.start(
                package: package, publicKey: key, temporaryDirectory: temporary,
                confirm: { accept },
                open: { copy in
                    MainActor.preconditionIsolated()
                    opened.append(copy)
                    if opened.count == 1 { throw CocoaError(.fileReadNoPermission) }
                },
                failed: { error in
                    MainActor.preconditionIsolated()
                    #expect((error as? CocoaError)?.code == .fileReadNoPermission)
                    failures += 1
                })
        }
        let declined = start(accept: false)
        #expect(declined == nil)
        let first = try #require(start(accept: true))
        let duplicate = start(accept: true)
        #expect(duplicate == nil)
        await first.value
        #expect(failures == 1 && opened.count == 1)
        #expect(scratch.listing("stage").isEmpty)

        let retry = try #require(start(accept: true))
        await retry.value
        #expect(failures == 1 && opened.count == 2)
        let copy = try #require(opened.last)
        #expect(copy.lastPathComponent == "Porpoise.pkg")
        #expect(try Data(contentsOf: copy) == Data("fixture".utf8))
        let folder = copy.deletingLastPathComponent()
        #expect(folder.deletingLastPathComponent().path == temporary.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
    }

    @Test(arguments: [true, false]) func failedHandoffPreservesReplacements(replaceFolder: Bool) async throws {
        let scratch = try Scratch()
        let (package, key) = try signedPackage(in: scratch)
        let temporary = try scratch.folder("stage")
        var staged: URL?
        var failed = false
        let attempt = DriveInstaller().start(
            package: package, publicKey: key, temporaryDirectory: temporary,
            confirm: { true },
            open: { copy in
                staged = copy
                let folder = copy.deletingLastPathComponent()
                if replaceFolder {
                    try FileManager.default.moveItem(at: folder, to: scratch.path("original"))
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                } else {
                    try FileManager.default.removeItem(at: copy)
                }
                try Data("replacement".utf8).write(to: copy)
                try Data("keep".utf8).write(to: folder.appendingPathComponent("sentinel"))
                throw CancellationError()
            },
            failed: { error in failed = error is CancellationError })
        await attempt?.value
        #expect(failed)
        let copy = try #require(staged)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "replacement")
        let sentinel = copy.deletingLastPathComponent().appendingPathComponent("sentinel")
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == "keep")
    }

    @Test func rejectsMissingKeyAndModifiedBytesBeforeStaging() async throws {
        let scratch = try Scratch()
        let (package, key) = try signedPackage(in: scratch)
        let temporary = try scratch.folder("stage")
        let installer = DriveInstaller()
        var failures = 0
        for publicKey in [nil, key] {
            if publicKey != nil { try scratch.file("bundled.pkg", "changed") }
            let attempt = installer.start(
                package: package, publicKey: publicKey, temporaryDirectory: temporary,
                confirm: { true },
                open: { _ in Issue.record("Opened an unverified installer") },
                failed: { error in
                    #expect((error as? CocoaError)?.code == .fileReadCorruptFile)
                    failures += 1
                })
            await attempt?.value
            #expect(scratch.listing("stage").isEmpty)
        }
        #expect(failures == 2)
        #expect(scratch.read("bundled.pkg") == "changed")
    }
}

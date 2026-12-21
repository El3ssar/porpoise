#if M10_ISOLATED && PORPOISE_TEST_HOOKS
import Darwin
import Foundation
import Testing
@testable import PorpoiseServices

/// The only storage capability is creating one directory. Observe entry even
/// when validation fails or the caller catches the injected error.
private final class ScratchStorage: @unchecked Sendable {
    enum Failure: Error, Equatable { case denied }
    private let lock = NSLock()
    private var calls = [URL]()
    var attempts: [URL] { lock.withLock { calls } }

    func create(_ url: URL, permit: Bool) throws {
        lock.withLock { calls.append(url) }
        guard permit else { throw Failure.denied }
        let raw = try #require(TestEnvironment.testIndexDirectory.value())
        try #require(raw.hasPrefix("/"))
        let parent = URL(fileURLWithPath: raw, isDirectory: true)
        try #require(url.isFileURL && url.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

/// A separate process for each environment. Never change global settings in a running job.
@Suite struct ConnectedScratchTests {
    @Test func isolatedTransferRoot() throws {
        let environment = ProcessInfo.processInfo.environment
        let mode = try #require(environment["M10_SCRATCH_MODE"])
        let path = TestEnvironment.testIndexDirectory.value()
        for invalid in [nil, "", ".", "relative-index", "file:///absolute", "~/index"] as [String?] {
            #expect(throws: RemoteTransferJob.ScratchError.invalidRoot) {
                try RemoteTransferJob.validatedScratchRoot(invalid)
            }
        }
        let sample = "/synthetic/uncreated index"
        #expect(try RemoteTransferJob.validatedScratchRoot(sample) == sample)
        let storage = ScratchStorage()
        func create(permit: Bool = false) throws -> URL {
            try RemoteTransferJob.$scratchStorage.withValue({ try storage.create($0, permit: permit) }) {
                try RemoteTransferJob.temporaryFolder()
            }
        }
        switch mode {
        case "absolute", "create":
            let raw = try #require(path)
            try #require(raw.hasPrefix("/"))
            let root = URL(fileURLWithPath: raw, isDirectory: true)
            let manager = FileManager.default
            #expect(throws: ScratchStorage.Failure.denied) { try create() }
            let denied = storage.attempts
            try #require(denied.count == 1)
            try #require(denied[0].isFileURL && denied[0].deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path)
            if mode == "create" {
                var info = stat()
                let result = lstat(raw, &info)
                let reason = errno
                try #require(result == -1 && reason == ENOENT)
            } else {
                try #require(try manager.contentsOfDirectory(atPath: raw).isEmpty)
            }
            let first = try create(permit: true)
            let created = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            try #require(created.isDirectory == true && created.isSymbolicLink == false)
            try #require(try manager.contentsOfDirectory(atPath: raw) == [first.lastPathComponent])
            let second = try create(permit: true)
            #expect(storage.attempts == denied + [first, second])
            #expect(first != second)
            try #require(first.resolvingSymlinksInPath().path != second.resolvingSymlinksInPath().path)
            let names = try manager.contentsOfDirectory(atPath: raw)
            #expect(names.count == 2 && Set(names) == Set([first.lastPathComponent, second.lastPathComponent]))
            for url in [first, second] {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                #expect(values.isDirectory == true && values.isSymbolicLink == false)
                #expect(url.resolvingSymlinksInPath().deletingLastPathComponent().path == root.resolvingSymlinksInPath().path)
                #expect(try manager.contentsOfDirectory(atPath: url.path).isEmpty)
            }
        case "missing", "relative":
            #expect(path == (mode == "missing" ? nil : "relative-index"))
            #expect(throws: RemoteTransferJob.ScratchError.invalidRoot) {
                try create()
            }
            #expect(storage.attempts.isEmpty)
        default:
            Issue.record("Unexpected scratch test mode")
        }
    }
}
#endif

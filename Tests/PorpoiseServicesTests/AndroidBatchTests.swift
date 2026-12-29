import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct AndroidBatchTests {
    private let root = URL(string: "adb://batch-test/sdcard/")!

    @Test func siblingRepliesMustBeCompleteAndRemainSeparate() throws {
        let folders = ["one", "two"].map { root.appendingPathComponent($0, isDirectory: true) }
        let line = "-rw-rw---- 1 owner group 4 2025-02-03 08:01 sample.txt\n"
        var reply = line + "\0"
        let phone = ADBProvider(serial: "batch-test") { _ in (0, Data(reply.utf8), "") }
        #expect(throws: RemoteError.self) { try phone.listSiblings(folders) }
        reply += "total 0\n\0"
        let listings = try phone.listSiblings(folders)
        #expect(listings[0].first?.url == folders[0].appendingPathComponent("sample.txt"))
        #expect(listings[1].isEmpty)
    }

    @Test func incompletePublicationIsNeverReportedAsSuccess() throws {
        var reply = "1."
        let phone = ADBProvider(serial: "batch-test") { _ in (0, Data(reply.utf8), "") }
        let files = ["a", "b"].map { FileItem(url: root.appendingPathComponent($0), name: $0, isDirectory: false) }
        let stage = root.appendingPathComponent("stage")
        #expect(try phone.publishFiles(files, from: stage) == 1)
        for bad in ["", "11", "111.", "1error."] {
            reply = bad
            #expect(throws: RemoteError.self) { try phone.publishFiles(files, from: stage) }
        }
    }

    @Test func batchDownloadPreservesLateArrivalAndResumesWithRemainingFiles() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("destination")
        let names = ["a", "b", "c"]
        let files = names.map { root.appendingPathComponent($0) }
        let late = folder.appendingPathComponent("b")
        var pulls = 0
        let phone = ADBProvider(serial: "batch-test") { args in
            if args[2] == "pull" {
                pulls += 1
                let stage = URL(fileURLWithPath: args.last!)
                for path in args.dropFirst(3).dropLast() {
                    let name = (path as NSString).lastPathComponent
                    try Data(name.utf8).write(to: stage.appendingPathComponent(name))
                }
                if pulls == 1 { try Data("existing".utf8).write(to: late) }
                return (0, Data(), "")
            }
            let listing = names.map { "-rw-rw---- 1 owner group 1 2025-02-03 08:01 " + $0 }.joined(separator: "\n")
            return (0, Data(listing.utf8), "")
        }
        RemoteFS.use(phone, for: root)
        defer { RemoteFS.use(nil, for: root) }
        let job = RemoteTransferJob(kind: .copy, sources: files, destination: folder, control: JobControl(), rule: .skip, options: .init())
        job.run()
        #expect(job.errors.isEmpty)
        #expect(pulls == 2)
        #expect(job.progress.doneFiles == 3)
        #expect(job.progress.doneBytes == 3)
        #expect(try String(contentsOf: late, encoding: .utf8) == "existing")
        #expect(try String(contentsOf: folder.appendingPathComponent("c"), encoding: .utf8) == "c")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == names)
    }
}

extension AndroidBatchTests {
    enum Outcome: CaseIterable { case success, cancel, lostReply, unsupported }

    @Test(arguments: Outcome.allCases)
    func uploadOutcome(_ outcome: Outcome) throws {
        let scratch = try Scratch()
        let files = try ["one", "two", "three"].map { try scratch.file($0, "data") }
        let serial = UUID().uuidString
        let folder = try #require(URL(string: "adb://\(serial)/sdcard/"))
        let control = JobControl()
        var batches = 0, singles = 0, commits = 0
        let phone = ADBProvider(serial: serial) { args in
            if args[2] == "push" {
                if args.count == 5 {
                    singles += 1
                } else {
                    batches += 1
                    if outcome == .cancel { control.cancel() }
                    if outcome == .unsupported { return (1, Data(), "No multi-file support") }
                }
            } else if let command = args.last {
                if command.hasPrefix("break_batch") {
                    commits += 1
                    return (0, Data((outcome == .lostReply ? "1" : "111.").utf8), "")
                }
                if command.contains("printf yes") { return (0, Data("no".utf8), "") }
            }
            return (0, Data(), "")
        }
        RemoteFS.use(phone, for: folder)
        defer { RemoteFS.use(nil, for: folder) }
        let job = RemoteTransferJob(kind: .copy, sources: files, destination: folder, control: control, rule: .ask, options: .init())
        job.run()
        #expect(batches == 1)
        #expect(singles == (outcome == .unsupported ? 3 : 0))
        #expect(commits == (outcome == .success || outcome == .lostReply ? 1 : 0))
        #expect(job.publicationUncertain == (outcome == .lostReply))
        switch outcome {
        case .cancel, .lostReply:
            #expect(job.results.isEmpty && job.completed.isEmpty)
        case .success, .unsupported:
            #expect(job.errors.isEmpty && job.results.count == 3)
            #expect(job.progress.doneItems == 3 && job.progress.doneBytes == 12)
            if outcome == .success { #expect(job.progress.sessionTransferredBytes == 12) }
        }
    }
}

extension AndroidBatchTests {
    @Test func compressionRequiresNegotiatedSupport() {
        var features = ""
        let phone = ADBProvider(serial: "compression-test") { args in
            #expect(args.last == "features")
            return (0, Data(features.utf8), "")
        }
        #expect(phone.pullOptions().isEmpty)
        features = "sendrecv_v2_zstd"
        #expect(phone.pullOptions().isEmpty)
        features = "sendrecv_v2,sendrecv_v2_lz4"
        #expect(phone.pullOptions() == ["-z", "lz4"])
        features += "\nsendrecv_v2_zstd\n"
        #expect(phone.pullOptions() == ["-z", "zstd"])
    }

    @Test func shortDownloadCannotReachDestination() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("out")
        let serial = UUID().uuidString
        let source = try #require(URL(string: "adb://\(serial)/sdcard/data.csv"))
        var compressed = false
        let phone = ADBProvider(serial: serial) { args in
            switch args[2] {
            case "features": return (0, Data("sendrecv_v2\nsendrecv_v2_zstd".utf8), "")
            case "pull":
                compressed = Array(args[3...4]) == ["-z", "zstd"]
                let stage = URL(fileURLWithPath: args.last!)
                try Data("short".utf8).write(to: stage.appendingPathComponent("data.csv"))
                return (0, Data(), "")
            default: return (0, Data("-rw-rw---- 1 owner group 16777216 2025-02-03 08:01 data.csv\n".utf8), "")
            }
        }
        RemoteFS.use(phone, for: source)
        defer { RemoteFS.use(nil, for: source) }
        let job = RemoteTransferJob(kind: .copy, sources: [source], destination: folder, control: JobControl(), rule: .ask, options: .init())
        job.run()
        #expect(compressed && !job.errors.isEmpty && job.results.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func pairUsesIndependentStreamsWithSharedCancellation() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("out")
        let serial = UUID().uuidString
        let location = try #require(URL(string: "adb://\(serial)/sdcard/"))
        let sources = ["first.mp4", "second.mp4"].map { location.appendingPathComponent($0) }
        let control = JobControl()
        let lock = NSLock()
        var pulls: [String] = []
        let phone = ADBProvider(serial: serial) { args in
            if args[2] == "pull" {
                #expect(Shell.currentTransferControl != nil)
                #expect(args.count == 5)
                lock.withLock { pulls.append(args[3]) }
                control.cancel()
                return (1, Data(), "stopped")
            }
            let listing = sources.map { "-rw-rw---- 1 owner group 16777216 2025-02-03 08:01 " + $0.lastPathComponent }.joined(separator: "\n")
            return (0, Data(listing.utf8), "")
        }
        RemoteFS.use(phone, for: location)
        defer { RemoteFS.use(nil, for: location) }
        let job = RemoteTransferJob(kind: .copy, sources: sources, destination: folder, control: control, rule: .ask, options: .init())
        job.run()
        #expect(pulls.sorted() == sources.map(\.path))
        #expect(job.completed.isEmpty && job.results.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}

import CryptoKit
import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

/// PORPOISE_PRODUCTION_COPY_BENCHMARK=1 swift test -c release --filter ProductionCopyBenchmarkTests
/// Matches the local CopyBenchmark fixtures. Includes controller dispatch through completion,
/// journal and history drain, without AppKit drawing or the optional post-copy verification job.
@MainActor
@Suite(.serialized, .isolatedSettings, .enabled(if: ProcessInfo.processInfo.environment["PORPOISE_PRODUCTION_COPY_BENCHMARK"] == "1"))
struct ProductionCopyBenchmarkTests {
    nonisolated private static let marker = "com.porpoise.copy-benchmark"

    private struct Entry: Equatable {
        let digest: SHA256.Digest
        let mode: mode_t
        let modified: Int
        let tag: [UInt8]

        init(_ file: URL) throws {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
            mode = info.st_mode
            modified = info.st_mtimespec.tv_sec
            digest = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
            var bytes = [UInt8](repeating: 0, count: 32)
            let count = getxattr(file.path, marker, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
            guard count >= 0 || errno == ENOATTR else { throw CocoaError(.fileReadUnknown) }
            tag = Array(bytes.prefix(max(0, count)))
        }
    }

    private func populate(_ directory: URL, count: Int, bytes: Int) throws -> [URL] {
        try (0..<count).map { index in
            let file = directory.appendingPathComponent("item-\(index).bin")
            var data = Data(repeating: UInt8(index % 251 + 1), count: bytes)
            withUnsafeBytes(of: UInt64(index).littleEndian) { data.replaceSubrange(0..<8, with: $0) }
            try data.write(to: file)
            if index.isMultiple(of: 20) {
                let tag = Array("tag-\(index)".utf8)
                guard setxattr(file.path, Self.marker, tag, tag.count, 0, XATTR_NOFOLLOW) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
            try FileManager.default.setAttributes(
                [
                    .posixPermissions: index.isMultiple(of: 3) ? 0o600 : 0o644,
                    .modificationDate: Date(timeIntervalSince1970: 1_600_000_000 + Double(index)),
                ], ofItemAtPath: file.path)
            return file
        }
    }

    private func snapshot(_ directory: URL) throws -> [String: Entry] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Entry($0)) })
    }

    @Test func productionCopy() async throws {
        let scratch = try Scratch("production-copy")
        let small = try scratch.folder("folder/small"), large = try scratch.folder("large")
        let selection = try populate(small, count: 1000, bytes: 4096)
        let single = try populate(large, count: 1, bytes: 128 << 20)
        let workloads = [("folder-1000", [small], small), ("selection-1000", selection, small), ("128MiB", single, large)]
        for (name, sources, directory) in workloads {
            let expected = try snapshot(directory)
            var times = [Double]()
            for trial in 1...3 {
                let output = try scratch.folder("\(name)-\(trial)")
                let ui = ScriptedUI(), controller = makeController(ui)
                let journals = scratch.path("jobs")
                controller.journals = JournalStore(folder: journals)
                controller.transferStages = TransferStageJournal(folder: scratch.path("stages"))
                controller.history = OperationHistory(file: scratch.path("history.jsonl"))
                controller.volumeRoots = { [] }
                let events = Locked((first: UInt64.max, last: UInt64.zero, elapsed: UInt64.zero, count: 0, persisted: false))
                ui.onJobStarted = { job in
                    let forward = job.onEvent
                    job.onEvent = { event in
                        let before = DispatchTime.now().uptimeNanoseconds
                        forward(event)
                        let after = DispatchTime.now().uptimeNanoseconds
                        events.change {
                            if $0.count == 0, let files = try? FileManager.default.contentsOfDirectory(atPath: journals.path) {
                                $0.persisted = files.contains { $0.hasSuffix(".json") } && files.contains { $0.hasSuffix(".events.jsonl") }
                            }
                            $0.first = min($0.first, before)
                            $0.last = max($0.last, after)
                            $0.elapsed += after - before
                            $0.count += 1
                        }
                    }
                }
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try await controller.perform(.copy, sources, to: output)
                controller.journals.flush()
                controller.history.flush()
                let end = DispatchTime.now().uptimeNanoseconds
                let activity = try #require(controller.activities.last)
                try #require(activity.isJournaled && activity.state == .completed && activity.errors.isEmpty)
                try #require(result.count == sources.count && activity.transferNotices.count == sources.count)
                try #require(controller.journals.all().isEmpty && ui.errors.isEmpty && ui.conflicts.isEmpty)
                let stats = events.value
                try #require(stats.persisted && stats.count >= sources.count && stats.first >= start && stats.last <= end)
                let copied = directory == small && sources.count == 1 ? output.appendingPathComponent("small") : output
                if copied != output { try #require(scratch.listing(output.lastPathComponent) == ["small"]) }
                try #require(try snapshot(copied) == expected)
                try #require(try snapshot(directory) == expected)
                let ms = Double(end - start) / 1e6
                times.append(ms)
                print(
                    "PRODUCTION_COPY \(name) trial=\(trial) ms=\(ms) beforeFirstEventMs=\(Double(stats.first - start) / 1e6) "
                        + "eventCallbacksMs=\(Double(stats.elapsed) / 1e6) afterLastEventMs=\(Double(end - stats.last) / 1e6) events=\(stats.count)")
            }
            print("PRODUCTION_COPY \(name) medianMs=\(times.sorted()[1])")
        }
    }
}

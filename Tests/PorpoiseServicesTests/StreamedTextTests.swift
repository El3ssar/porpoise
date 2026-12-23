import Darwin
import Foundation
import PorpoiseTestSupport
import Synchronization
import Testing

@testable import PorpoiseServices

struct StreamedTextTests {
    private func footprint() -> UInt64? {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        return status == 0 && info.ri_phys_footprint > 0 ? info.ri_phys_footprint : nil
    }

    @Test(arguments: [false, true])
    func generatedLogPastSigned32BitOffset(regex: Bool) throws {
        let line = String(repeating: "a", count: 8191) + "\n"
        let block = Array(String(repeating: line, count: 32).utf8)
        let unicodeLine = Array("INFO 200 café.\n".utf8)
        let end = Array("\nbefore QUÁRTZ after\n".utf8)
        let boundary = Int64(Int32.max) + 1
        let marker = boundary - 10
        let size = marker + Int64(end.count)
        let query = regex ? "^before qu[á]rtz after$" : "quartz"
        var delivered: Int64 = 0
        var blocks = 0, samples = 0
        var high: UInt64 = 0
        var lastOffset: Int64 = 0
        let initial = try #require(footprint())
        let result = StreamingText.scan(size: size, query: query, regex: regex, cancelled: { false }) { offset, buffer in
            if let current = footprint() {
                samples += 1
                high = max(high, current)
            }
            blocks += 1
            guard offset == delivered, buffer.count <= block.count else { return -1 }
            lastOffset = offset
            let count: Int
            if offset < marker {
                count = min(buffer.count, Int(marker - offset))
                buffer.copyBytes(from: block.prefix(count))
                // Periodically exercise Unicode search throughout the generated log.
                if offset.isMultiple(of: 64 * 1024 * 1024), count >= unicodeLine.count {
                    buffer.copyBytes(from: unicodeLine)
                }
            } else {
                // The match spans 2 GiB. Split the accented scalar there too.
                let start = Int(offset - marker)
                count = start == 0 ? 11 : buffer.count
                buffer.copyBytes(from: end.dropFirst(start).prefix(count))
            }
            delivered += Int64(count)
            return count
        }
        let final = try #require(footprint())
        #expect(samples == blocks && samples > 1)
        #expect(max(initial, high, final) - initial <= 128 * 1024 * 1024)
        #expect(delivered == size && lastOffset > Int64(Int32.max))
        #expect(result.snippet?.contains("before QUÁRTZ after") == true && result.skipReason == nil)
    }

    @Test func physicalLogAndLongLine() throws {
        let scratch = try Scratch()
        let url = try scratch.file("events.log")
        let writer = try FileHandle(forWritingTo: url)
        let line = String(repeating: "a", count: 1023) + "\n"
        let block = Data(String(repeating: line, count: 256).utf8)
        for _ in 0..<63 { try writer.write(contentsOf: block) }
        try writer.write(contentsOf: block.dropLast(2))
        try writer.write(contentsOf: Data("📌CAFÉ after\n".utf8))
        try writer.close()
        let result = ContentScanner.scan(url, query: "📌cafe", regex: false, cancelled: { false })
        let snippet = try #require(result.snippet, "Unexpected skip: \(result.skipReason ?? "none")")
        #expect(snippet.utf8.count <= 4096 && snippet.contains("📌CAFÉ after") && !snippet.contains("�"))
        #expect(result.skipReason == nil)
        let pattern = ContentScanner.scan(url, query: "📌caf[é] after$", regex: true, cancelled: { false })
        #expect(pattern.snippet?.hasSuffix("📌CAFÉ after") == true && pattern.skipReason == nil)

        let long = try scratch.file("long", String(repeating: "x", count: 2 * 1024 * 1024) + " after")
        let literal = ContentScanner.scan(long, query: "after", regex: false, cancelled: { false })
        #expect(literal.snippet?.hasSuffix(" after") == true && (literal.snippet?.utf8.count ?? 0) <= 4096)
        let limited = ContentScanner.scan(long, query: "after$", regex: true, cancelled: { false })
        #expect(limited.snippet == nil && limited.skipReason?.isEmpty == false)
    }

    @Test func byteSplitsAndLineBoundaries() {
        let bytes = Array("first\r\n📌Cafe\u{301} 405\nlast".utf8)
        func scan(_ query: String, regex: Bool) -> ContentScanResult {
            StreamingText.scan(size: Int64(bytes.count), query: query, regex: regex, cancelled: { false }) { offset, buffer in
                buffer[0] = bytes[Int(offset)]
                return 1
            }
        }
        #expect(scan("📌CAFÉ 405", regex: false).snippet?.contains("📌Cafe\u{301} 405") == true)
        #expect(scan("^📌Cafe\u{301} [0-9]{3}$", regex: true).snippet == "📌Cafe\u{301} 405")
        #expect(scan("^last$", regex: true).snippet == "last")
        let miss = scan("(?s)first.*last", regex: true)
        #expect(miss.snippet == nil && miss.skipReason == nil)
    }

    @Test func textKindsAndUnsafeInputs() throws {
        let scratch = try Scratch()
        func scan(_ url: URL, _ query: String = "needle", regex: Bool = false) -> ContentScanResult {
            ContentScanner.scan(url, query: query, regex: regex, cancelled: { false })
        }
        for name in ["main.swift", ".config", "settings.json", "README"] {
            let url = try scratch.file(name, "let value = \"NÉEDLE\"")
            let result = scan(url)
            #expect(result.snippet == "let value = \"NÉEDLE\"", "Unexpected skip: \(result.skipReason ?? "none")")
        }
        let url = try scratch.file("needle.txt", "foo 42")
        let miss = scan(url)
        #expect(miss.snippet == nil && miss.skipReason == nil)
        let pipe = scratch.path("fifo")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        let link = try scratch.symlink("shortcut", to: url.path)
        let parent = try scratch.symlink("parent", to: scratch.url.path)
        let placeholder = try scratch.file(".remote.icloud", "needle")
        for unsafe in [scratch.url, pipe, link, placeholder, parent.appendingPathComponent("README"), scratch.path("missing")] {
            let result = scan(unsafe)
            #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
        }
        for pattern in ["[", "(", String(repeating: "a", count: 513)] {
            let result = scan(url, pattern, regex: true)
            #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
        }
        for suffix: [UInt8] in [[0], [0xff], [0xf0, 0x9f], [0xc0, 0x80], [0xed, 0xa0, 0x80]] {
            var data = Data("needle".utf8)
            data.append(contentsOf: suffix)
            try data.write(to: url)
            let result = scan(url)
            #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
        }
    }

    @Test func temporaryPathSpellingsPreserveSymlinkChecks() throws {
        let scratch = try Scratch()
        let file = try scratch.file("body", "needle")
        let link = try scratch.symlink("alias", to: scratch.url.path)
        for (url, safe) in [(file, true), (link.appendingPathComponent("body"), false)] {
            let path = url.path
            let short = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
            let paths = short.hasPrefix("/var/") || short.hasPrefix("/tmp/") ? [short, "/private" + short] : [path]
            for spelling in paths {
                let candidate = URL(fileURLWithPath: spelling, isDirectory: false)
                let result = ContentScanner.scan(candidate, query: "needle", regex: false, cancelled: { false })
                if safe {
                    #expect(result.snippet == "needle" && result.skipReason == nil)
                } else {
                    #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
                }
            }
        }
    }

    @Test func safeNestedPatterns() throws {
        let scratch = try Scratch()
        for (index, pair) in [
            (#"(\d{1,3}\.){3}\d{1,3}"#, "127.0.0.1"),
            (#"(\d{3})+"#, "123456"),
            (#"(\w+\s)+"#, "one two "),
            (#"\(a+\)+"#, "(aaa))"),
        ].enumerated() {
            let url = try scratch.file("pattern-\(index)", pair.1)
            let result = ContentScanner.scan(url, query: pair.0, regex: true, cancelled: { false })
            #expect(result.snippet == pair.1 && result.skipReason == nil)
        }
    }

    @Test func blankLineIncludesSurroundingText() {
        for (query, text) in [("^$", "before\r\n\r\nafter"), ("x*", "\nafter"), ("^$", "before\n\n")] {
            let bytes = Array(text.utf8)
            let result = StreamingText.scan(size: Int64(bytes.count), query: query, regex: true, cancelled: { false }) {
                offset, buffer in
                buffer[0] = bytes[Int(offset)]
                return 1
            }
            #expect(result.snippet == text && result.skipReason == nil)
        }
    }

    @Test func invalidDataAfterEarlyHit() throws {
        let scratch = try Scratch()
        let url = try scratch.file("binary")
        for byte: UInt8 in [0, 0xff] {
            var data = Data("needle\n".utf8)
            data.append(Data(repeating: 97, count: 512 * 1024))
            data.append(byte)
            try data.write(to: url)
            for regex in [false, true] {
                let result = ContentScanner.scan(url, query: "needle", regex: regex, cancelled: { false })
                #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
            }
        }
    }

    @Test(arguments: [32 * 1024, 1024 * 1024])
    func unanchoredPatternsOnLongLines(length: Int) throws {
        let scratch = try Scratch()
        let suffix = " QUARTZ"
        let line = String(repeating: "x", count: length - suffix.utf8.count) + suffix
        let url = try scratch.file("record.log", line)
        let bytes = Array(line.utf8)
        // Make every filler byte a candidate, even with ICU's first-set optimization.
        for query in ["[x ]quartz", "[x ]needle", ".*needle"] {
            let injected = StreamingText.scan(size: Int64(length), query: query, regex: true, cancelled: { false }) {
                offset, buffer in
                let chunk = bytes[Int(offset)...].prefix(min(8192, buffer.count))
                buffer.copyBytes(from: chunk)
                return chunk.count
            }
            let file = ContentScanner.scan(url, query: query, regex: true, cancelled: { false })
            for result in [injected, file] {
                #expect(result.skipReason == nil)
                if query == "[x ]quartz" {
                    let snippet = try #require(result.snippet)
                    #expect(snippet.hasSuffix(suffix) && snippet.utf8.count <= 4096)
                } else {
                    #expect(result.snippet == nil)
                }
            }
        }
    }

    @Test func ordinaryPatternAfterLongMiss() throws {
        let scratch = try Scratch()
        let url = try scratch.file("lines.log", String(repeating: "x", count: 32768) + "\nprior\u{2028}xx needle")
        let result = ContentScanner.scan(url, query: ".*needle", regex: true, cancelled: { false })
        #expect(result.snippet == "prior\u{2028}xx needle" && result.skipReason == nil)
    }

    @Test func expandedLiteralOverlap() throws {
        let prefix = "start" + String(repeating: "e\u{301}", count: 1800)
        let query = "start" + String(repeating: "e", count: 1800) + "end"
        let bytes = Array((prefix + "end").utf8)
        let result = StreamingText.scan(size: Int64(bytes.count), query: query, regex: false, cancelled: { false }) {
            offset, buffer in
            let count = offset == 0 ? prefix.utf8.count : buffer.count
            buffer.copyBytes(from: bytes[Int(offset)...].prefix(count))
            return count
        }
        let snippet = try #require(result.snippet)
        #expect(snippet.hasPrefix("start") && snippet.utf8.count <= 4096 && result.skipReason == nil)
    }

    @Test func ambiguousAlternationStopsAtWorkBudget() {
        let bytes = Array(repeating: UInt8(97), count: 32)
        let result = StreamingText.scan(size: Int64(bytes.count), query: "(a|aa)+b$", regex: true, cancelled: { false }) {
            _, buffer in
            buffer.copyBytes(from: bytes)
            return bytes.count
        }
        #expect(result.snippet == nil && result.skipReason?.contains("budget") == true)
    }

    @Test func cancellationStopsBetweenChunks() {
        var reads = 0
        let result = StreamingText.scan(size: 16 * 1024 * 1024, query: "needle", regex: false, cancelled: { reads > 0 }) {
            _, buffer in
            reads += 1
            buffer.initializeMemory(as: UInt8.self, repeating: 97)
            return buffer.count
        }
        #expect(reads == 1 && result.snippet == nil && result.skipReason == nil)
    }

    @Test func cancelledPatternAndFailedRead() {
        let line = Array(repeating: UInt8(97), count: 8192)
        var polls = 0
        let interrupted = StreamingText.scan(
            size: Int64(line.count), query: "(a|aa)+b$", regex: true,
            cancelled: {
                polls += 1
                return polls >= 4
            }
        ) { _, buffer in
            buffer.copyBytes(from: line)
            return line.count
        }
        #expect(polls >= 4 && interrupted.snippet == nil && interrupted.skipReason == nil)

        for failure in [0, -1] {
            let result = StreamingText.scan(size: 12, query: "needle", regex: false, cancelled: { false }) { offset, buffer in
                guard offset == 0 else { return failure }
                buffer.copyBytes(from: "needle".utf8)
                return 6
            }
            #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
        }
    }

    @Test func replacementDuringRead() throws {
        let scratch = try Scratch()
        let file = try scratch.file("log", String(repeating: "x", count: 1024 * 1024) + "needle")
        let replacement = try scratch.file("new", "different")
        let status = Mutex<Int32?>(nil)
        var polls = 0
        let changed = ContentScanner.scan(file, query: "needle", regex: false) {
            polls += 1
            // The fifth poll precedes the second read. The old descriptor
            // will still yield a hit in its last chunk after the rename.
            if polls == 5 {
                let finished = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    let code = rename(replacement.path, file.path)
                    status.withLock { $0 = code }
                    finished.signal()
                }
                finished.wait()
            }
            return false
        }
        let code = status.withLock { $0 }
        #expect(code == 0 && polls > 5)
        #expect(changed.snippet == nil && changed.skipReason?.contains("changed") == true)
    }

    @Test func inPlaceWriteDuringRead() throws {
        let scratch = try Scratch()
        let file = try scratch.file("mutable", "needle" + String(repeating: "x", count: 512 * 1024))
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        var polls = 0
        let result = ContentScanner.scan(file, query: "needle", regex: false) {
            polls += 1
            if polls == 4 {
                let finished = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    defer { finished.signal() }
                    do { try writer.write(contentsOf: Data("erased".utf8)) } catch { return }
                }
                finished.wait()
            }
            return false
        }
        #expect(polls >= 4 && result.snippet == nil && result.skipReason?.contains("changed") == true)
        let updated = try String(contentsOf: file, encoding: .utf8)
        #expect(updated.hasPrefix("erased"))
    }

    @Test func budgetsRespondToPressureAndLoad() {
        var requests = [Int]()
        var samples = 0
        let result = StreamingText.scan(
            size: 262144 + 32768 + 8192 + 123, query: "needle", regex: false, cancelled: { false },
            load: { requests.count == 1 ? .thermal : .idle },
            pressure: {
                samples += 1
                return requests.count == 2
            }
        ) { _, buffer in
            requests.append(buffer.count)
            buffer.initializeMemory(as: UInt8.self, repeating: 97)
            return buffer.count
        }
        #expect(requests == [262144, 32768, 8192, 123])
        #expect(samples == 3)
        #expect(result.snippet == nil && result.skipReason == nil)
    }

    @MainActor @Test func refusesMainThreadIO() {
        let result = ContentScanner.scan(URL(fileURLWithPath: "/nonexistent", isDirectory: false), query: "body", regex: false, cancelled: { false })
        #expect(result.snippet == nil && result.skipReason?.contains("worker") == true)
    }
}

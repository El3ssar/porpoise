import Darwin
import Foundation
import PorpoiseCore

private final class ReadPressure: @unchecked Sendable {
    static let shared = ReadPressure()
    let load = IndexLoad.monitor()
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical])
    private let lock = NSLock()
    private var constrained = false
    var active: Bool { lock.withLock { constrained } }

    private init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let pressure = !self.source.data.intersection([.warning, .critical]).isEmpty
            self.lock.withLock { self.constrained = pressure }
        }
        source.resume()
    }
}

/// Positional reads let the file reader and generated streams share all framing and matching.
enum StreamingText {
    private static let context = 4096
    private static let lineLimit = 1024 * 1024

    static func budget(size: Int64, load: IndexLoad, pressure: Bool) -> Int {
        let cap: Int
        switch load {
        case .idle: cap = 256 * 1024
        case .input, .lowPower: cap = 64 * 1024
        case .thermal: cap = 32 * 1024
        case .critical: cap = 8192
        }
        return min(max(1, Int(size)), pressure ? 8192 : cap)
    }

    static func scan(
        size: Int64, query: String, regex: Bool, cancelled: () -> Bool,
        load: () -> IndexLoad = { ReadPressure.shared.load() },
        pressure: () -> Bool = { ReadPressure.shared.active },
        read: (Int64, UnsafeMutableRawBufferPointer) -> Int
    ) -> ContentScanResult {
        guard !cancelled() else { return .empty }
        guard size >= 0, !query.isEmpty, query.utf8.count <= (regex ? 512 : context), !query.utf8.contains(0)
        else { return .skipped("Invalid or oversized search expression") }
        let expression: NSRegularExpression?
        if regex {
            // For a greedy dot-star followed by a plain word, the earliest
            // possible start is always the start of its line. Avoid retrying
            // every suffix on a miss. Multiline anchors also cover Unicode
            // line separators that dot cannot cross inside a CR/LF record.
            let word = query.utf8.dropFirst(2)
            let greedyWord =
                query.hasPrefix(".*") && !word.isEmpty
                && word.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0)
                }
            let pattern = greedyWord ? "(?m)^" + query : query
            guard !query.utf8.contains(10), !query.utf8.contains(13),
                let compiled = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            else { return .skipped("Invalid line pattern") }
            expression = compiled
        } else {
            expression = nil
        }

        let folded = regex ? "" : IndexQuery.fold(query)
        let first = folded.utf8.first.flatMap { (97...122).contains($0) ? $0 : nil }
        var matcher = Matcher(query: query, expression: expression, first: first, foldedLength: folded.utf8.count)
        var offset: Int64 = 0
        var buffer = [UInt8]()
        var pending = 0
        while offset < size {
            if cancelled() { return .empty }
            let remaining = size - offset
            let count = remaining <= 8192 ? Int(remaining) : budget(size: remaining, load: load(), pressure: pressure())
            if buffer.count < count + 4 {
                buffer.append(contentsOf: repeatElement(0, count: count + 4 - buffer.count))
            }
            let n = buffer.withUnsafeMutableBytes { raw in
                read(offset, UnsafeMutableRawBufferPointer(rebasing: raw[pending..<(pending + count)]))
            }
            if cancelled() { return .empty }
            guard n > 0, n <= count else { return .skipped("Short or failed read") }
            offset += Int64(n)
            let end = pending + n
            var complete = end
            // Defer only an incomplete final scalar. The strict decoder rejects invalid
            // continuations, overlong encodings and incomplete sequences at EOF.
            if offset < size && buffer[end - 1] >= 128 {
                var start = end - 1
                while start > 0 && end - start < 4 && buffer[start] & 0xc0 == 0x80 { start -= 1 }
                let lead = buffer[start]
                let width = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1
                if end - start < width { complete = start }
            }
            let failure = autoreleasepool {
                matcher.consume(buffer[..<complete], last: offset == size, cancelled: cancelled)
            }
            if let failure { return cancelled() ? .empty : .skipped(failure) }
            pending = end - complete
            for i in 0..<pending { buffer[i] = buffer[complete + i] }
        }
        return cancelled() ? .empty : ContentScanResult(snippet: matcher.hit, skipReason: nil)
    }

    private struct Matcher {
        let query: String
        let expression: NSRegularExpression?
        let first: UInt8?
        let foldedLength: Int
        var hit: String?
        var tail = [UInt8]()
        var previousCR = false
        var priorContext = [UInt8]()
        var extendHit = false

        mutating func consume(_ bytes: ArraySlice<UInt8>, last: Bool, cancelled: () -> Bool) -> String? {
            guard !bytes.contains(where: { $0 < 9 || (14...26).contains($0) }), let text = String(validating: bytes, as: UTF8.self)
            else { return "Binary or invalid UTF-8 data" }
            // Deliberately read through EOF even for early hits. A binary or
            // malformed suffix invalidates the whole file, so comparisons with
            // first-match readers include this extra validation cost.
            if let hit {
                if extendHit { appendContext(to: hit, from: bytes) }
                return nil
            }
            if let expression {
                var start = bytes.startIndex
                for i in bytes.indices where bytes[i] == 10 || bytes[i] == 13 {
                    if cancelled() { return nil }
                    if !(previousCR && i == start && bytes[i] == 10) {
                        guard tail.count + i - start <= lineLimit else { return "Line exceeds pattern budget" }
                        tail.append(contentsOf: bytes[start..<i])
                        // Even a small read can contain thousands of short lines.
                        let failure = autoreleasepool { matchLine(expression, cancelled: cancelled) }
                        if let failure { return failure }
                        if hit == "" {
                            // A zero-width match on a blank line needs its actual
                            // terminator and neighboring text, even across reads.
                            priorContext.append(contentsOf: bytes[..<i].suffix(context / 2))
                            let before = priorContext.suffix(context / 2).drop(while: { $0 & 0xc0 == 0x80 })
                            appendContext(to: String(decoding: before, as: UTF8.self), from: bytes[i...])
                        }
                        if hit != nil { return nil }
                        tail.removeAll(keepingCapacity: true)
                    }
                    previousCR = bytes[i] == 13
                    start = i + 1
                }
                if start < bytes.endIndex { previousCR = false }
                guard tail.count + bytes.endIndex - start <= lineLimit else { return "Line exceeds pattern budget" }
                tail.append(contentsOf: bytes[start...])
                if last && !tail.isEmpty { return matchLine(expression, cancelled: cancelled) }
                priorContext.append(contentsOf: bytes.suffix(context / 2))
                priorContext = Array(priorContext.suffix(context / 2))
            } else {
                // Keep original bytes for context, including expansions such as ß -> ss.
                let window = tail.isEmpty ? text : String(decoding: tail, as: UTF8.self) + text
                if mayContainMatch(window),
                    let range = window.range(
                        of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                {
                    let snippet = excerpt(window, range)
                    hit = snippet
                    // A clipped UTF-8 scalar may leave up to three unused bytes.
                    extendHit = snippet.utf8.count < context - 3
                }
                if hit == nil && !last { return retainOverlap(window) }
            }
            return nil
        }

        // A decomposed accent may cost several source bytes and contribute
        // nothing to the folded query. Grow until the suffix covers a whole
        // query in folded bytes, keeping the original bytes for the excerpt.
        mutating func retainOverlap(_ window: String) -> String? {
            let bytes = window.utf8
            var length = max(context, foldedLength)
            while true {
                let suffix = bytes.suffix(length).drop(while: { $0 & 0xc0 == 0x80 })
                if length >= bytes.count || (suffix.count >= foldedLength && suffix.allSatisfy({ $0 < 128 }))
                    || IndexQuery.fold(String(decoding: suffix, as: UTF8.self)).utf8.count >= foldedLength
                {
                    tail = Array(suffix)
                    return nil
                }
                guard length < lineLimit else { return "Excessive combining marks in literal search" }
                length = min(lineLimit, length * 2)
            }
        }

        // For ASCII-only windows both cases of the first folded letter can be
        // ruled out with vectorized libc searches. Unicode always takes the full path.
        func mayContainMatch(_ window: String) -> Bool {
            guard let first else { return true }
            return window.utf8.withContiguousStorageIfAvailable { bytes in
                guard let base = bytes.baseAddress else { return false }
                if memchr(base, Int32(first), bytes.count) != nil || memchr(base, Int32(first - 32), bytes.count) != nil { return true }
                let raw = UnsafeRawBufferPointer(bytes)
                var i = 0
                while i + 8 <= raw.count {
                    if raw.loadUnaligned(fromByteOffset: i, as: UInt64.self) & 0x8080808080808080 != 0 { return true }
                    i += 8
                }
                return raw[i...].contains { $0 >= 128 }
            } ?? true
        }

        mutating func matchLine(_ expression: NSRegularExpression, cancelled: () -> Bool) -> String? {
            let line = String(decoding: tail, as: UTF8.self)
            var found: NSRange?
            // ICU can report two callbacks per candidate start plus periodic
            // engine ticks even for linear patterns. Bound elapsed time too,
            // since a backtracking tick can represent much more work.
            var remaining = 128 + 3 * tail.count
            let deadline = ContinuousClock.now + .seconds(1)
            expression.enumerateMatches(
                in: line, options: [.reportProgress, .reportCompletion],
                range: NSRange(location: 0, length: line.utf16.count)
            ) { result, flags, stop in
                if flags.contains(.progress) {
                    remaining -= 1
                    if remaining.isMultiple(of: 64) {
                        if cancelled() { stop.pointee = true }
                        if ContinuousClock.now >= deadline { remaining = 0 }
                    }
                }
                if flags.contains(.internalError) { remaining = 0 }
                if let result { found = result.range }
                if remaining <= 0 || found != nil { stop.pointee = true }
            }
            guard remaining > 0 else { return "Pattern exceeded work budget" }
            if let found {
                // ICU can match part of a grapheme (e.g. a combining mark).
                let start = String.Index(utf16Offset: found.location, in: line)
                let end = String.Index(utf16Offset: NSMaxRange(found), in: line)
                hit = excerpt(line, start..<end)
            }
            return nil
        }

        mutating func appendContext(to prefix: String, from bytes: ArraySlice<UInt8>) {
            var extra = bytes.prefix(context - prefix.utf8.count)
            while extra.endIndex < bytes.endIndex && bytes[extra.endIndex] & 0xc0 == 0x80 {
                extra = extra.dropLast()
            }
            hit = prefix + String(decoding: extra, as: UTF8.self)
            extendHit = extra.count == bytes.count && prefix.utf8.count + extra.count < context
        }

        func excerpt(_ text: String, _ match: Range<String.Index>) -> String {
            let bytes = text.utf8
            let length = bytes.distance(from: match.lowerBound, to: match.upperBound)
            let before = max(0, context - length) / 2
            var start = bytes.index(match.lowerBound, offsetBy: -before, limitedBy: bytes.startIndex) ?? bytes.startIndex
            while start < match.lowerBound && bytes[start] & 0xc0 == 0x80 { start = bytes.index(after: start) }
            var end = bytes.index(start, offsetBy: context, limitedBy: bytes.endIndex) ?? bytes.endIndex
            while end < bytes.endIndex && bytes[end] & 0xc0 == 0x80 { end = bytes.index(before: end) }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }
    }
}

import Darwin
import Foundation

/// The columns as raw pointers for the length of one search (the snapshot doesn't change meanwhile).
struct Columns: @unchecked Sendable {
    let count: Int
    let parents: UnsafePointer<UInt32>
    let ids: UnsafePointer<UInt32>?
    let distinct: Int
    let starts: UnsafePointer<UInt32>
    let sizes: UnsafePointer<Int64>
    let mtimes: UnsafePointer<UInt32>
    let flags: UnsafePointer<UInt8>
    let arena: UnsafePointer<UInt8>
    let arenaCount: Int

    /// Folded name of entry `i`: start and length (without its NUL).
    @inline(__always) func name(_ i: Int) -> (UnsafePointer<UInt8>, Int) {
        ordinalName(ids.map { Int($0[i]) } ?? i)
    }

    @inline(__always) func ordinalName(_ i: Int) -> (UnsafePointer<UInt8>, Int) {
        let s = Int(starts[i])
        let e = i + 1 < distinct ? Int(starts[i + 1]) - 1 : arenaCount - 1
        return (arena + s, e - s)
    }
}

/// One condition, ready to be checked against an entry without allocating.
enum Check {
    case directory(Bool)
    case size(Int64, Int64)
    case modified(Double, Double)
    case name(UnsafeMutableBufferPointer<UInt8>)
    case suffix(UnsafeMutableBufferPointer<UInt8>)
    case ext([UnsafeMutableBufferPointer<UInt8>])
    /// Answers worked out for every entry beforehand (paths, scope, exclusions, regexes).
    case map(UnsafeMutablePointer<UInt8>, want: UInt8)
}

extension NameIndex {
    func withColumns<T>(_ body: (Columns) -> T) -> T {
        parents.withUnsafeBufferPointer { p in
            foldedStarts.withUnsafeBufferPointer { st in
                sizes.withUnsafeBufferPointer { sz in
                    mtimes.withUnsafeBufferPointer { mt in
                        flags.withUnsafeBufferPointer { fl in
                            folded.withUnsafeBufferPointer { a in
                                // Empty arrays may have no base address; nothing is read from them then.
                                let d32 = UnsafePointer<UInt32>(bitPattern: 0x10)!, d8 = UnsafePointer<UInt8>(bitPattern: 0x10)!
                                return foldedIDs.withUnsafeBufferPointer { ids in
                                    return body(
                                        Columns(
                                            count: p.count, parents: p.baseAddress ?? d32,
                                            ids: ids.isEmpty ? nil : ids.baseAddress, distinct: st.count, starts: st.baseAddress ?? d32,
                                            sizes: sz.baseAddress ?? UnsafePointer(bitPattern: 0x10)!, mtimes: mt.baseAddress ?? d32,
                                            flags: fl.baseAddress ?? d8, arena: a.baseAddress ?? d8, arenaCount: a.count))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Returns ids in stable crawl order: the first `limit` entries matching `query`, in `scope`, outside the
    /// `excluding` subtrees. Runs on all cores; `cancelled` is asked as each part starts and every 4096 entries.
    public func search(
        _ query: IndexQuery, scope: String? = nil, limit: Int = 5000, excluding: [String] = [], cancelled: () -> Bool = { false }
    ) -> [Int] {
        guard limit > 0, count > 0, !cancelled() else { return [] }
        var scratch = SearchScratch()
        defer { scratch.free() }
        let n = count
        // Where to look: the scope minus the excluded subtrees.
        var region: [UInt8]?
        if let s = scopeMap(scope) {
            region = s
            if !s.contains(1) { return [] }
        }
        let excludedIds = excluding.compactMap { id(of: $0) }
        if !excludedIds.isEmpty {
            let x = subtreeMap(excludedIds)
            if region == nil { region = [UInt8](repeating: 1, count: n) }
            for i in 0..<n where x[i] == 1 { region![i] = 0 }
        }
        return withColumns { cols in
            var checks: [Check] = []
            if let region { checks.append(.map(scratch.copyMap(region), want: 1)) }
            if let d = query.directory { checks.append(.directory(d)) }
            if query.minimumSize != nil || query.maximumSize != nil {
                checks.append(.size(query.minimumSize ?? .min, query.maximumSize ?? .max))
            }
            if query.after != nil || query.before != nil {
                checks.append(.modified(query.after ?? -.infinity, query.before ?? .infinity))
            }
            // The longest word drives the scan; the others are checked on its hits.
            let words = query.terms.map { Array($0.utf8) }.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            var needle = words.first
            var nameChecks: [Check] = []
            for w in words.dropFirst() { nameChecks.append(.name(scratch.copy(w))) }
            // A single extension has a known dot position. Compare its suffix directly
            // without searching backwards or retaining a list for each candidate.
            if query.extensions.count == 1, let ext = query.extensions.first, !ext.isEmpty, !ext.utf8.contains(UInt8(ascii: ".")) {
                nameChecks.append(.suffix(scratch.copy(Array(("." + ext).utf8))))
            } else if !query.extensions.isEmpty {
                nameChecks.append(.ext(query.extensions.map { scratch.copy(Array($0.utf8)) }))
            }
            var sharedHits: UnsafeMutablePointer<UInt8>?
            var soleHit: UInt32?
            if cols.ids != nil && (needle != nil || !nameChecks.isEmpty) {
                let hits = scratch.foldedMap(cols, needle, checks: nameChecks, cancelled: cancelled)
                guard !cancelled(), let first = memchr(hits, 1, cols.distinct) else { return [] }
                let ordinal = first - UnsafeMutableRawPointer(hits)
                if memchr(hits + ordinal + 1, 1, cols.distinct - ordinal - 1) == nil {
                    soleHit = UInt32(ordinal)
                }
                sharedHits = hits
                needle = nil
                if !query.extensions.isEmpty { checks.append(.directory(false)) }
            } else {
                checks.append(contentsOf: nameChecks)
            }
            var lowerBound = 0
            for p in query.paths where !p.isEmpty {
                guard let paths = scratch.pathMap(cols, Array(p.utf8), roots: rootPaths(), cancelled: cancelled) else { return [] }
                if cancelled() { return [] }
                lowerBound = max(lowerBound, paths.first)
                checks.append(.map(paths.map, want: 1))
            }
            if let re = query.regex { checks.append(.map(scratch.regexMap(cols, re, name: name, cancelled: cancelled), want: 1)) }
            if cancelled() { return [] }

            // Every path condition is required. Entries before its first
            // direct hit cannot match it, even by inheritance.
            let startID = lowerBound, remaining = n - lowerBound
            let chunks = max(1, min(remaining / 8192, ProcessInfo.processInfo.activeProcessorCount * 4))
            var parts = [[Int]](repeating: [], count: chunks)
            let checksCopy = checks, matches = sharedHits, driver = needle, single = soleHit
            // Shared names still have per-entry metadata. Pull the common
            // size and file predicates out of the per-hit enum loop.
            let filesOnly = !query.extensions.isEmpty
            let minimum = query.minimumSize ?? .min, maximum = query.maximumSize ?? .max
            let other =
                matches == nil || single != nil
                ? []
                : checksCopy.filter {
                    switch $0 {
                    case .size: return false
                    case .directory(false): return !filesOnly
                    default: return true
                    }
                }
            parts.withUnsafeMutableBufferPointer { out in
                let base = out.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    if cancelled() { return }
                    let lo = startID + remaining * c / chunks
                    let hi = startID + remaining * (c + 1) / chunks
                    var found: [Int] = []
                    // Each part keeps at most `limit`: only the first `limit` of all count.
                    if let needle = driver {
                        for start in stride(from: lo, to: hi, by: 4096) {
                            if found.count == limit || cancelled() { break }
                            Self.scan(needle, cols: cols, entries: start..<min(start + 4096, hi)) { id in
                                if Self.accept(id, cols: cols, checks: checksCopy) { found.append(id) }
                                return found.count < limit
                            }
                        }
                    } else if let single, let ids = cols.ids {
                        // Sparse searches often match just one distinct name. Compare
                        // contiguous IDs directly, skipping four misses per load.
                        let target = SIMD4<UInt32>(repeating: single)
                        for start in stride(from: lo, to: hi, by: 4096) {
                            if found.count == limit || cancelled() { break }
                            let end = min(start + 4096, hi)
                            var i = start
                            while i + 4 <= end && found.count < limit {
                                let block = UnsafeRawPointer(ids + i).loadUnaligned(as: SIMD4<UInt32>.self)
                                if any(block .== target) {
                                    for j in i..<(i + 4) where ids[j] == single {
                                        if Self.accept(j, cols: cols, checks: checksCopy) { found.append(j) }
                                        if found.count == limit { break }
                                    }
                                }
                                i += 4
                            }
                            while i < end && found.count < limit {
                                if ids[i] == single && Self.accept(i, cols: cols, checks: checksCopy) { found.append(i) }
                                i += 1
                            }
                        }
                    } else if let matches, let ids = cols.ids {
                        for i in lo..<hi {
                            if found.count == limit { break }
                            if (i - lo) & 4095 == 4095 && cancelled() { return }
                            if matches[Int(ids[i])] == 0 { continue }
                            if filesOnly && cols.flags[i] & Flag.directory != 0 { continue }
                            if (minimum != .min || maximum != .max) && (cols.sizes[i] < minimum || cols.sizes[i] > maximum) { continue }
                            if other.isEmpty || Self.accept(i, cols: cols, checks: other) { found.append(i) }
                        }
                    } else {
                        var i = lo
                        while i < hi && found.count < limit {
                            if (i - lo) & 4095 == 4095 && cancelled() { return }
                            if Self.accept(i, cols: cols, checks: checksCopy) { found.append(i) }
                            i += 1
                        }
                    }
                    base[c] = found
                }
            }
            if cancelled() { return [] }
            var result: [Int] = []
            result.reserveCapacity(min(limit, parts.reduce(0) { $0 + $1.count }))
            for p in parts {
                result.append(contentsOf: p.prefix(limit - result.count))
                if result.count == limit { break }
            }
            return result
        }
    }

    /// The folded whole path of each root, by entry.
    func rootPaths() -> [Int: [UInt8]] {
        Dictionary(uniqueKeysWithValues: roots.map { (Int($0), Array(IndexQuery.fold(storedName(Int($0))).utf8)) })
    }

    @inline(__always)
    static func accept(_ id: Int, cols: Columns, checks: [Check]) -> Bool {
        for check in checks where !matches(check, id, cols: cols) { return false }
        return true
    }

    @inline(__always)
    static func matches(_ check: Check, _ i: Int, cols: Columns) -> Bool {
        switch check {
        case .directory(let d):
            return (cols.flags[i] & Flag.directory != 0) == d
        case .size(let lo, let hi):
            let s = cols.sizes[i]
            return s >= lo && s <= hi
        case .modified(let lo, let hi):
            let m = Double(cols.mtimes[i])
            return m >= lo && m < hi
        case .map(let m, let want):
            return m[i] == want
        case .ext, .suffix:
            guard cols.flags[i] & Flag.directory == 0 else { return false }
            fallthrough
        case .name:
            return matchesName(check, cols.name(i))
        }
    }

    @inline(__always)
    static func matchesName(_ check: Check, _ name: (UnsafePointer<UInt8>, Int)) -> Bool {
        let (p, n) = name
        switch check {
        case .suffix(let suffix):
            return n > suffix.count && memcmp(p + (n - suffix.count), suffix.baseAddress!, suffix.count) == 0
        case .name(let needle):
            guard n >= needle.count else { return false }
            // Most basenames are short. Check the first plausible start before
            // paying for a general substring search, including for infix words.
            guard needle.count > 0 else { return true }
            guard let first = memchr(p, Int32(needle[0]), n - needle.count + 1) else { return false }
            if memcmp(first, needle.baseAddress!, needle.count) == 0 { return true }
            let rest = n - (UnsafeRawPointer(first) - UnsafeRawPointer(p)) - 1
            return rest >= needle.count && memmem(first + 1, rest, needle.baseAddress!, needle.count) != nil
        case .ext(let exts):
            // As NSString.pathExtension: after the last dot, unless the dot starts the name; folders have none.
            var dot = n - 1
            while dot > 0 && p[dot] != UInt8(ascii: ".") { dot -= 1 }
            let start = dot > 0 ? dot + 1 : n
            let len = n - start
            for e in exts where e.count == len && (len == 0 || memcmp(p + start, e.baseAddress!, len) == 0) { return true }
            return false
        default: preconditionFailure("Expected a basename predicate")
        }
    }

    /// Calls `hit` once for each entry in `entries` whose folded name contains `needle`, until it returns false.
    static func scan(_ needle: [UInt8], cols: Columns, entries: Range<Int>, hit: (Int) -> Bool) {
        guard !entries.isEmpty, !needle.isEmpty, !needle.contains(0) else { return }
        needle.withUnsafeBufferPointer { nd in
            let base = cols.arena, starts = cols.starts
            let end = entries.upperBound < cols.distinct ? Int(starts[entries.upperBound]) : cols.arenaCount
            var at = Int(starts[entries.lowerBound])
            var entry = entries.lowerBound
            let last = entries.upperBound - 1
            // Test sixteen possible starts together. Both loads stay inside
            // this chunk, including when the last candidate ends at its edge.
            // A full comparison rejects false positives and embedded separators.
            let firstByte = SIMD16<UInt8>(repeating: nd[0])
            let lastByte = SIMD16<UInt8>(repeating: nd[nd.count - 1])
            let lanes = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
            let finalStart = end - nd.count
            while at <= finalStart {
                let pos: Int
                if nd.count >= 2 && nd.count <= 64 && at + 15 <= finalStart {
                    let head = UnsafeRawPointer(base + at).loadUnaligned(as: SIMD16<UInt8>.self)
                    let tail = UnsafeRawPointer(base + at + (nd.count - 1)).loadUnaligned(as: SIMD16<UInt8>.self)
                    let candidates = (head .== firstByte) .& (tail .== lastByte)
                    if !any(candidates) {
                        at += 16
                        continue
                    }
                    pos = at + Int(lanes.replacing(with: 255, where: .!candidates).min())
                    if memcmp(base + pos, nd.baseAddress!, nd.count) != 0 {
                        at = pos + 1
                        continue
                    }
                } else {
                    guard let p = memmem(base + at, end - at, nd.baseAddress!, nd.count) else { break }
                    pos = UnsafePointer<UInt8>(p.assumingMemoryBound(to: UInt8.self)) - base
                }
                // The entry holding `pos`: the last start at or before it. Usually close by: gallop, then bisect.
                var lo = entry, step = 1
                while lo + step <= last && Int(starts[lo + step]) <= pos {
                    lo += step
                    step <<= 1
                }
                var hi = min(last, lo + step)
                while lo < hi {
                    let mid = (lo + hi + 1) >> 1
                    if Int(starts[mid]) <= pos { lo = mid } else { hi = mid - 1 }
                }
                if !hit(lo) { return }
                guard lo < last else { break }
                entry = lo + 1
                at = Int(starts[entry])
            }
        }
    }
}

/// Memory one search needs (needles, per-entry answers), freed when it ends.
struct SearchScratch {
    private var bytes: [UnsafeMutableBufferPointer<UInt8>] = []
    private var maps: [UnsafeMutablePointer<UInt8>] = []

    mutating func free() {
        bytes.forEach { $0.deallocate() }
        maps.forEach { $0.deallocate() }
    }

    mutating func copy(_ b: [UInt8]) -> UnsafeMutableBufferPointer<UInt8> {
        let p = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(1, b.count))
        _ = p.initialize(from: b)
        bytes.append(p)
        return UnsafeMutableBufferPointer(rebasing: p[0..<b.count])
    }

    mutating func copyMap(_ m: [UInt8]) -> UnsafeMutablePointer<UInt8> {
        let p = map(m.count)
        m.withUnsafeBufferPointer { _ = memcpy(p, $0.baseAddress!, m.count) }
        return p
    }

    mutating func map(_ n: Int) -> UnsafeMutablePointer<UInt8> {
        let m = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, n))
        m.initialize(repeating: 0, count: max(1, n))
        maps.append(m)
        return m
    }

    private static func chunks(_ n: Int) -> Int { max(1, min(n / 8192, ProcessInfo.processInfo.activeProcessorCount * 4)) }

    /// Workers write disjoint ordinal ranges. Entry order and metadata stay in the second pass.
    mutating func foldedMap(_ cols: Columns, _ needle: [UInt8]?, checks: [Check], cancelled: () -> Bool) -> UnsafeMutablePointer<UInt8> {
        let n = cols.distinct, k = Self.chunks(n)
        let result = map(n)
        DispatchQueue.concurrentPerform(iterations: k) { c in
            let end = n * (c + 1) / k
            for lo in stride(from: n * c / k, to: end, by: 4096) {
                if cancelled() { return }
                let range = lo..<min(lo + 4096, end)
                func record(_ i: Int, in output: UnsafeMutablePointer<UInt8>) {
                    for check in checks where !NameIndex.matchesName(check, cols.ordinalName(i)) { return }
                    output[i] = 1
                }
                if let needle {
                    NameIndex.scan(needle, cols: cols, entries: range) {
                        record($0, in: result); return true
                    }
                } else {
                    for i in range { record(i, in: result) }
                }
            }
        }
        return result
    }

    /// 1 for entries whose folded whole path contains `needle`. A match ends in some entry's name, which then holds
    /// the needle's last part (after its last /): those entries are found by scanning the arena and checked against
    /// the end of their path; their descendants match too. Roots are checked by their whole path.
    mutating func pathMap(_ cols: Columns, _ needle: [UInt8], roots: [Int: [UInt8]], cancelled: () -> Bool)
        -> (map: UnsafeMutablePointer<UInt8>, first: Int)?
    {
        let m = map(cols.count)
        for (r, path) in roots where path.count >= needle.count {
            if path.withUnsafeBufferPointer({ p in
                needle.withUnsafeBufferPointer { memmem(p.baseAddress!, p.count, $0.baseAddress!, $0.count) != nil }
            }) {
                m[r] = 1
            }
        }
        let hasSlash = needle.contains(UInt8(ascii: "/"))
        let lastPart = Array(needle.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).last ?? [])
        let check = { (i: Int) -> Bool in
            if roots[i] != nil { return false }  // below, by whole path
            return !hasSlash || Self.pathEndContains(cols, i, needle, roots: roots)
        }
        if lastPart.isEmpty || cols.ids != nil {
            let hits = lastPart.isEmpty ? nil : foldedMap(cols, lastPart, checks: [], cancelled: cancelled)
            // The whole root may match even when no basename does.
            if let hits, memchr(hits, 1, cols.distinct) == nil {
                if !roots.keys.contains(where: { m[$0] == 1 }) { return nil }
            } else {
                let n = cols.count, k = Self.chunks(n)
                DispatchQueue.concurrentPerform(iterations: k) { c in
                    for i in (n * c / k)..<(n * (c + 1) / k) {
                        if i & 4095 == 0 && cancelled() { return }
                        if let hits, let ids = cols.ids, hits[Int(ids[i])] == 0 { continue }
                        if check(i) { m[i] = 1 }
                    }
                }
            }
        } else {
            let n = cols.count, k = Self.chunks(n)
            DispatchQueue.concurrentPerform(iterations: k) { c in
                let end = n * (c + 1) / k
                for lo in stride(from: n * c / k, to: end, by: 4096) {
                    if cancelled() { return }
                    NameIndex.scan(lastPart, cols: cols, entries: lo..<min(lo + 4096, end)) { i in
                        if check(i) { m[i] = 1 }
                        return true
                    }
                }
            }
        }
        // Parents always precede their children. No entry before the first
        // direct hit can inherit a match, and a miss needs no entry scan.
        guard !cancelled(), let first = memchr(m, 1, cols.count) else { return nil }
        let start = first - UnsafeMutableRawPointer(m)
        for i in start..<cols.count {
            if i & 4095 == 0 && cancelled() { return nil }
            if m[i] != 0 { continue }
            let p = cols.parents[i]
            if p != NameIndex.noParent && m[Int(p)] == 1 { m[i] = 1 }
        }
        return (m, start)
    }

    /// Whether the needle occurs in the folded path of `i` (the parent's path checked as far back as the needle can
    /// reach).
    static func pathEndContains(_ cols: Columns, _ i: Int, _ needle: [UInt8], roots: [Int: [UInt8]]) -> Bool {
        let (op, on) = cols.name(i)
        var tail = Array(UnsafeBufferPointer(start: op, count: on))
        var cur = i
        while tail.count - on < needle.count, cols.parents[cur] != NameIndex.noParent {
            cur = Int(cols.parents[cur])
            let part: [UInt8]
            if let r = roots[cur] {
                part = r
            } else {
                let (p, n) = cols.name(cur)
                part = Array(UnsafeBufferPointer(start: p, count: n))
            }
            tail = part + (part.last == UInt8(ascii: "/") ? [] : [UInt8(ascii: "/")]) + tail
        }
        return tail.count >= needle.count
            && tail.withUnsafeBufferPointer { t in
                needle.withUnsafeBufferPointer { memmem(t.baseAddress!, t.count, $0.baseAddress!, $0.count) != nil }
            }
    }

    /// Regular expressions match names as written. POSIX is used only for ASCII names and patterns;
    /// Unicode names keep ICU case and character-class semantics.
    mutating func regexMap(_ cols: Columns, _ re: NSRegularExpression, name: (Int) -> String, cancelled: () -> Bool) -> UnsafeMutablePointer<UInt8> {
        let m = map(cols.count)
        let n = cols.count, k = Self.chunks(n)
        if re.options == [.caseInsensitive], re.pattern.utf8.allSatisfy({ $0 < 128 }), let ere = Self.posixPattern(re.pattern) {
            var compiled = regex_t()
            if regcomp(&compiled, ere, REG_EXTENDED | REG_ICASE | REG_NOSUB) == 0 {
                defer { regfree(&compiled) }
                withUnsafePointer(to: &compiled) { rp in
                    DispatchQueue.concurrentPerform(iterations: k) { c in
                        if cancelled() { return }
                        for i in (n * c / k)..<(n * (c + 1) / k) {
                            if (i & 1023) == 0 && cancelled() { return }
                            let s = name(i)
                            let matches =
                                s.utf8.allSatisfy { $0 < 128 && $0 != 10 && $0 != 13 }
                                ? s.withCString { regexec(rp, $0, 0, nil, 0) == 0 }
                                : re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
                            if matches { m[i] = 1 }
                        }
                    }
                }
                return m
            }
        }
        DispatchQueue.concurrentPerform(iterations: k) { c in
            for i in (n * c / k)..<(n * (c + 1) / k) {
                if (i & 1023) == 0 && cancelled() { return }
                let s = name(i)
                if re.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)) != nil { m[i] = 1 }
            }
        }
        return m
    }

    /// `p` (ICU syntax) as a POSIX extended regex with the same meaning, or nil when it uses what POSIX lacks
    /// (lookaround, lazy or possessive quantifiers, \b, escapes inside brackets, Unicode classes).
    static func posixPattern(_ p: String) -> String? {
        var out = ""
        let it = Array(p)
        var i = 0
        var inBracket = false
        while i < it.count {
            let ch = it[i]
            if inBracket {
                // ICU supports nested sets and intersections that POSIX parses differently.
                if ch == "\\" || ch == "[" || ch == "&" { return nil }
                if ch == "]" { inBracket = false }
                out.append(ch)
                i += 1
                continue
            }
            switch ch {
            case "[":
                inBracket = true
                out.append(ch)
                // A ] right after [ or [^ is a literal.
                if i + 1 < it.count, it[i + 1] == "^" {
                    out.append("^")
                    i += 1
                }
                if i + 1 < it.count, it[i + 1] == "]" {
                    out.append("]")
                    i += 1
                }
            case "(":
                if i + 1 < it.count, it[i + 1] == "?" { return nil }
                out.append(ch)
            case "*", "+", "?", "}":
                if i + 1 < it.count, it[i + 1] == "?" || it[i + 1] == "+" { return nil }
                out.append(ch)
            case "\\":
                guard i + 1 < it.count else { return nil }
                let e = it[i + 1]
                i += 1
                switch e {
                case "d": out += "[0-9]"
                case "D": out += "[^0-9]"
                case "w": out += "[[:alnum:]_]"
                case "W": out += "[^[:alnum:]_]"
                case "s": out += "[[:space:]]"
                case "S": out += "[^[:space:]]"
                case ".", "*", "+", "?", "(", ")", "[", "]", "{", "}", "|", "^", "$", "\\": out += "\\" + String(e)
                case "/", "-", " ", "_": out.append(e)
                default: return nil
                }
            default:
                // Folded names: the pattern is matched without case, so only its other characters matter.
                out.append(ch)
            }
            i += 1
        }
        return inBracket ? nil : out
    }
}

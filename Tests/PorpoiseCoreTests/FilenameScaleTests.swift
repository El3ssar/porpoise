import Darwin
import Foundation
import Testing

@testable import PorpoiseCore

private protocol ScaleBuilder {
    init()
    mutating func reserveCapacity(entries: Int, foldedBytes: Int, nameBytes: Int, namedEntries: Int)
    mutating func add(parent: UInt32, name: [UInt8], folded: [UInt8]?, size: Int64, mtime: UInt32, directory: Bool) -> UInt32
}

extension NameIndex: ScaleBuilder {
    fileprivate mutating func add(parent: UInt32, name: [UInt8], folded: [UInt8]?, size: Int64, mtime: UInt32, directory: Bool) -> UInt32 {
        append(parent: parent, name: name, folded: folded, size: size, mtime: mtime, directory: directory, symlink: false, contentGrams: nil)
    }
}

struct FilenameScaleTests {
    // Process-wide high water mark on Darwin, cumulative across trials.
    private func peakRSS() -> Int {
        var usage = rusage()
        let status = getrusage(RUSAGE_SELF, &usage)
        precondition(status == 0 && usage.ru_maxrss > 0)
        return Int(usage.ru_maxrss)
    }

    private func timed<T>(_ body: () throws -> T) rethrows -> (T, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try body()
        return (value, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    // One directory and 99 files per hundred rows after the root. The crawler
    // passes lowercase ASCII bytes directly, so both builds use that entry point.
    private func build<T: ScaleBuilder>(_ count: Int, repeatSlots: Int, into type: T.Type) -> T {
        var index = T()
        let root = index.add(parent: .max, name: Array("/scale".utf8), folded: Array("scale".utf8), size: 0, mtime: 0, directory: true)
        index.reserveCapacity(entries: count - 1, foldedBytes: count * 30, nameBytes: 0, namedEntries: 0)
        var parent = root
        for id in 1..<count {
            let slot = (id - 1) % 100
            let name: String
            if slot == 0 {
                name = "group-\(id)"
            } else if slot == 1 {
                name = "needle-annual-report.txt"
            } else {
                let key = slot <= repeatSlots ? slot : id + count
                name = slot.isMultiple(of: 2) ? "annual-report-\(key).txt" : "monthly-summary-\(key).csv"
            }
            let entry = index.add(
                parent: slot == 0 ? root : parent, name: Array(name.utf8), folded: nil, size: Int64(id),
                mtime: UInt32(id), directory: slot == 0)
            if slot == 0 { parent = entry }
        }
        return index
    }

    // Coverage instrumentation and unoptimized SIMD distort the timing comparison.
    // Debug still checks every corpus and expected result. CI also runs the complete
    // alternating benchmark in isolation with release optimizations.
    #if DEBUG
    @Test func verifyScaleResults() throws { try exerciseScale(measure: false) }
    #else
    @Test func compareFlatScan() throws { try exerciseScale(measure: true) }
    #endif

    /// Block the two implementations together to keep scheduling changes
    /// local to each comparison. ABBA, BAAB balance both order and position.
    /// Each ratio uses both measurements of each builder. Express the median
    /// ratio in milliseconds at the median reference cost for the sum gate.
    private func pairedTiming(_ candidate: [Double], _ baseline: [Double]) -> (normalized: Double, reference: Double) {
        precondition(candidate.count == baseline.count && !candidate.isEmpty)
        if candidate.count == 1 { return (candidate[0], baseline[0]) }  // Debug correctness run.
        precondition(candidate.count.isMultiple(of: 4))
        precondition(baseline.allSatisfy { $0.isFinite && $0 > 0 } && candidate.allSatisfy { $0.isFinite && $0 >= 0 })
        let blocks = stride(from: 0, to: candidate.count, by: 2)
        let ratios = blocks.map { i in
            (candidate[i] + candidate[i + 1]) / (baseline[i] + baseline[i + 1])
        }.sorted()
        let references = blocks.map { i in (baseline[i] + baseline[i + 1]) / 2 }.sorted()
        let mid = ratios.count / 2
        let reference = (references[mid - 1] + references[mid]) / 2
        let ratio = (ratios[mid - 1] + ratios[mid]) / 2
        return (ratio * reference, reference)
    }

    @Test func pairedTimingPreservesSustainedRegressions() {
        // Block times vary tenfold. A steady 12% slowdown must still fail the 10% limit.
        let baseline = [10.0, 10, 100, 100, 10, 10, 100, 100]
        let slow = pairedTiming(baseline.map { $0 * 1.12 }, baseline)
        #expect(slow.normalized > slow.reference * 1.10)
        #expect(slow.reference == 55)
        // Each candidate runs once first and once second within a block.
        let reversed = pairedTiming([9, 11, 110, 90], [11, 9, 90, 110])
        #expect(reversed.normalized == reversed.reference)
    }

    private func exerciseScale(measure: Bool) throws {
        // Always run the full, predetermined sample. No outlier removal or retries.
        let warmupPairs = measure ? 2 : 0
        let buildTrials = measure ? 24 : 1
        let loadTrials = measure ? 7 : 1
        let queryTrials = measure ? 24 : 1
        func order(_ trial: Int) -> [Bool] {
            let baselineFirst = (trial & 3) == 0 || (trial & 3) == 3
            return [baselineFirst, !baselineFirst]
        }
        for count in [100_000, 1_000_000] {
            for (slots, mix) in [(99, "duplicate-heavy"), (40, "mixed-40pct"), (1, "mostly-unique")] {
                let label = "M5 entries=\(count) mix=\(mix)"
                var flat = FlatIndex(), index = NameIndex()
                var builds = [Double](), flatBuilds = [Double]()
                var buildPeak = 0, baselinePeak = 0
                for trial in -warmupPairs..<buildTrials {
                    for baseline in order(trial) {
                        if baseline {
                            let (built, ms) = timed { build(count, repeatSlots: slots, into: FlatIndex.self) }
                            if trial >= 0 { flatBuilds.append(ms) }
                            flat = built
                            baselinePeak = peakRSS()
                        } else {
                            let (built, ms) = timed { build(count, repeatSlots: slots, into: NameIndex.self) }
                            if trial >= 0 { builds.append(ms) }
                            index = built
                            buildPeak = peakRSS()
                        }
                    }
                }
                let (buildMs, flatBuild) = pairedTiming(builds, flatBuilds)
                let bytes = index.encoded(), flatBytes = flat.encodedSize
                var loads = [Double]()
                for _ in 0..<loadTrials {
                    let (snapshot, ms) = try timed { try NameIndex(encoded: bytes) }
                    #expect(snapshot.count == count)
                    loads.append(ms)
                }
                let restored = try NameIndex(encoded: bytes)
                #expect(index.count == count && flat.count == count)
                let shared = !index.foldedIDs.isEmpty
                #expect(shared == (slots == 99))
                #expect(bytes.count == index.encodedSize)
                if shared {
                    #expect(index.storageBytes < flat.storageBytes)
                    #expect(index.filenameCapacityBytes < flat.filenameCapacityBytes)
                    #expect(bytes.count < flatBytes)
                } else {
                    #expect(index.storageBytes == flat.storageBytes)
                    #expect(bytes.count == flatBytes)
                }
                print(
                    "\(label) distinctStored=\(index.foldedStarts.count) buildPairedMs=\(buildMs) baselineBuildMedianMs=\(flatBuild) loadMedianMs=\(loads.sorted()[loadTrials / 2]) loadTargetMsAt1M=10 storageBytes=\(index.storageBytes) baselineStorageBytes=\(flat.storageBytes) capacityBytes=\(index.filenameCapacityBytes) baselineCapacityBytes=\(flat.filenameCapacityBytes) encodedBytes=\(bytes.count) baselineEncodedBytes=\(flatBytes) buildProcessPeakRSSBytes=\(buildPeak) baselineBuildProcessPeakRSSBytes=\(baselinePeak) buildPairs=\(buildTrials) warmupPairs=\(warmupPairs)"
                )

                // Alternate order. Allow 10% build/single-query jitter, with a
                // 15 microsecond scheduling floor for short parallel scans.
                if measure {
                    #expect(buildMs <= flatBuild * 1.10, "\(label) build regression. Samples (ms) \(builds) vs \(flatBuilds)")
                }

                // Compute truth from row positions alone, without consulting either index.
                let sparse = Array(stride(from: 2, to: count, by: 100))
                let filtered = (50_001..<count).filter { id in
                    let row = id % 100
                    return row == 2 || (row >= 3 && !row.isMultiple(of: 2))
                }
                let lastDirectory = count - 99
                let rare = "group-\(lastDirectory)"
                let multiTerm = "annual report ext:txt size:>50000"
                let queries: [(String, [Int])] = [
                    ("needle", sparse), (multiTerm, filtered), ("missingword", []),
                    (rare, [lastDirectory]), ("path:" + rare, Array(lastDirectory..<count)),
                    ("path:missingword", []),
                ]
                var total = 0.0, baselineTotal = 0.0
                for (text, truth) in queries {
                    let query = try IndexQuery(text)
                    #expect(restored.search(query, limit: .max) == truth)
                    var times = [Double](), flatTimes = [Double]()
                    var searchPeak = 0, flatPeak = 0
                    for trial in -warmupPairs..<queryTrials {
                        for baseline in order(trial) {
                            let (hits, ms) = timed {
                                baseline ? flat.search(query, limit: .max) : index.search(query, limit: .max)
                            }
                            if baseline {
                                if trial >= 0 { flatTimes.append(ms) }
                                flatPeak = peakRSS()
                            } else {
                                if trial >= 0 { times.append(ms) }
                                searchPeak = peakRSS()
                            }
                            #expect(hits == truth)
                        }
                    }
                    let (paired, reference) = pairedTiming(times, flatTimes)
                    print(
                        "\(label) query=\(text) hits=\(truth.count) pairedMs=\(paired) baselineMedianMs=\(reference) searchProcessPeakRSSBytes=\(searchPeak) baselineSearchProcessPeakRSSBytes=\(flatPeak)"
                    )
                    guard measure else { continue }
                    #expect(
                        paired <= reference + max(0.015, reference * 0.10),
                        "\(label) query regression for \(text). Samples (ms) \(times) vs \(flatTimes)")
                    total += paired
                    baselineTotal += reference
                    if shared && text == multiTerm {
                        #expect(paired < reference, "\(label) expected faster shared matching")
                    }
                }
                // Require a material overall win for each shared workload.
                // Flat workload totals have a tighter 5% noise allowance.
                if measure && shared {
                    #expect(total < baselineTotal * 0.95, "\(label) no shared scan gain")
                } else if measure {
                    #expect(total <= baselineTotal * 1.05, "\(label) flat scan regression")
                }
                let needle = try IndexQuery("needle")
                // Intersect two path maps with a name scan starting well inside
                // the table. Returned IDs must still refer to the original rows.
                let nested = try IndexQuery("needle path:/scale path:" + rare)
                #expect(index.search(nested, limit: 1) == [lastDirectory + 1])
                #expect(restored.search(nested, excluding: ["/scale/" + rare]).isEmpty)
                #expect(index.search(needle, limit: 17, excluding: ["/scale/group-1"]) == Array(sparse.dropFirst().prefix(17)))
                #expect(index.search(needle, scope: "/scale/group-101") == [102])
                #expect(index.search(needle, cancelled: { true }).isEmpty)
            }
        }
    }

    @Test func scanBoundariesAndFalseCandidates() {
        // Vary alignment, include overlapping endpoint matches before a real
        // match, and exercise both sides of the vector scan's length bounds.
        for length in [1, 2, 3, 15, 16, 17, 64, 65] {
            let term = "a" + String(repeating: "b", count: max(0, length - 2)) + (length == 1 ? "" : "a")
            var index = NameIndex()
            let root = index.append(name: "/root", directory: true)
            var expected = [Int]()
            for offset in 0..<32 {
                let prefix = String(repeating: "x", count: offset)
                index.append(name: prefix + "zzz", parent: root)
                let id = index.append(name: prefix + "aaaa" + term + term, parent: root)
                expected.append(Int(id))
            }
            #expect(index.search(IndexQuery(literal: term)) == expected)
            #expect(index.search(IndexQuery(literal: "zzz\0")).isEmpty)
        }
    }

    @Test func singleOrdinalAcrossChunks() throws {
        var index = build(16_383, repeatSlots: 99, into: NameIndex.self)
        let parent = index.append(name: "tail", parent: 0, directory: true)
        for size in 0..<7 {
            index.append(name: "needle-annual-report.txt", parent: parent, size: Int64(size))
        }
        let query = try IndexQuery("needle size:>=1")
        let prior = Array(stride(from: 2, to: 16_383, by: 100))
        let tail = Array(16_385...16_390)
        #expect(index.search(query, limit: .max) == prior + tail)
        #expect(index.search(query, limit: prior.count + 2) == prior + Array(tail.prefix(2)))
        #expect(index.search(query, scope: "/scale/tail", limit: 3) == Array(tail.prefix(3)))
    }

    @Test func uniqueTailReturnsToFlatScan() throws {
        var index = build(4096, repeatSlots: 99, into: NameIndex.self)
        #expect(!index.foldedIDs.isEmpty)
        for id in 4096..<20480 {
            index.append(
                parent: 0, name: Array("unique-\(id)".utf8), folded: nil, size: 0, mtime: 0,
                directory: false, symlink: false, contentGrams: nil)
        }
        #expect(index.foldedIDs.isEmpty)
        let restored = try NameIndex(encoded: index.encoded())
        #expect(try restored.search(IndexQuery("needle")) == Array(stride(from: 2, to: 4096, by: 100)))
        #expect(try restored.search(IndexQuery("unique-20479")) == [20479])
    }

    @Test func sharedUpdatesAndCancellation() throws {
        let original = build(20_000, repeatSlots: 99, into: NameIndex.self)
        let bytes = original.encoded()
        var index = try NameIndex(encoded: bytes)
        let folder = index.append(name: "more", parent: 0, directory: true)
        let first = index.append(name: "Résumé.txt", parent: folder, size: 12, modified: 47, content: "giraffe")
        let copy = index
        let second = index.append(name: "resume.txt", parent: 1, content: "zebra")
        index.append(name: "RESUME.txt", parent: 101, directory: true)
        index.append(name: "Re\u{301}sume\u{301}.txt", parent: 201, symlink: true)
        let lastSpelling = index.count - 1
        let otherRoot = index.append(name: "/ancestor/more", directory: true)
        let child = index.append(name: "needle-annual-report.txt", parent: otherRoot)
        let restored = try NameIndex(encoded: index.encoded())
        // No basename contains this word. Only the root's full spelling does.
        #expect(try restored.search(IndexQuery("path:ancestor")) == [Int(otherRoot), Int(child)])
        #expect(copy.count == Int(second))
        #expect(try copy.search(IndexQuery("resume")) == [Int(first)])
        #expect(restored.foldedStarts.count == original.foldedStarts.count + 2)
        #expect(restored.size(Int(first)) == 12)
        #expect(restored.modified(Int(first)) == 47)
        #expect(restored.isSymlink(lastSpelling))
        #expect(Array(restored.name(lastSpelling).utf8) == Array("Re\u{301}sume\u{301}.txt".utf8))
        #expect(try restored.search(IndexQuery("resume ext:txt")) == [Int(first), Int(second), lastSpelling])
        let exact = try SearchSpec("resume regex:^Résumé")
        // Literal terms fold accents. Both regex paths inspect the original spelling.
        #expect(try SearchSpec("cafe").nameMatches("Café"))
        #expect(try !SearchSpec("regex:cafe").nameMatches("Café"))
        #expect(exact.nameMatches(restored.name(Int(first))))
        #expect(!exact.nameMatches(restored.name(Int(second))))
        #expect(restored.search(exact.query) == [Int(first)])
        #expect(try restored.search(IndexQuery("regex:^Résumé")) == [Int(first)])
        #expect(try restored.search(IndexQuery("regex:^[a-z&&[^a-q]]esume")) == [Int(second), Int(second) + 1])
        #expect(try restored.search(IndexQuery("path:more/resume")).map(restored.path) == ["/scale/more/Résumé.txt"])
        #expect(restored.id(of: "/scale/group-1/resume.txt") == Int(second))
        #expect(restored.id(of: "/scale/group-201/Résumé.txt") == nil)
        #expect(restored.id(of: "/scale/group-201/Re\u{301}sume\u{301}.txt") == lastSpelling)
        #expect(restored.contentCandidates("giraffe", scope: "/scale").filter { $0 >= Int(first) } == [Int(first)])
        #expect(restored.contentCandidates("zebra", scope: "/scale").filter { $0 >= Int(first) } == [Int(second)])

        let lock = NSLock()
        var calls = 0
        let cancelled = restored.search(IndexQuery(literal: "annual"), limit: .max) {
            lock.withLock {
                calls += 1
                return calls >= 4
            }
        }
        #expect(calls >= 4)
        #expect(cancelled.isEmpty)
    }

    @Test func snapshotVersionsAndDamage() throws {
        // Frozen little-endian PORPIDX2 fixture for one directory /r.
        // No dependency on the current encoder or its version constants.
        let legacy = Data([
            80, 79, 82, 80, 73, 68, 88, 50,
            1, 0, 0, 0, 0, 0, 0, 0,  // entry count
            2, 0, 0, 0, 0, 0, 0, 0,  // folded bytes
            255, 255, 255, 255,  // root parent
            0, 0, 0, 0, 0, 0, 0, 0,  // folded and original offsets
            0, 0, 0, 0, 0, 0, 0, 0,  // size
            0, 0, 0, 0, 1, 114, 0,  // mtime, directory, r followed by NUL
            3, 0, 0, 0, 0, 0, 0, 0, 47, 114, 0,
            0, 0, 0, 0, 0, 0, 0, 0,  // content keys
            0, 0, 0, 0, 0, 0, 0, 0,  // posting bytes
            0, 0, 0, 0,  // terminal posting offset
        ])
        let old = try NameIndex(encoded: legacy)
        #expect(old.path(0) == "/r")
        #expect(old.encoded() == legacy)

        for shared in [false, true] {
            let source = build(20_000, repeatSlots: shared ? 99 : 1, into: NameIndex.self)
            let bytes = source.encoded()
            // The old reader's first guard requires exactly the PORPIDX2 magic.
            let passesLegacyGuard = bytes.prefix(8).elementsEqual("PORPIDX2".utf8)
            #expect(passesLegacyGuard == !shared)
            if shared { #expect(bytes.prefix(8).elementsEqual("PORPIDX3".utf8)) }
            let restored = try NameIndex(encoded: bytes)
            #expect(restored.foldedIDs.isEmpty == !shared)
            #expect(try restored.search(IndexQuery("path:/scale"), limit: 3) == [0, 1, 2])

            let n = source.count
            let parents = 24
            let afterParents = parents + 4 * n
            let starts = afterParents + (shared ? 4 + 4 * n : 0)
            let originals = starts + 4 * source.foldedStarts.count
            let foldedArena = originals + (4 + 8 + 4 + 1) * n
            let nameLength = foldedArena + source.folded.count
            let contentKeys = nameLength + 8 + source.names.count
            var fields: [(String, Int, UInt8)] = [
                ("entry count", 15, 255), ("folded length", 23, 255),
                ("root parent", parents, 0), ("first folded start", starts, 1),
                ("first original start", originals, 1), ("folded NUL", nameLength - 1, 1),
                ("original length", nameLength + 7, 255), ("original NUL", contentKeys - 1, 1),
                ("content key count", contentKeys + 7, 255),
            ]
            if shared {
                fields.append(("distinct count", afterParents + 3, 255))
                fields.append(("first ordinal", afterParents + 4, 1))
            }
            for (field, offset, value) in fields {
                var damaged = bytes
                damaged[offset] = value
                #expect(throws: NameIndex.Corrupt.self, "shared=\(shared) field=\(field)") {
                    try NameIndex(encoded: damaged)
                }
            }
            #expect(throws: NameIndex.Corrupt.self) { try NameIndex(encoded: bytes.dropLast()) }
        }
    }
}

// Frozen subset of 9714b17 for the generated ASCII tree and queries below.
// Keep the original per-entry packing, galloping scan, checks and lock-based
// path hit collection independent of the production scanner.
private struct FlatIndex: ScaleBuilder {
    static let noParent = UInt32.max
    static let sameAsFolded = UInt32.max
    enum Flag { static let directory: UInt8 = 1 }
    private final class Cache {
        private var known: [String: Int?] = [:]
        private let lock = NSLock()
        func clear() { lock.withLock { known = [:] } }
    }
    private var lookups = Cache()
    var count: Int { parents.count }
    var storageBytes: Int { count * 25 + folded.count + names.count }
    var encodedSize: Int { storageBytes + 32 + 20 }
    var filenameCapacityBytes: Int {
        let words = parents.capacity + foldedStarts.capacity + nameStarts.capacity + mtimes.capacity + roots.capacity
        return 4 * words + 8 * sizes.capacity + flags.capacity + folded.capacity + names.capacity
    }
    private(set) var parents: [UInt32] = []
    private(set) var foldedStarts: [UInt32] = []
    private(set) var nameStarts: [UInt32] = []
    private(set) var sizes: [Int64] = []
    /// Seconds since 1970.
    private(set) var mtimes: [UInt32] = []
    private(set) var flags: [UInt8] = []
    /// Folded names, each followed by a NUL. A root's is its last component only.
    private(set) var folded: [UInt8] = []
    /// Names as written, NUL-terminated, for those whose folded form differs (and roots: their whole path).
    private(set) var names: [UInt8] = []
    /// Roots: entries without a parent (named by their whole path).
    private(set) var roots: [UInt32] = []
    public mutating func reserveCapacity(entries: Int, foldedBytes: Int, nameBytes: Int, namedEntries: Int) {
        parents.reserveCapacity(count + entries)
        foldedStarts.reserveCapacity(count + entries)
        nameStarts.reserveCapacity(count + entries)
        sizes.reserveCapacity(count + entries)
        mtimes.reserveCapacity(count + entries)
        flags.reserveCapacity(count + entries)
        folded.reserveCapacity(folded.count + foldedBytes + entries)
        names.reserveCapacity(names.count + nameBytes + namedEntries)
    }

    mutating func add(parent: UInt32, name: [UInt8], folded fname: [UInt8]?, size: Int64, mtime: UInt32, directory: Bool) -> UInt32 {
        let f: UInt8 = directory ? Flag.directory : 0
        precondition(parents.count < Int(UInt32.max) - 1 && folded.count + names.count + name.count * 2 < Int(UInt32.max) - 2)
        if !isKnownUniquelyReferenced(&lookups) { lookups = Cache() } else { lookups.clear() }
        let id = UInt32(parents.count)
        parents.append(parent)
        foldedStarts.append(UInt32(folded.count))
        if let fname {
            folded.append(contentsOf: fname)
            nameStarts.append(UInt32(names.count))
            names.append(contentsOf: name)
            names.append(0)
        } else {
            folded.append(contentsOf: name)
            nameStarts.append(Self.sameAsFolded)
        }
        folded.append(0)
        sizes.append(size)
        mtimes.append(mtime)
        flags.append(f)
        if parent == Self.noParent { roots.append(id) }
        return id
    }

    private func rootPaths() -> [Int: [UInt8]] {
        [0: Array(IndexQuery.fold("/scale").utf8)]
    }

    func withColumns<T>(_ body: (FlatColumns) -> T) -> T {
        parents.withUnsafeBufferPointer { p in
            foldedStarts.withUnsafeBufferPointer { st in
                sizes.withUnsafeBufferPointer { sz in
                    mtimes.withUnsafeBufferPointer { mt in
                        flags.withUnsafeBufferPointer { fl in
                            folded.withUnsafeBufferPointer { a in
                                // Empty arrays may have no base address; nothing is read from them then.
                                let d32 = UnsafePointer<UInt32>(bitPattern: 0x10)!, d8 = UnsafePointer<UInt8>(bitPattern: 0x10)!
                                return body(
                                    FlatColumns(
                                        count: p.count, parents: p.baseAddress ?? d32, starts: st.baseAddress ?? d32,
                                        sizes: sz.baseAddress ?? UnsafePointer(bitPattern: 0x10)!, mtimes: mt.baseAddress ?? d32,
                                        flags: fl.baseAddress ?? d8, arena: a.baseAddress ?? d8, arenaCount: a.count))
                            }
                        }
                    }
                }
            }
        }
    }

    func search(_ query: IndexQuery, limit: Int, cancelled: () -> Bool = { false }) -> [Int] {
        precondition(query.regex == nil && query.paths.allSatisfy { !$0.contains("/") })
        guard limit > 0, count > 0, !cancelled() else { return [] }
        var scratch = SearchScratch()
        defer { scratch.free() }
        let n = count
        return withColumns { cols in
            var checks: [Check] = []
            if let d = query.directory { checks.append(.directory(d)) }
            if query.minimumSize != nil || query.maximumSize != nil {
                checks.append(.size(query.minimumSize ?? .min, query.maximumSize ?? .max))
            }
            if query.after != nil || query.before != nil {
                checks.append(.modified(query.after ?? -.infinity, query.before ?? .infinity))
            }
            // The longest word drives the scan; the others are checked on its hits.
            let words = query.terms.map { Array($0.utf8) }.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            let needle = words.first
            for w in words.dropFirst() { checks.append(.name(scratch.copy(w))) }
            if !query.extensions.isEmpty { checks.append(.ext(query.extensions.map { scratch.copy(Array($0.utf8)) })) }
            for p in query.paths where !p.isEmpty { checks.append(.map(pathMap(&scratch, cols, Array(p.utf8), roots: rootPaths()), want: 1)) }
            if cancelled() { return [] }

            let chunks = max(1, min(n / 8192, ProcessInfo.processInfo.activeProcessorCount * 4))
            var parts = [[Int]](repeating: [], count: chunks)
            let checksCopy = checks
            parts.withUnsafeMutableBufferPointer { out in
                let base = out.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    if cancelled() { return }
                    let lo = n * c / chunks, hi = n * (c + 1) / chunks
                    var found: [Int] = []
                    // Each part keeps at most `limit`: only the first `limit` of all count.
                    if let needle {
                        Self.scan(needle, cols: cols, entries: lo..<hi) { id in
                            guard found.count < limit else { return false }
                            if Self.accept(id, cols: cols, checks: checksCopy) { found.append(id) }
                            return true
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
            for p in parts {
                result.append(contentsOf: p.prefix(limit - result.count))
                if result.count == limit { break }
            }
            return result
        }
    }

    @inline(__always)
    static func accept(_ id: Int, cols: FlatColumns, checks: [Check]) -> Bool {
        for check in checks where !matches(check, id, cols: cols) { return false }
        return true
    }

    @inline(__always)
    static func matches(_ check: Check, _ i: Int, cols: FlatColumns) -> Bool {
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
        case .name(let needle):
            let (p, n) = cols.name(i)
            return n >= needle.count && memmem(p, n, needle.baseAddress!, needle.count) != nil
        case .suffix: preconditionFailure("The reference scanner always builds extension lists")
        case .ext(let exts):
            // As NSString.pathExtension: after the last dot, unless the dot starts the name; folders have none.
            if cols.flags[i] & Flag.directory != 0 { return false }
            let (p, n) = cols.name(i)
            var dot = n - 1
            while dot > 0 && p[dot] != UInt8(ascii: ".") { dot -= 1 }
            let start = dot > 0 ? dot + 1 : n
            let len = n - start
            for e in exts where e.count == len && (len == 0 || memcmp(p + start, e.baseAddress!, len) == 0) { return true }
            return false
        }
    }

    /// Calls `hit` once for each entry in `entries` whose folded name contains `needle`, until it returns false.
    static func scan(_ needle: [UInt8], cols: FlatColumns, entries: Range<Int>, hit: (Int) -> Bool) {
        guard !entries.isEmpty, !needle.isEmpty else { return }
        needle.withUnsafeBufferPointer { nd in
            let base = cols.arena, starts = cols.starts
            let end = entries.upperBound < cols.count ? Int(starts[entries.upperBound]) : cols.arenaCount
            var at = Int(starts[entries.lowerBound])
            var entry = entries.lowerBound
            let last = entries.upperBound - 1
            while at < end {
                guard let p = memmem(base + at, end - at, nd.baseAddress!, nd.count) else { break }
                let pos = UnsafePointer<UInt8>(p.assumingMemoryBound(to: UInt8.self)) - base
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

    private static func chunks(_ n: Int) -> Int { max(1, min(n / 8192, ProcessInfo.processInfo.activeProcessorCount * 4)) }

    /// 1 for entries whose folded whole path contains `needle`. A match ends in some entry's name, which then holds
    /// the needle's last part (after its last /): those entries are found by scanning the arena and checked against
    /// the end of their path; their descendants match too. Roots are checked by their whole path.
    func pathMap(_ scratch: inout SearchScratch, _ cols: FlatColumns, _ needle: [UInt8], roots: [Int: [UInt8]]) -> UnsafeMutablePointer<UInt8> {
        let m = scratch.map(cols.count)
        let lastPart = Array(needle.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).last ?? [])
        let check = { (i: Int) -> Bool in
            if roots[i] != nil { return false }  // below, by whole path
            return true
        }
        if lastPart.isEmpty {
            for i in 0..<cols.count where check(i) { m[i] = 1 }
        } else {
            let lock = NSLock()
            var hits: [Int] = []
            let n = cols.count, k = Self.chunks(n)
            DispatchQueue.concurrentPerform(iterations: k) { c in
                var local: [Int] = []
                Self.scan(lastPart, cols: cols, entries: (n * c / k)..<(n * (c + 1) / k)) { i in
                    if check(i) { local.append(i) }
                    return true
                }
                lock.withLock { hits.append(contentsOf: local) }
            }
            for i in hits { m[i] = 1 }
        }
        for (r, path) in roots where path.count >= needle.count {
            if path.withUnsafeBufferPointer({ p in
                needle.withUnsafeBufferPointer { memmem(p.baseAddress!, p.count, $0.baseAddress!, $0.count) != nil }
            }) {
                m[r] = 1
            }
        }
        for i in 0..<cols.count where m[i] == 0 {
            let p = cols.parents[i]
            if p != NameIndex.noParent && m[Int(p)] == 1 { m[i] = 1 }
        }
        return m
    }

}

private struct FlatColumns: @unchecked Sendable {
    let count: Int
    let parents: UnsafePointer<UInt32>
    let starts: UnsafePointer<UInt32>
    let sizes: UnsafePointer<Int64>
    let mtimes: UnsafePointer<UInt32>
    let flags: UnsafePointer<UInt8>
    let arena: UnsafePointer<UInt8>
    let arenaCount: Int

    /// Folded name of entry `i`: start and length (without its NUL).
    @inline(__always) func name(_ i: Int) -> (UnsafePointer<UInt8>, Int) {
        let s = Int(starts[i])
        let e = i + 1 < count ? Int(starts[i + 1]) - 1 : arenaCount - 1
        return (arena + s, e - s)
    }
}

import Darwin
import Foundation

/// Immutable, concurrently searchable snapshot, stored as columns: an entry is a number, its parent a smaller number,
/// its folded name a run of bytes in one arena (and the name as written in a second arena when it differs). About 25
/// bytes per entry plus its name; no object, String or URL per file.
///
/// Searches run on every core: a word is found by scanning the folded-names arena with memmem, a chunk per core,
/// and each hit checked against the rest of the query; queries without a word check every entry, a pass over flat
/// columns. Paths are reconstructed only for hits (`path`), and worked out once per query for path conditions.
public struct NameIndex: @unchecked Sendable {
    public static let noParent = UInt32.max
    /// `nameStarts` value of a name stored only folded (it was already lower-case ASCII).
    static let sameAsFolded = UInt32.max

    enum Flag {
        static let directory: UInt8 = 1
        static let symlink: UInt8 = 2
        /// The file's text is in `content`: it can be ruled out without reading it.
        static let content: UInt8 = 4
    }

    private(set) var parents: [UInt32] = []
    private(set) var foldedStarts: [UInt32] = []
    /// Empty for a flat scan. Otherwise each entry references one ordinal in foldedStarts.
    private(set) var foldedIDs: [UInt32] = []
    /// Open-addressed ordinals for appends. Rebuilt on the first append after loading.
    private var slots: [UInt32] = []
    private var sampleAt = 4096
    /// Bytes the folded arena would occupy without sharing.
    private var expandedBytes = 0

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
    private(set) var content = ContentIndex()
    /// Paths already looked up in this snapshot (scopes, patches): one scan each.
    private var lookups = LookupCache()

    public init() {}

    public var count: Int { parents.count }
    /// Logical column and append-table bytes. Excludes spare capacity, allocator
    /// overhead and temporary crawl data, including the initial flat reservation.
    public var storageBytes: Int {
        let extra = foldedIDs.isEmpty ? 0 : 4 * (slots.count + foldedStarts.count)
        return bodyBytes + count * 25 + extra + folded.count + names.count + (content.isEmpty ? 0 : content.storageBytes)
    }

    /// Retained capacity of the filename columns, including unused append slots.
    var filenameCapacityBytes: Int {
        let words =
            parents.capacity + foldedStarts.capacity + foldedIDs.capacity + slots.capacity
            + nameStarts.capacity + mtimes.capacity + roots.capacity
        return 4 * words + 8 * sizes.capacity + flags.capacity + folded.capacity + names.capacity
    }

    /// Adds an entry under `parent` (none: a root, named by its whole path). `content`: the file's text, indexed for
    /// `contentCandidates`.
    @discardableResult
    public mutating func append(
        name: String, parent: UInt32 = noParent, directory: Bool = false, symlink: Bool = false, size: Int64 = 0, modified: Double = 0,
        content text: String? = nil
    ) -> UInt32 {
        let isRoot = parent == Self.noParent
        let original = Array(name.utf8)
        let foldedName = Array(IndexQuery.fold(isRoot && name.hasPrefix("/") ? (name as NSString).lastPathComponent : name).utf8)
        var f: UInt8 = (directory ? Flag.directory : 0) | (symlink ? Flag.symlink : 0)
        var grams: [UInt32]?
        if let text {
            f |= Flag.content
            grams = Array(IndexQuery.fold(text).utf8).withUnsafeBufferPointer { ContentIndex.trigrams($0) }
        }
        return append(
            parent: parent, name: original, folded: !isRoot && original == foldedName ? nil : foldedName, size: size,
            mtime: UInt32(clamping: Int64(modified.isFinite ? modified : 0)), flags: f, grams: grams)
    }

    /// Makes room for `entries` more entries with these many bytes of folded names and of names as written (each
    /// without its NUL), so a crawl's table is allocated once rather than grown by doubling.
    public mutating func reserveCapacity(entries: Int, foldedBytes: Int, nameBytes: Int, namedEntries: Int) {
        parents.reserveCapacity(count + entries)
        if foldedIDs.isEmpty {
            foldedStarts.reserveCapacity(count + entries)
            folded.reserveCapacity(folded.count + foldedBytes + entries)
        } else {
            foldedIDs.reserveCapacity(count + entries)
        }
        nameStarts.reserveCapacity(count + entries)
        sizes.reserveCapacity(count + entries)
        mtimes.reserveCapacity(count + entries)
        flags.reserveCapacity(count + entries)
        names.reserveCapacity(names.count + nameBytes + namedEntries)
    }

    /// Adds an entry whose name is already folded (`folded` nil: the name is its own folded form). The crawler's way.
    @discardableResult
    public mutating func append(
        parent: UInt32, name: [UInt8], folded fname: [UInt8]?, size: Int64, mtime: UInt32, directory: Bool, symlink: Bool,
        contentGrams grams: [UInt32]?
    ) -> UInt32 {
        let f: UInt8 = (directory ? Flag.directory : 0) | (symlink ? Flag.symlink : 0) | (grams != nil ? Flag.content : 0)
        return append(parent: parent, name: name, folded: fname, size: size, mtime: mtime, flags: f, grams: grams)
    }

    @inline(__always)
    private mutating func append(parent: UInt32, name: [UInt8], folded fname: [UInt8]?, size: Int64, mtime: UInt32, flags f: UInt8, grams: [UInt32]?)
        -> UInt32
    {
        precondition(parents.count < Int(UInt32.max) - 1 && folded.count + names.count + name.count * 2 < Int(UInt32.max) - 2)
        if !isKnownUniquelyReferenced(&lookups) { lookups = LookupCache() } else { lookups.clearUnique() }
        let id = UInt32(parents.count)
        parents.append(parent)
        if foldedIDs.isEmpty {
            foldedStarts.append(UInt32(folded.count))
            if let fname {
                folded.append(contentsOf: fname)
            } else {
                folded.append(contentsOf: name)
            }
            folded.append(0)
            if count == sampleAt { considerSharing() }
        } else {
            if let fname { appendShared(fname) } else { appendShared(name) }
        }
        if fname != nil {
            nameStarts.append(UInt32(names.count))
            names.append(contentsOf: name)
            names.append(0)
        } else {
            nameStarts.append(Self.sameAsFolded)
        }
        sizes.append(size)
        mtimes.append(mtime)
        flags.append(f)
        if parent == Self.noParent { roots.append(id) }
        if let grams {
            if !isKnownUniquelyReferenced(&content) { content = content.copy() }
            content.add(id, grams: grams)
        }
        return id
    }

    @inline(__always)
    private mutating func appendShared(_ value: [UInt8]) {
        // Defer expansion accounting until a decoded snapshot is mutated.
        if slots.isEmpty { countExpandedBytes() }
        value.withUnsafeBufferPointer { bytes in
            intern(bytes)
            expandedBytes += bytes.count + 1
        }
        if count.isMultiple(of: 4096) && folded.count + 4 * (slots.count + foldedStarts.count) >= expandedBytes {
            restoreFlatLayout()
        }
    }

    @inline(never)
    private mutating func countExpandedBytes() {
        for ordinal in foldedIDs { expandedBytes += ordinalRange(Int(ordinal)).count + 1 }
    }

    /// Try bounded prefixes so unique crawls pay no per-name hashing cost after sampling.
    /// After 65,536 entries a flat layout stays flat even if later names repeat.
    /// Decoding skips past checkpoints already reached by the stored snapshot.
    /// Include the append table in the break-even calculation. The entry-to-ordinal
    /// column replaces the old per-entry offsets.
    private mutating func considerSharing() {
        sampleAt = count < 65536 ? count * 4 : .max
        // Require the latest window to meet the same 50% repetition threshold
        // before spending time rebuilding a larger prefix.
        // Occupied buckets give a lower bound on distinct names. Collisions
        // can only trigger a full comparison, never a false merge.
        var buckets = [UInt64](repeating: 0, count: 256)
        var occupied = 0
        for i in (count - 4096)..<count {
            let hash = hashOrdinal(i)
            let word = (hash >> 6) & 255
            let mask = UInt64(1) << (hash & 63)
            if buckets[word] & mask == 0 {
                buckets[word] |= mask
                occupied += 1
                if occupied > 2048 { return }
            }
        }
        var candidate = NameIndex()
        candidate.foldedIDs.reserveCapacity(count)
        for i in 0..<count {
            let range = ordinalRange(i)
            folded.withUnsafeBufferPointer { candidate.intern(UnsafeBufferPointer(rebasing: $0[range])) }
            if candidate.foldedStarts.count * 2 > count { return }
        }
        let cost = candidate.folded.count + 4 * (candidate.slots.count + candidate.foldedStarts.count)
        guard cost < folded.count else { return }
        expandedBytes = folded.count
        // The crawler already reserved an entry column. Reuse it for IDs
        // instead of allocating another full-size buffer during conversion.
        foldedStarts.removeAll(keepingCapacity: true)
        foldedStarts.append(contentsOf: candidate.foldedIDs)
        foldedIDs = foldedStarts
        folded = candidate.folded
        foldedStarts = candidate.foldedStarts
        slots = candidate.slots
    }

    /// A duplicate-heavy prefix can be followed by a long run of unique names.
    /// Switch back once if the extra columns consume the measured savings.
    private mutating func restoreFlatLayout() {
        guard expandedBytes + names.count < Int(UInt32.max) - 2 else { return }
        var arena = [UInt8](), starts = [UInt32]()
        arena.reserveCapacity(expandedBytes)
        starts.reserveCapacity(count)
        for id in foldedIDs {
            starts.append(UInt32(arena.count))
            arena.append(contentsOf: folded[ordinalRange(Int(id))])
            arena.append(0)
        }
        folded = arena
        foldedStarts = starts
        slots = []
        foldedIDs = []
        sampleAt = .max
    }

    // Mix whole words for the append table. The overlapping final load stays
    // inside the name. A slot is only a hint, equality always checks every byte.
    @inline(__always)
    private static func hash(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        let raw = UnsafeRawBufferPointer(bytes)
        let multiplier: UInt64 = 0x9E3779B185EBCA87
        var h = UInt64(raw.count)
        if raw.count >= 8 {
            var offset = 0
            while offset < raw.count - 8 {
                h = (h ^ raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) &* multiplier
                offset += 8
            }
            h ^= raw.loadUnaligned(fromByteOffset: raw.count - 8, as: UInt64.self)
        } else {
            for byte in bytes { h = (h << 8) | UInt64(byte) }
        }
        h = (h ^ (h >> 32)) &* multiplier
        return Int(truncatingIfNeeded: h ^ (h >> 32))
    }

    private func hashOrdinal(_ id: Int) -> Int {
        let range = ordinalRange(id)
        return folded.withUnsafeBufferPointer { Self.hash(UnsafeBufferPointer(rebasing: $0[range])) }
    }

    private mutating func growSlots() {
        var capacity = max(16, slots.count * 2)
        while capacity * 2 < (foldedStarts.count + 1) * 3 { capacity *= 2 }
        slots = Array(repeating: UInt32.max, count: capacity)
        for i in foldedStarts.indices {
            var j = hashOrdinal(i) & (capacity - 1)
            while slots[j] != .max { j = (j + 1) & (capacity - 1) }
            slots[j] = UInt32(i)
        }
    }

    @inline(__always)
    private mutating func intern(_ bytes: UnsafeBufferPointer<UInt8>) {
        if (foldedStarts.count + 1) * 3 > slots.count * 2 { growSlots() }
        var slot = Self.hash(bytes) & (slots.count - 1)
        while slots[slot] != .max {
            let ordinal = slots[slot]
            let range = ordinalRange(Int(ordinal))
            if range.count == bytes.count
                && (bytes.isEmpty
                    || folded.withUnsafeBytes { arena in
                        memcmp(arena.baseAddress! + range.lowerBound, bytes.baseAddress!, bytes.count) == 0
                    })
            {
                foldedIDs.append(ordinal)
                return
            }
            slot = (slot + 1) & (slots.count - 1)
        }
        let ordinal = UInt32(foldedStarts.count)
        slots[slot] = ordinal
        foldedIDs.append(ordinal)
        foldedStarts.append(UInt32(folded.count))
        folded.append(contentsOf: bytes)
        folded.append(0)
    }

    // MARK: Reading

    func foldedRange(_ id: Int) -> Range<Int> {
        ordinalRange(foldedIDs.isEmpty ? id : Int(foldedIDs[id]))
    }

    private func ordinalRange(_ id: Int) -> Range<Int> {
        let s = Int(foldedStarts[id])
        return s..<(id + 1 < foldedStarts.count ? Int(foldedStarts[id + 1]) - 1 : folded.count - 1)
    }

    /// The name as written (a root's: its whole path).
    func storedName(_ id: Int) -> String {
        let s = nameStarts[id]
        guard s != Self.sameAsFolded else { return String(decoding: folded[foldedRange(id)], as: UTF8.self) }
        var e = Int(s)
        while names[e] != 0 { e += 1 }
        return String(decoding: names[Int(s)..<e], as: UTF8.self)
    }

    public func name(_ id: Int) -> String {
        let value = storedName(id)
        return parents[id] == Self.noParent && value.hasPrefix("/") ? (value as NSString).lastPathComponent : value
    }

    public func isDirectory(_ id: Int) -> Bool { flags[id] & Flag.directory != 0 }
    public func isSymlink(_ id: Int) -> Bool { flags[id] & Flag.symlink != 0 }
    public func size(_ id: Int) -> Int64 { sizes[id] }
    public func modified(_ id: Int) -> Double { Double(mtimes[id]) }

    public func path(_ id: Int) -> String {
        var parts: [String] = []
        var next = UInt32(id)
        repeat {
            parts.append(storedName(Int(next)))
            next = parents[Int(next)]
        } while next != Self.noParent
        return parts.reversed().joined(separator: "/").replacingOccurrences(of: "//", with: "/")
    }

    /// The entry at `path` (a root's path or below one), if indexed.
    public func id(of path: String) -> Int? {
        if let known = lookups.get(path) { return known }
        var found: Int?
        for r in roots {
            let rp = storedName(Int(r))
            guard FilePath.contains(path: path, in: rp) else { continue }
            var cur = Int(r)
            var ok = true
            for comp in path.dropFirst(rp.count).split(separator: "/") {
                let want = Array(comp.utf8)
                // Children come after their parent: scan forward for one with this name.
                var hit: Int?
                parents.withUnsafeBufferPointer { par in
                    var j = cur + 1
                    while j < par.count {
                        if par[j] == UInt32(cur), nameBytesEqual(j, want) {
                            hit = j
                            break
                        }
                        j += 1
                    }
                }
                guard let h = hit else {
                    ok = false
                    break
                }
                cur = h
            }
            if ok {
                found = cur
                break
            }
        }
        lookups.set(path, found)
        return found
    }

    private func nameBytesEqual(_ id: Int, _ want: [UInt8]) -> Bool {
        let s = nameStarts[id]
        if s == Self.sameAsFolded {
            let r = foldedRange(id)
            return r.count == want.count && folded[r].elementsEqual(want)
        }
        var e = Int(s)
        while names[e] != 0 { e += 1 }
        return e - Int(s) == want.count && names[Int(s)..<e].elementsEqual(want)
    }

    /// 1 for `id` and the entries below it (one pass forward: parents come before their children).
    func subtreeMap(_ ids: [Int]) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: count)
        guard let first = ids.min() else { return m }
        for i in ids { m[i] = 1 }
        parents.withUnsafeBufferPointer { par in
            m.withUnsafeMutableBufferPointer { mm in
                for i in (first + 1)..<max(first + 1, par.count) where mm[i] == 0 {
                    let p = par[i]
                    if p != Self.noParent && mm[Int(p)] == 1 { mm[i] = 1 }
                }
            }
        }
        return m
    }

    /// The number of entries at and below `path`.
    public func countUnderPath(_ path: String) -> Int {
        guard let id = id(of: path) else { return 0 }
        return contiguousSubtreeCount(id) ?? subtreeMap([id]).reduce(0) { $0 + Int($1) }
    }

    /// The entries at and below `id` when they are one run of ids starting at it (a crawl adds each subtree that
    /// way), else nil. Index updates ask this for every changed folder: a map of the whole table each time was
    /// megabytes allocated and thrown away per folder.
    func contiguousSubtreeCount(_ id: Int) -> Int? {
        parents.withUnsafeBufferPointer { par in
            var end = id + 1
            while end < par.count, par[end] != Self.noParent, Int(par[end]) >= id { end += 1 }
            // Nothing after the run may hang below it (parents always come before their children).
            for j in end..<par.count where par[j] != Self.noParent && Int(par[j]) >= id && Int(par[j]) < end { return nil }
            return end - id
        }
    }

    // MARK: Content

    /// Gets the content index ready for queries (after a crawl, off the query path).
    public func prepareContent() { content.prepare() }

    // Sparse column, populated only for complete body postings. All fields
    // are fixed-width integers, with no padding or reference storage.
    package struct BodyStamp: Equatable, Sendable {
        package let inode: UInt64
        let device, generation, size, mode, flags: Int64
        let modified, modifiedNS, changed, changedNS, born, bornNS: Int64

        package init(_ info: stat) {
            inode = info.st_ino
            device = Int64(info.st_dev)
            generation = Int64(info.st_gen)
            size = info.st_size
            mode = Int64(info.st_mode)
            flags = Int64(info.st_flags)
            modified = Int64(info.st_mtimespec.tv_sec)
            modifiedNS = Int64(info.st_mtimespec.tv_nsec)
            changed = Int64(info.st_ctimespec.tv_sec)
            changedNS = Int64(info.st_ctimespec.tv_nsec)
            born = Int64(info.st_birthtimespec.tv_sec)
            bornNS = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    // At most about 6.5 MiB of file versions per table, even for empty files.
    package static let bodyRecordLimit = 65_536
    package struct BodyRecord: Sendable {
        package let id: Int
        package let stamp: BodyStamp
    }

    package private(set) var bodies = [BodyRecord]()
    package mutating func recordBody(_ id: UInt32, stamp: BodyStamp) {
        bodies.append(BodyRecord(id: Int(id), stamp: stamp))
    }

    private var bodyBytes: Int { bodies.isEmpty ? 0 : 8 + bodies.count * MemoryLayout<BodyRecord>.stride }

    package func bodyCandidates(_ text: String) -> Set<UInt32>? {
        content.candidates(Array(IndexQuery.fold(text).utf8)).map { Set($0) }
    }

    public func hasIndexedContent(_ id: Int) -> Bool { flags[id] & Flag.content != 0 }

    /// Files (not folders or links) in `scope` that may contain `text`: those whose indexed text has all its
    /// trigrams, and every file whose text isn't indexed (it must be read to know).
    public func contentCandidates(_ text: String, scope: String, cancelled: () -> Bool = { false }) -> [Int] {
        guard !cancelled() else { return [] }
        let indexed = content.candidates(Array(IndexQuery.fold(text).utf8))
        let inScope = scopeMap(scope)
        var result: [Int] = []
        var hits = indexed.map { $0.filter { Int($0) < count } }?.makeIterator()
        var nextHit = hits?.next()
        for i in 0..<count {
            if i & 4095 == 0 && cancelled() { return [] }
            let f = flags[i]
            if f & (Flag.directory | Flag.symlink) != 0 { continue }
            if let m = inScope, m[i] == 0 { continue }
            if f & Flag.content == 0 || indexed == nil {
                result.append(i)
                continue
            }
            while let h = nextHit, Int(h) < i { nextHit = hits?.next() }
            if let h = nextHit, Int(h) == i { result.append(i) }
        }
        return result
    }

    /// nil: everything is in scope; else 1 for the entries below `scope` (the scope's own entry included).
    func scopeMap(_ scope: String?) -> [UInt8]? {
        guard let scope else { return nil }
        // A scope above every root: all of it.
        if roots.allSatisfy({ FilePath.contains(path: storedName(Int($0)), in: scope) }) { return nil }
        guard let id = id(of: scope) else { return [UInt8](repeating: 0, count: count) }
        return subtreeMap([id])
    }

    // MARK: Saving

    public enum Corrupt: Error { case snapshot }
    private static let magic = Array("PORPIDX2".utf8)

    // PORPIDX3 shares only the folded arena. Its first-use ordered ordinals
    // replace entry offsets, followed by one offset per distinct name. Original
    // spellings and postings still use entry IDs. Older readers reject this magic.
    private static let sharedMagic = Array("PORPIDX3".utf8)

    static func put<T>(_ v: T, _ d: inout Data) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }

    static func take<T>(_: T.Type, _ d: Data, _ at: inout Int) throws -> T {
        let n = MemoryLayout<T>.size
        guard at >= d.startIndex, d.endIndex - at >= n else { throw Corrupt.snapshot }
        defer { at += n }
        let value = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at - d.startIndex, as: T.self) }
        // All scalar reads, including content headers, are lengths converted to Int.
        if let length = value as? UInt64, length > UInt64(Int.max) { throw Corrupt.snapshot }
        return value
    }

    static func take<T>(_: T.Type, _ count: Int, _ d: Data, _ at: inout Int) throws -> [T] {
        let n = MemoryLayout<T>.stride * count
        guard count >= 0, at >= d.startIndex, d.endIndex - at >= n else { throw Corrupt.snapshot }
        defer { at += n }
        return [T](unsafeUninitializedCapacity: count) { buf, done in
            if n > 0 { d.withUnsafeBytes { src in _ = memcpy(buf.baseAddress!, src.baseAddress! + (at - d.startIndex), n) } }
            done = count
        }
    }

    /// Flat snapshots retain PORPIDX2. PORPIDX3 adds the ordinal count and entry IDs after parents.
    public func encoded() -> Data {
        var d = Data()
        d.reserveCapacity(encodedSize)
        encode { d.append(contentsOf: $0) }
        return d
    }

    /// Writes what `encoded` returns to `url` (atomically) a column at a time: a snapshot of a big tree is tens of
    /// megabytes, too much to assemble in memory first.
    public func write(to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            var failure: Error?
            encode { bytes in
                guard failure == nil, bytes.count > 0 else { return }
                let chunk = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: bytes.count, deallocator: .none)
                do { try handle.write(contentsOf: chunk) } catch { failure = error }
            }
            try handle.close()
            if let failure { throw failure }
            guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Bytes `encoded` returns.
    var encodedSize: Int {
        let extra = foldedIDs.isEmpty ? 0 : 4 + foldedStarts.count * 4
        return bodyBytes + 32 + count * 25 + extra + folded.count + names.count + content.encodedSize
    }

    /// The encoding, in pieces passed to `emit` in order.
    private func encode(_ emit: (UnsafeRawBufferPointer) -> Void) {
        func put<T>(_ v: T) { withUnsafeBytes(of: v) { emit($0) } }
        (foldedIDs.isEmpty ? Self.magic : Self.sharedMagic).withUnsafeBytes(emit)
        put(UInt64(count).littleEndian)
        put(UInt64(folded.count).littleEndian)
        parents.withUnsafeBytes(emit)
        if !foldedIDs.isEmpty {
            put(UInt32(foldedStarts.count))
            foldedIDs.withUnsafeBytes(emit)
        }
        foldedStarts.withUnsafeBytes(emit)
        nameStarts.withUnsafeBytes(emit)
        sizes.withUnsafeBytes(emit)
        mtimes.withUnsafeBytes(emit)
        flags.withUnsafeBytes(emit)
        folded.withUnsafeBytes(emit)
        put(UInt64(names.count).littleEndian)
        names.withUnsafeBytes(emit)
        content.encode(emit)
        if !bodies.isEmpty {
            put(UInt64(bodies.count).littleEndian)
            bodies.withUnsafeBytes(emit)
        }
    }

    /// Data may be memory mapped. Every offset and parent is checked before the scanner may use it.
    public init(encoded data: Data) throws {
        var at = data.startIndex
        let shared = data.prefix(8).elementsEqual(Self.sharedMagic)
        guard data.count >= 24, shared || data.prefix(8).elementsEqual(Self.magic) else { throw Corrupt.snapshot }
        at += 8
        let n = Int(UInt64(littleEndian: try Self.take(UInt64.self, data, &at)))
        let fb = Int(UInt64(littleEndian: try Self.take(UInt64.self, data, &at)))
        guard n >= 0, n < Int(UInt32.max), fb >= 0, fb <= data.count else { throw Corrupt.snapshot }
        parents = try Self.take(UInt32.self, n, data, &at)
        var distinct = n
        if shared {
            distinct = Int(try Self.take(UInt32.self, data, &at))
            guard distinct > 0, distinct < n else { throw Corrupt.snapshot }
            foldedIDs = try Self.take(UInt32.self, n, data, &at)
            var seen = 0
            for id in foldedIDs {
                guard Int(id) <= seen, Int(id) < distinct else { throw Corrupt.snapshot }
                if Int(id) == seen { seen += 1 }
            }
            guard seen == distinct else { throw Corrupt.snapshot }
        }
        foldedStarts = try Self.take(UInt32.self, distinct, data, &at)
        nameStarts = try Self.take(UInt32.self, n, data, &at)
        sizes = try Self.take(Int64.self, n, data, &at)
        mtimes = try Self.take(UInt32.self, n, data, &at)
        flags = try Self.take(UInt8.self, n, data, &at)
        folded = try Self.take(UInt8.self, fb, data, &at)
        let nb = Int(UInt64(littleEndian: try Self.take(UInt64.self, data, &at)))
        guard nb >= 0, nb <= data.endIndex - at else { throw Corrupt.snapshot }
        names = try Self.take(UInt8.self, nb, data, &at)
        content = try ContentIndex.decode(data, at: &at, ids: n)
        if at < data.endIndex {
            let records = Int(try Self.take(UInt64.self, data, &at))
            guard records > 0, records <= n, records <= Self.bodyRecordLimit else { throw Corrupt.snapshot }
            bodies = try Self.take(BodyRecord.self, records, data, &at)
            var previous = -1
            for record in bodies {
                guard record.id > previous, record.id < n, hasIndexedContent(record.id) else { throw Corrupt.snapshot }
                previous = record.id
            }
        }
        guard at == data.endIndex else { throw Corrupt.snapshot }
        guard fb + nb < Int(UInt32.max), n > 0 || fb == 0 else { throw Corrupt.snapshot }
        // Walk each arena once. Never search beyond the supplied snapshot.
        func nextOffset(_ arena: UnsafeRawBufferPointer, _ offset: Int) throws -> Int {
            guard offset < arena.count, let base = arena.baseAddress,
                let end = memchr(base + offset, 0, arena.count - offset)
            else { throw Corrupt.snapshot }
            return UnsafeRawPointer(end) - base + 1
        }
        try folded.withUnsafeBytes { arena in
            var offset = 0
            for start in foldedStarts {
                guard Int(start) == offset else { throw Corrupt.snapshot }
                offset = try nextOffset(arena, offset)
            }
            guard offset == fb else { throw Corrupt.snapshot }
        }
        try names.withUnsafeBytes { arena in
            var offset = 0
            for i in 0..<n {
                let p = parents[i]
                guard p == Self.noParent || Int(p) < i else { throw Corrupt.snapshot }
                if nameStarts[i] != Self.sameAsFolded {
                    guard Int(nameStarts[i]) == offset else { throw Corrupt.snapshot }
                    offset = try nextOffset(arena, offset)
                } else if p == Self.noParent {
                    throw Corrupt.snapshot
                }
                if p == Self.noParent { roots.append(UInt32(i)) }
            }
            guard offset == nb else { throw Corrupt.snapshot }
        }
        while sampleAt <= n { sampleAt = sampleAt < 65536 ? sampleAt * 4 : .max }
    }
}

/// Paths looked up in one snapshot. A class, so a search (which doesn't change the snapshot) can remember them.
final class LookupCache: @unchecked Sendable {
    // Swift String keys conflate canonically equivalent spellings. Path component
    // lookup compares exact bytes, so cache hits must do the same.
    private var known: [[UInt8]: Int?] = [:]
    private let lock = NSLock()
    func get(_ path: String) -> Int?? { lock.withLock { known[Array(path.utf8)] } }
    func set(_ path: String, _ id: Int?) {
        lock.withLock {
            if known.count > 4096 { known = [:] }; known[Array(path.utf8)] = id
        }
    }
    // Called only under exclusive mutation after checking unique ownership.
    func clearUnique() {
        if !known.isEmpty { known = [:] }
    }
}

extension ContentIndex {
    /// An independent copy (a snapshot that is changed after being copied).
    func copy() -> ContentIndex {
        var d = Data()
        encode(into: &d)
        var at = d.startIndex
        return (try? ContentIndex.decode(d, at: &at, ids: Int.max)) ?? ContentIndex()
    }
}

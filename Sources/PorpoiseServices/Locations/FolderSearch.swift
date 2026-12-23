import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import Synchronization

/// Searches local names directly and streams fd candidates for content and external searches.
/// Names and bounded content matches stream in batches from a worker thread.
final class FolderSearch: @unchecked Sendable {
    struct Tools {
        let fd: String
        // An explicitly supplied command may implement its own streaming
        // protocol. Only opt into direct traversal for local name searches.
        var nativeNames = false
        static let native = Tools(fd: "", nativeNames: true)
    }

    /// The tools in Contents/Helpers (fetched by scripts/fetch-search-tools.sh). Only those: other versions on the
    /// PATH might take other options. Without them the search walks the folders itself.
    static var tools: Tools? {
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
        let fd = helpers.appendingPathComponent("fd").path
        guard FileManager.default.isExecutableFile(atPath: fd) else { return nil }
        return Tools(fd: fd, nativeNames: true)
    }

    /// How often found items are handed over while the search runs: often at first, so the first results show at
    /// once, then less often, as each batch makes the view sort and lay out everything found so far again.
    static func batchInterval(found: Int) -> TimeInterval { found < 300 ? 0.12 : found < 2000 ? 0.3 : 0.6 }

    private let spec: SearchSpec
    private let scope: URL
    private let limit: Int
    private let exclusions: [String]
    private let tools: Tools
    private let candidates: FolderSearchCandidates
    private let update: ([FileItem], [URL: String], Bool) -> Void

    private let lock = NSLock()
    private var process: Process?
    private var found: [FileItem] = []
    /// The first line containing the text, for each file found by its contents.
    private var snippets: [URL: String] = [:]
    private var flushPending = false
    /// Completion or fallback is terminal: a previously scheduled batch must not restart progress.
    private var completed = false
    /// Folders known to be packages (or not), so each is asked once.
    private var isPackage: [String: Bool] = [:]
    /// Parent-directory policy for physical content reads. Resolve each shared parent once, before opening text.
    private var contentPackages: [String: Bool] = [:]
    /// The scope's real path, resolved once, off the main thread (it was resolved again for every path fd printed).
    private var canonicalScope: String?
    private var stopped = false
    private var supplement: SearchIndex.Supplement?
    private var invalidNames = false
    var hasInvalidNames: Bool { lock.withLock { invalidNames } }
    private var truncated = false
    // Unlike reaching the result limit, a partial listing must not stop sibling readers.
    private var incompleteListing = false
    var isTruncated: Bool { lock.withLock { truncated || incompleteListing } }
    /// A tool couldn't start, or was killed: what it would have found is missing, so the search isn't over.
    private var failed = false
    /// Instead of the last update when a tool failed (the caller searches some other way).
    var onFailure: (() -> Void)?

    /// `update(items, snippets, done)` runs on the main queue with everything found so far, and for the files found
    /// by their contents only (not their names), the line that contains the text.
    init(
        spec: SearchSpec, scope: URL, limit: Int, tools: Tools, exclusions: [String] = [], update: @escaping ([FileItem], [URL: String], Bool) -> Void
    ) {
        self.spec = spec; self.scope = scope; self.limit = limit; self.tools = tools; self.update = update
        self.exclusions = exclusions
        candidates = FolderSearchCandidates(spec: spec)
    }

    /// fd may reject ASCII basenames using a required term, but keeps every Unicode basename. The shared
    /// folded/operator predicate still runs before the result limit; content search discovers all paths.
    var command: [String] {
        var args = [tools.fd, "--hidden", "--no-ignore", "--absolute-path", "--print0"]
        if !spec.contents {
            args += ["--max-buffer-time", "0"]
            // fd interprets exclusions as globs relative to its working directory.
            // Anchor literal paths so a sibling with the same basename stays searchable.
            // candidate() still covers aliases and paths unsafe to express as globs.
            let root = scope.path
            for path in exclusions where path != root && FilePath.contains(path: path, in: root) {
                let pattern = String(path.dropFirst(root == "/" ? 0 : root.count))
                guard !pattern.hasSuffix(" "), !pattern.contains(where: { "*?[]{}\\\r\n".contains($0) }) else { continue }
                args += ["--exclude", pattern]
            }
        }
        if candidates.discoversFullPath { args.append("--full-path") }
        return args + ["--", candidates.discoveryPattern, scope.path]
    }

    #if PORPOISE_TEST_HOOKS
    var beforeFolderLoad: (@Sendable () -> Void)?
    var simulateReadError: (@Sendable (String) -> Bool)?
    #endif

    // Seed the same result budget and streaming batches with covered rows.
    // Filter at the home listing so the missing folders themselves can match
    // and symlinks are treated exactly like any other directory entry.
    func restrictToChildren(_ supplement: SearchIndex.Supplement, initial: [FileItem]) {
        self.supplement = supplement
        found = initial
    }

    func start() {
        if tools.nativeNames && !spec.contents {
            DispatchQueue.global(qos: .userInteractive).async { [self] in
                walkNames()
                if let delivery { delivery.submit { [self] in finish() } } else { DispatchQueue.main.async { [self] in finish() } }
            }
            return
        }
        // Launch and drain the single fd stream on the same thread. This keeps
        // blocking pipe reads off the shared pool and avoids a second handoff.
        let worker = Thread { [self] in launch() }
        worker.qualityOfService = spec.contents ? .utility : .userInitiated
        worker.start()
    }

    // Readers poll independently of the lock used to publish results. This
    // flag only stops work. The terminal state is still read under lock.
    private let endWalk = Atomic<Bool>(false)
    private var finishedReading: Bool { endWalk.load(ordering: .relaxed) }

    // Reject ASCII misses directly in the directory buffer. Unicode names
    // always reach the shared matcher, including composed and accented names.
    private static func possible(_ bytes: UnsafeBufferPointer<UInt8>, term: [UInt8]) -> Bool {
        guard let first = term.first else { return true }
        for i in bytes.indices {
            let b = bytes[i]
            if b >= 128 { return true }
            guard ((65...90).contains(b) ? b + 32 : b) == first, bytes.count - i >= term.count else { continue }
            if term.indices.dropFirst().allSatisfy({ j in
                let c = bytes[i + j]
                return ((65...90).contains(c) ? c + 32 : c) == term[j]
            }) {
                return true
            }
        }
        return false
    }

    // A leaf can only disprove a match. Keep no names or results, just the
    // ASCII bytes seen in a complete listing. Collisions and Unicode cause
    // extra scans. Always reopen with no-follow and validate before reuse.
    final class Leaves: @unchecked Sendable {
        struct Stamp: Hashable {
            let device: dev_t
            let inode: ino_t
            let modified, changed, created: timespec

            init?(_ fd: Int32, device: dev_t) {
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_dev == device else { return nil }
                self.device = device
                inode = info.st_ino
                modified = info.st_mtimespec
                changed = info.st_ctimespec
                created = info.st_birthtimespec
            }

            static func == (a: Self, b: Self) -> Bool {
                a.device == b.device && a.inode == b.inode && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
                    && a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec && a.created.tv_sec == b.created.tv_sec
                    && a.created.tv_nsec == b.created.tv_nsec
            }

            func hash(into hasher: inout Hasher) {
                hasher.combine(device)
                hasher.combine(inode)
                hasher.combine(modified.tv_nsec)
            }
        }

        private let lock = NSLock()
        private var masks = [Stamp: UInt64]()

        var hasHints: Bool { lock.withLock { !masks.isEmpty } }

        func misses(_ stamp: Stamp, required: UInt64, eligible: Bool) -> Bool {
            guard let mask = lock.withLock({ masks[stamp] }) else { return false }
            return !eligible || mask & required != required
        }

        typealias Hint = (stamp: Stamp, mask: UInt64)

        func save(_ hints: [Hint]) {
            guard !hints.isEmpty else { return }
            lock.withLock {
                for hint in hints {
                    guard masks.count < 4096 else { break }
                    masks[hint.stamp] = hint.mask
                }
            }
        }
    }

    var session: SearchRunner.FolderSession?
    private var leaves: Leaves? { session?.leaves }
    var delivery: SearchRunner.EditDelivery?

    private struct Filter: Sendable {
        // A non-ASCII byte must pass every prefilter so the full matcher
        // can apply Unicode folding. ASCII collisions only add candidates.
        static let byteMasks: [UInt64] = (0...255).map { byte in
            if byte >= 128 { return .max }
            return 1 &<< ((65...90).contains(byte) ? byte + 32 : byte)
        }

        let needle: [UInt8]
        let pathTerm: String?
        let ancestors: [String]
        let ancestorBytes: [[UInt8]]
        let device: dev_t?
        let checkHints: Bool

        init(_ query: IndexQuery, root: String, leaves: Leaves?) {
            let term = query.terms.filter { $0.utf8.allSatisfy { $0 < 128 } }
                .max { $0.utf8.count < $1.utf8.count }
            needle = Array((term ?? "").utf8)
            pathTerm = query.paths.filter { !$0.contains("/") && $0.utf8.allSatisfy { $0 < 128 } }
                .max { $0.utf8.count < $1.utf8.count }
            ancestors = query.paths.filter { $0.hasSuffix("/") }
            ancestorBytes = ancestors.map { Array($0.utf8) }
            // Only reuse listings on local APFS with nanosecond timestamps.
            var fs = statfs(), info = stat()
            // A fresh walk only populates hints. Avoid contending with the
            // other readers to look up each directory before its first visit.
            checkHints = leaves?.hasHints == true
            if leaves != nil, statfs(root, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
                withUnsafeBytes(of: &fs.f_fstypename, { $0.prefix(5).elementsEqual(Array("apfs".utf8) + [0]) }),
                stat(root, &info) == 0
            {
                device = info.st_dev
            } else {
                device = nil
            }
        }
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    // Bound speculative metadata reads across the whole traversal, so
    // readers can keep listing even when the first hits need package checks.
    private let previews = DispatchGroup()
    private let previewSlots = Atomic<Int>(4)

    private func walkNames() {
        defer { previews.wait() }
        let root = scopePath()
        let filter = Filter(spec.query, root: root, leaves: leaves)
        // Walk from a stable descriptor. Use a separate stream for the root
        // listing since fdopendir takes ownership of its descriptor.
        let base = open(root, Self.directoryFlags)
        guard base >= 0 else {
            lock.withLock { failed = true }
            return
        }
        defer { close(base) }
        let readers = DispatchGroup()
        defer { readers.wait() }
        guard
            let branches = scan(
                root, fd: openat(base, ".", Self.directoryFlags), filter: filter,
                rootListing: true, save: { leaves?.save([$0]) })
        else {
            lock.withLock { failed = true }
            return
        }
        let ordered = branches.sorted { $0.utf8.count < $1.utf8.count }
        // Overlap opens and short directory reads. Once we encounter a
        // multi-batch cold listing, shrink the pool at branch boundaries
        // to limit APFS metadata contention. Warm leaf checks stay cheap.
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let cold = filter.device != nil && !filter.checkHints
        let width = min(cores, cold ? 8 : 10)
        let workers = min(ordered.count, width)
        guard workers > 0 else { return }
        let pending = Branches(ordered, workers: workers, delivery: cold ? delivery : nil)
        let prefixBytes = root == "/" ? 1 : root.utf8.count + 1
        // Join readers before closing the base descriptor. Metadata
        // previews use absolute paths and are joined before completion.
        for worker in 1..<workers {
            DispatchQueue.global(qos: .userInteractive).async(group: readers) { [self] in
                drain(
                    pending, base: base, prefixBytes: prefixBytes, filter: filter,
                    extra: cold && worker >= 4)
            }
        }
        drain(pending, base: base, prefixBytes: prefixBytes, filter: filter)
    }

    private final class Branches: Sendable {
        private let next = Atomic<Int>(0)
        private let paths: [String]
        private let delivery: SearchRunner.EditDelivery?
        private let progressIndex: Int
        let wide = Atomic<Bool>(false)

        init(_ paths: [String], workers: Int, delivery: SearchRunner.EditDelivery?) {
            self.paths = paths
            self.delivery = delivery
            // Each other reader can still own one unfinished branch.
            progressIndex = (paths.count + 1) / 2 + workers - 1
        }
        func take() -> String? {
            let index = next.wrappingAdd(1, ordering: .relaxed).oldValue
            guard index < paths.count else { return nil }
            if index == progressIndex && !wide.load(ordering: .relaxed) {
                delivery?.passedHalfway()
            }
            return paths[index]
        }
    }

    private func drain(_ pending: Branches, base: Int32, prefixBytes: Int, filter: Filter, extra: Bool = false) {
        var stack = [String]()
        // Cold readers mostly encounter leaves. Publish a bounded batch
        // per worker instead of taking the session lock at every EOF.
        var hints = [Leaves.Hint]()
        defer { leaves?.save(hints) }
        while !finishedReading {
            // Descendants are private to this worker. Finish them before
            // retiring, leaving only unclaimed branches for other readers.
            if extra && stack.isEmpty && pending.wide.load(ordering: .relaxed) { return }
            guard let path = stack.popLast() ?? pending.take() else { return }
            // All paths here were built by appending dirent components to
            // the same prefix. Keep no-follow protection on every component.
            let fd = path.withCString { openat(base, $0 + prefixBytes, Self.directoryFlags) }
            guard fd >= 0 else {
                // Inaccessible or vanished children are ordinary walk misses.
                // Resource exhaustion must not silently truncate the walk.
                if errno == EMFILE || errno == ENFILE {
                    lock.withLock { failed = true }
                    endWalk.store(true, ordering: .relaxed)
                }
                continue
            }
            let children = scan(path, fd: fd, filter: filter, branches: pending) { hint in
                hints.append(hint)
                if hints.count == 32 {
                    leaves?.save(hints)
                    hints.removeAll(keepingCapacity: true)
                }
            }
            // A failed child listing is local to that branch. Keep results
            // already delivered and continue draining its siblings.
            guard let children else {
                lock.withLock { incompleteListing = true }
                continue
            }
            if !children.isEmpty { stack.append(contentsOf: children) }
        }
    }

    private func scan(
        _ directory: String, fd: Int32, filter: Filter,
        rootListing: Bool = false, branches: Branches? = nil, save: (Leaves.Hint) -> Void
    ) -> [String]? {
        guard fd >= 0 else { return nil }
        #if PORPOISE_TEST_HOOKS
        if simulateReadError?(directory) == true { close(fd); return nil }
        #endif
        let only = rootListing ? supplement?.folders : nil
        let prefix = directory == "/" ? directory : directory + "/"
        // An ancestor ending in "/" cannot be supplied by a basename.
        // Avoid allocating a folded path for every ASCII directory.
        let eligible: Bool
        if filter.ancestors.isEmpty {
            eligible = true
        } else if prefix.utf8.allSatisfy({ $0 < 128 }),
            let match = prefix.utf8.withContiguousStorageIfAvailable({ bytes in
                filter.ancestorBytes.allSatisfy { Self.possible(bytes, term: $0) }
            })
        {
            eligible = match
        } else {
            let parent = IndexQuery.fold(prefix)
            eligible = filter.ancestors.allSatisfy { parent.contains($0) }
        }
        // While typing a path component, it must occur either in the
        // directory or in the basename. Check the directory once so misses
        // don't require constructing and folding every full file path.
        var needle = filter.needle
        if eligible, let term = filter.pathTerm, term.utf8.count > needle.count,
            !IndexQuery.fold(prefix).contains(term)
        {
            needle = Array(term.utf8)
        }
        let byteMasks = Filter.byteMasks
        let required = needle.reduce(UInt64(0)) { $0 | byteMasks[Int($1)] }
        let stamp = filter.device.flatMap { Leaves.Stamp(fd, device: $0) }
        if filter.checkHints, let stamp, leaves?.misses(stamp, required: required, eligible: eligible) == true {
            close(fd)
            return []
        }
        var leaf = stamp != nil
        // When an ancestor constraint rules out this directory's files,
        // only its subdirectories matter. Remember a verified leaf but make
        // no claim about its bytes if a later edit removes that constraint.
        var mask: UInt64 = eligible ? 0 : .max
        var children = [String]()
        // Keep the common file miss in the reader loop. Only candidates
        // and possible branches need to allocate paths or load metadata.
        func visit(_ bytes: UnsafeBufferPointer<UInt8>, type: Int32, mayDescend: Bool) {
            let possible = eligible && Self.possible(bytes, term: needle)
            guard mayDescend || possible else { return }
            guard let name = String(bytes: bytes, encoding: .utf8) else {
                // A replacement character could point at a different file.
                // Report the limitation instead of opening a lossy spelling.
                lock.withLock { invalidNames = true }
                return
            }
            let path = prefix + name
            if let only, !only.contains(path) { return }
            if supplement?.skips(path) == true { return }
            if mayDescend {
                var info = stat()
                if type == DT_DIR || (lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR) {
                    if exclusions.contains(where: { FilePath.contains(path: path, in: $0) }) { return }
                    children.append(path)
                    if spec.query.directory == false { return }
                }
            }
            guard possible, !finishedReading else { return }
            if previewSlots.load(ordering: .relaxed) > 0,
                previewSlots.wrappingSubtract(1, ordering: .relaxed).oldValue > 0
            {
                DispatchQueue.global(qos: .userInteractive).async(group: previews) { [self] in
                    if !finishedReading { loadName(path) }
                }
            } else {
                loadName(path)
            }
        }

        // A directory stream already provides name and type. In particular,
        // avoid asking APFS to assemble a vnode attribute record for every
        // file on the first edit, before any leaf hints are available.
        guard let stream = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(stream) }
        var visited = 0
        while visited & 127 != 0 || !finishedReading {
            errno = 0
            guard let entry = readdir(stream) else {
                // Only an actual EOF permits a negative hint. Keep discovered
                // children on a branch error, and retry a failed root via fallback.
                if errno != 0 {
                    if rootListing { return nil }
                    lock.withLock { incompleteListing = true }
                    return children
                }
                if leaf, let stamp, Leaves.Stamp(dirfd(stream), device: stamp.device) == stamp {
                    save((stamp, mask))
                }
                break
            }
            visited += 1
            if visited == 128 { branches?.wide.store(true, ordering: .relaxed) }
            let type = Int32(entry.pointee.d_type)
            let mayDescend = type == DT_DIR || type == DT_UNKNOWN
            if !eligible && !mayDescend { continue }
            let count = Int(entry.pointee.d_namlen)
            guard count > 0 else { continue }
            withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                let bytes = UnsafeBufferPointer(start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: count)
                if mayDescend {
                    if count <= 2 && bytes[0] == 46 && bytes[count - 1] == 46 { return }
                    leaf = false
                } else if leaf && mask != .max {
                    // Compute this entry's necessary condition and the
                    // directory hint for the next edit in one byte pass.
                    var present: UInt64 = 0
                    for byte in bytes { present |= byteMasks[Int(byte)] }
                    mask |= present
                    if present & required != required { return }
                }
                visit(bytes, type: type, mayDescend: mayDescend)
            }
        }
        return children
    }

    private func loadName(_ path: String) {
        if let item = autoreleasepool(invoking: { candidate(path)?.0 }) {
            record([item], lines: [:])
        }
    }

    private func launch() {
        guard !lock.withLock({ stopped }) else { return }
        let command = self.command
        let p = Process()
        p.qualityOfService = spec.contents ? .utility : .userInitiated
        p.executableURL = URL(fileURLWithPath: command[0])
        if !spec.contents && !exclusions.isEmpty { p.currentDirectoryURL = scope }
        p.arguments = Array(command.dropFirst())
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        guard !lock.withLock({ stopped }) else { return }
        do {
            try p.run()
            let cancelled = lock.withLock {
                process = p
                return stopped
            }
            if cancelled && p.isRunning { p.terminate() }
            read(out.fileHandleForReading, of: p, exited: exited)
        } catch {
            NSLog("Folder search: fd didn't start: \(error)")
            lock.withLock { failed = true }
        }
        DispatchQueue.main.async { [self] in finish() }
    }

    func stop() {
        endWalk.store(true, ordering: .relaxed)
        let active = lock.withLock {
            stopped = true
            return process
        }
        if let active, active.isRunning { active.terminate() }
    }

    /// Reads NUL-delimited paths, including names with embedded line breaks.
    private func read(_ handle: FileHandle, of process: Process, exited: DispatchSemaphore) {
        var rest = [UInt8]()
        // A pipe read should return the available records even if the writer is still traversing.
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress!, $0.count) }
            if count < 0 && errno == EINTR { continue }
            if count <= 0 {
                lock.withLock {
                    // Terminating at the limit can leave a partial record in the pipe.
                    if !stopped && !truncated && (count < 0 || !rest.isEmpty) { failed = true }
                }
                break
            }
            if lock.withLock({ stopped || truncated }) { continue }
            // Decode directly from the pipe buffer. Only a record split across
            // reads needs a copy, including when a UTF-8 scalar straddles reads.
            var bytes = buffer.prefix(count)
            var contentPaths = [String]()
            var items = [FileItem]()
            let (first, available) = lock.withLock { (found.isEmpty, limit + 1 - found.count) }
            var firstPending = first
            while let nul = bytes.firstIndex(of: 0) {
                let record = bytes[..<nul]
                bytes = bytes[bytes.index(after: nul)...]
                let path: String
                if rest.isEmpty {
                    path = String(decoding: record, as: UTF8.self)
                } else {
                    rest.append(contentsOf: record)
                    path = String(decoding: rest, as: UTF8.self)
                    rest.removeAll(keepingCapacity: true)
                }
                if spec.contents {
                    contentPaths.append(path)
                    continue
                }
                if lock.withLock({ stopped || truncated }) { break }
                guard let item = autoreleasepool(invoking: { candidate(path)?.0 }) else { continue }
                // Publish before decoding the rest of a potentially large read.
                if firstPending {
                    self.record([item], lines: [:])
                    firstPending = false
                } else {
                    items.append(item)
                    if items.count >= available { break }
                }
            }
            rest.append(contentsOf: bytes)
            if !contentPaths.isEmpty { autoreleasepool { addChunk(contentPaths) } }
            if !items.isEmpty { record(items, lines: [:]) }
        }
        try? handle.close()
        // EOF and exit can arrive in either order. Avoid polling a thread's run loop.
        exited.wait()
        lock.withLock {
            // A failed command can still have emitted complete records before exiting.
            if process.terminationStatus != 0 && !stopped && !truncated {
                NSLog("Folder search: \(process.executableURL?.lastPathComponent ?? "tool") exited with status \(process.terminationStatus)")
                failed = true
            }
            self.process = nil
        }
    }

    private func addChunk(_ paths: [String]) {
        // Keep at most four bounded text reads in flight. The reader participates, so this does not wait on
        // nested pool work. Each partition keeps fd order; only possible matches need display metadata.
        let workers = min(4, paths.count)
        guard workers > 0 else { return }
        var parts = Array(repeating: [(FileItem, String?)](), count: workers)
        let partsLock = NSLock()
        let available = lock.withLock { truncated ? 0 : max(0, limit + 1 - found.count) }
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let start = paths.count * worker / workers, end = paths.count * (worker + 1) / workers
            var matches: [(FileItem, String?)] = []
            for index in start..<end {
                if matches.count >= available || lock.withLock({ stopped }) { break }
                autoreleasepool {
                    if let match = candidate(paths[index]) { matches.append(match) }
                }
            }
            partsLock.withLock { parts[worker] = matches }
        }
        let matches = parts.flatMap { $0 }
        let items = matches.map { $0.0 }
        var lines: [URL: String] = [:]
        for (item, line) in matches { if let line { lines[item.url] = line } }
        record(items, lines: lines)
    }

    private func record(_ items: [FileItem], lines: [URL: String]) {
        let (schedule, full, count) = lock.withLock { () -> (Bool, Bool, Int) in
            let taken = items.prefix(max(0, limit - found.count))
            if taken.count < items.count { truncated = true }
            found.append(contentsOf: taken)
            for it in taken { if let l = lines[it.url] { snippets[it.url] = l } }
            let schedule = !flushPending && !taken.isEmpty
            if schedule { flushPending = true }
            return (schedule, truncated, found.count)
        }
        if full {
            endWalk.store(true, ordering: .relaxed)
            if let active = lock.withLock({ process }), active.isRunning { active.terminate() }
        }
        if schedule {
            if !spec.contents && count == items.count {
                if tools.nativeNames, let delivery {
                    delivery.submit(more: true) { [weak self] in self?.flush(done: false) }
                } else {
                    DispatchQueue.main.async { [weak self] in self?.flush(done: false) }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.batchInterval(found: count)) { [weak self] in self?.flush(done: false) }
            }
        }
    }

    private func candidate(_ path: String) -> (FileItem, String?)? {
        guard !path.isEmpty, !exclusions.contains(where: { FilePath.contains(path: path, in: $0) }) else { return nil }
        let nameMatches = candidates.nameMatches(path)
        guard spec.contents || (nameMatches && candidates.pathMatches(path)) else { return nil }
        #if PORPOISE_TEST_HOOKS
        beforeFolderLoad?()
        #endif
        if spec.contents && !nameMatches && contentIsInsidePackage(path) { return nil }
        let line = spec.contents && !nameMatches ? candidates.firstLine(in: path, isCancelled: { lock.withLock { stopped } }) : nil
        guard nameMatches || line != nil, !isInsidePackage(path) else { return nil }
        // Reuse validated display metadata for the first few interactive hits.
        // Broad queries should not spend two extra stats on every candidate.
        let loaded: FileItem?
        if tools.nativeNames, !spec.contents, supplement == nil, let session,
            lock.withLock({ found.count < 64 })
        {
            loaded = session.displayItem(path)
        } else {
            loaded = FileItem.load(URL(fileURLWithPath: path))
        }
        guard let item = loaded, !(spec.contents && item.isBrowsableFolder),
            spec.metadataMatches(item)
        else { return nil }
        if nameMatches { return (item, nil) }
        guard spec.contents, let line = line ?? candidates.firstLine(in: path, isCancelled: { lock.withLock { stopped } }) else { return nil }
        return (item, Self.snippet(line, around: spec.text))
    }

    /// Shared bounded text verification also gives Spotlight results their first matching line.
    static func lines(
        in paths: [String], spec: SearchSpec, cancelled: () -> Bool = { false },
        read: ((String, Int, () -> Bool) -> String?)? = nil
    ) -> [String: String] {
        var out: [String: String] = [:]
        let load = read ?? { path, limit, cancelled in IndexFileText.read(path, limit: limit, cancelled: cancelled) }
        for path in paths {
            guard !cancelled() else { break }
            guard let value = autoreleasepool(invoking: { load(path, 5_000_000, cancelled) }), !cancelled(),
                let line = value.split(separator: "\n", omittingEmptySubsequences: false).first(where: { spec.contentMatches(String($0)) })
            else { continue }
            out[path] = snippet(String(line), around: spec.text)
        }
        return out
    }

    /// The part of `line` worth showing: trimmed, starting a little before the text when it's far in.
    static func snippet(_ line: String, around text: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let flat = trimmed.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard let r = flat.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) else { return String(flat.prefix(200)) }
        let lead = flat.distance(from: flat.startIndex, to: r.lowerBound)
        guard lead > 16 else { return String(flat.prefix(200)) }
        let start = flat.index(r.lowerBound, offsetBy: -12)
        let from = flat[start...].firstIndex(of: " ").map { flat.index(after: $0) } ?? start
        return "…" + String(flat[(from < r.lowerBound ? from : start)...].prefix(200))
    }

    /// Whether `path` is inside an app or another package below the scope: those are single items (as in Finder),
    /// and their insides aren't results. The package itself is, when its name matches.
    private func isInsidePackage(_ path: String) -> Bool {
        let root = scopePath()
        let resolved = FilePath.canonical(path)
        guard resolved != root, FilePath.contains(path: resolved, in: root) else { return false }
        return packageDirectory((resolved as NSString).deletingLastPathComponent, root: root)
    }

    private func contentIsInsidePackage(_ path: String) -> Bool {
        guard let slash = path.lastIndex(of: "/") else { return false }
        let parent = slash == path.startIndex ? "/" : String(path[..<slash])
        if let known = lock.withLock({ contentPackages[parent] }) { return known }
        let root = scopePath(), resolved = FilePath.canonical(parent)
        let excluded = FilePath.contains(path: resolved, in: root) && packageDirectory(resolved, root: root)
        lock.withLock { contentPackages[parent] = excluded }
        return excluded
    }

    private func scopePath() -> String {
        let root =
            lock.withLock { canonicalScope }
            ?? {
                let root = FilePath.canonical(scope.path)
                lock.withLock { canonicalScope = root }
                return root
            }()
        return root
    }

    private func packageDirectory(_ directory: String, root: String) -> Bool {
        var dir = directory
        while dir.count > root.count, dir.hasPrefix(root) {
            let known = lock.withLock { isPackage[dir] }
            let package =
                known
                ?? {
                    let p = (try? URL(fileURLWithPath: dir).resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
                    lock.withLock { isPackage[dir] = p }
                    return p
                }()
            if package { return true }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return false
    }

    private func flush(done: Bool) {
        let (items, lines, cancelled) = lock.withLock {
            flushPending = false
            let cancelled = completed || stopped
            if done && !cancelled { completed = true }
            return (found, snippets, cancelled)
        }
        if !cancelled { update(items, lines, done) }
    }

    private func finish() {
        if lock.withLock({ completed || stopped }) { return }  // stopped from outside: nothing more to say
        if lock.withLock({ failed }), let onFailure {
            lock.withLock { completed = true }
            return onFailure()
        }
        flush(done: true)
    }
}

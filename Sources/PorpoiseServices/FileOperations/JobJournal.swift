import Darwin
import Foundation
import PorpoiseCore

/// What an unfinished job had done, saved as it goes so it can be resumed after a quit or a crash: for each
/// top-level item whether it is done, and for a large file being copied, its partial copy and how far it got.
/// One versioned JSON file per job; removed when the job ends.
public struct JobJournal: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    var shares: [ShareBinding]?
    public struct Fingerprint: Codable, Equatable, Sendable {
        public var size: Int64
        public var modified: Double
        public var inode: UInt64

        /// The item's size, date and inode (lstat), nil when it's gone.
        public init?(_ url: URL) {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            self.init(info: st)
        }

        private init(info st: stat) {
            size = Int64(st.st_size)
            modified = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
            inode = UInt64(st.st_ino)
        }

        // Only local recovery needs a tree generation. Keep the lightweight cloud format unchanged.
        var generation: String?
        // The generation changes on each write. Keep creation time separately
        // so an append beyond a durable checkpoint can still be attributed.
        var birth: String?

        private static func birthStamp(_ info: stat) -> String {
            "\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        }

        // A directory stamp identifies the root only. It never authorizes recursive removal.
        var directoryStamp: String?

        // Device numbers can change across mounts. FolderIdentity binds the
        // journal to its volume independently of these per-entry stamps.
        static func metadata(_ st: stat) -> String {
            "\(st.st_ino):\(st.st_mode):\(st.st_size):\(st.st_nlink):"
                + "\(st.st_birthtimespec.tv_sec):\(st.st_birthtimespec.tv_nsec):"
                + "\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):"
                + "\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
        }

        /// Constant work per selected item, even for an instant rename of a large folder.
        static func root(_ url: URL) -> Self? {
            var info = stat()
            guard url.isFileURL, lstat(url.path, &info) == 0 else { return nil }
            var result = Self(info: info)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                result.directoryStamp = metadata(info)
            case S_IFREG, S_IFLNK:
                result.birth = birthStamp(info)
                var hash = ChecksumHasher(.sha256)
                hash.update(Data((metadata(info) + "\0").utf8))
                result.generation = hash.finalize()
            default: return nil
            }
            return result
        }

        func matchesRoot(_ url: URL) -> Bool {
            matchesRoot(Self.root(url))
        }

        func matchesRoot(_ current: Self?) -> Bool {
            guard var now = current else { return false }
            if let directoryStamp {
                return directoryStamp == now.directoryStamp && inode == now.inode
            }
            // Older complete tree hashes have no separate root stamp. The worker
            // still has to verify the entire recorded generation.
            if now.directoryStamp != nil {
                return generation != nil && inode == now.inode && size == now.size && modified == now.modified
            }
            if birth == nil { now.birth = nil }
            return generation != nil && self == now
        }

        /// Hash exact metadata and names without following links. Never accept a partial listing.
        static func snapshot(_ url: URL) -> Self? {
            guard url.isFileURL, var result = Self(url) else { return nil }
            var hash = ChecksumHasher(.sha256)
            var directoryStamp: String?
            var birth: String?
            func visit(_ entry: URL) -> Bool {
                var before = stat(), after = stat()
                guard lstat(entry.path, &before) == 0 else { return false }
                let stamp = metadata(before)
                hash.update(Data((stamp + "\0").utf8))
                switch before.st_mode & S_IFMT {
                case S_IFDIR:
                    if entry == url { directoryStamp = stamp }
                    guard let names = try? FileManager.default.contentsOfDirectory(atPath: entry.path) else { return false }
                    for name in names.sorted() {
                        hash.update(Data((name + "\0").utf8))
                        guard visit(entry.appendingPathComponent(name, isDirectory: false)) else { return false }
                    }
                    hash.update(Data([0]))
                case S_IFREG, S_IFLNK:
                    if entry == url { birth = birthStamp(before) }
                default: return false
                }
                return lstat(entry.path, &after) == 0 && metadata(after) == stamp
            }
            guard visit(url), Self(url) == result else { return nil }
            result.birth = birth
            result.directoryStamp = directoryStamp
            result.generation = hash.finalize()
            return result
        }

        func matches(_ url: URL) -> Bool {
            guard generation != nil, var now = Self.snapshot(url) else { return false }
            if directoryStamp == nil { now.directoryStamp = nil }
            if birth == nil { now.birth = nil }
            return now == self
        }
    }

    typealias VolumeLookup = @Sendable (URL) -> String?
    static let systemVolumeUUID: VolumeLookup = { try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }

    /// The destination can acquire other children during the job. Bind to the directory itself.
    struct FolderIdentity: Codable, Equatable, Sendable {
        let volume: String
        let inode: UInt64
        let birthSeconds: Int
        let birthNanos: Int

        /// A deleted folder on the same volume only affects its own items.
        /// Walk up through missing components to detect a vanished mount.
        func volumeUnavailable(at folder: URL, volumeUUID: VolumeLookup = JobJournal.systemVolumeUUID) -> Bool {
            var candidate = folder
            while candidate.isFileURL {
                if let current = Self(candidate, volumeUUID: volumeUUID) { return current.volume != volume }
                let parent = candidate.deletingLastPathComponent()
                guard parent.path != candidate.path else { break }
                candidate = parent
            }
            return false
        }

        init?(_ url: URL, volumeUUID: VolumeLookup = JobJournal.systemVolumeUUID) {
            var st = stat()
            guard url.isFileURL, stat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
            let folder = URL(fileURLWithPath: url.path, isDirectory: true)
            guard let stable = volumeUUID(folder) ?? TransferStageJournal.Identity.mountIdentity(folder) else { return nil }
            volume = stable
            inode = st.st_ino
            birthSeconds = st.st_birthtimespec.tv_sec
            birthNanos = st.st_birthtimespec.tv_nsec
        }
    }

    public enum ItemState: String, Codable, Sendable {
        case pending, started, placed, done, skipped, failed, cancelled
    }

    public struct Item: Codable, Equatable, Sendable {
        public var source: URL
        public var fingerprint: Fingerprint?
        public var state: ItemState = .pending
        /// The hidden partial copy, and for a resumable one how many bytes of it are good.
        public var staging: URL?
        public var offset: Int64?
        public var stagingFingerprint: Fingerprint?
        public var target: URL?
        var targetFingerprint: Fingerprint?
        var reviewReason: String?
        var reviewPath: URL?
        var parentIdentity: FolderIdentity?
        /// FileJob announced an unused private name before creating the first byte.
        var stagingWasAbsent: Bool?
    }

    /// Replay found a missing or invalid record within the event stream. The prefix is
    /// useful for review, but cannot establish which destructive steps remain.
    var damagedEvents: Bool?
    public var version = Self.currentVersion
    public var id: UUID
    public var kind: String
    public var destination: URL?
    var destinationIdentity: FolderIdentity?
    public var created: Date
    public var items: [Item]
    /// The interrupted job this one resumes: its journal is removed once this one is written, and ignored if a crash
    /// came in between.
    public var replaces: UUID?
    /// Absent in older journals; false for automation transfers.
    public var allowsAuthorization: Bool?
    /// Older non-elevating transfers without approval evidence remain review-only.
    var automationApproval: AutomationTransferSnapshot?

    public init(id: UUID, kind: FileOperationKind, sources: [URL], destination: URL?) {
        self.init(id: id, kind: kind, sources: sources, destination: destination, volumeUUID: Self.systemVolumeUUID)
    }

    init(id: UUID, kind: FileOperationKind, sources: [URL], destination: URL?, volumeUUID: VolumeLookup) {
        self.id = id
        self.kind = kind.rawValue
        self.destination = destination
        created = Date()
        destinationIdentity = destination.flatMap { FolderIdentity($0, volumeUUID: volumeUUID) }
        var parents: [URL: FolderIdentity] = [:]
        items = sources.map { source in
            let parent = source.deletingLastPathComponent()
            if parents[parent] == nil { parents[parent] = FolderIdentity(parent, volumeUUID: volumeUUID) }
            return Item(source: source, fingerprint: Fingerprint.root(source), parentIdentity: parents[parent])
        }
    }

    func unfinished(_ item: Item) -> Bool {
        item.state == .pending || item.state == .started || (operation == .move && item.state == .placed)
    }

    public var operation: FileOperationKind? { FileOperationKind(rawValue: kind) }

    /// Takes in what the job reported.
    public mutating func apply(_ event: JobEvent) {
        let evidence: Fingerprint?
        switch event {
        case .started(_, let staging): evidence = staging.flatMap(Fingerprint.root)
        case .copied(_, let point): evidence = Fingerprint.root(point.staging)
        case .placed(let i, let target):
            guard operation == .move, items.indices.contains(i) else {
                apply(event, evidence: nil)
                return
            }
            let item = items[i]
            guard Fingerprint(item.source) != nil else {
                apply(event, evidence: nil)
                return
            }
            // A standalone checkpoint (without an event stream) captures both sides at placement.
            if let original = item.fingerprint, original.directoryStamp != nil, original.generation == nil,
                original.matchesRoot(item.source)
            {
                items[i].fingerprint = Fingerprint.snapshot(item.source)
            }
            evidence = Fingerprint.snapshot(target)
        case .finished: evidence = nil
        }
        apply(event, evidence: evidence)
    }

    fileprivate mutating func apply(_ event: JobEvent, evidence: Fingerprint?, stagingWasAbsent: Bool? = nil) {
        switch event {
        case .started(let i, let staging):
            guard items.indices.contains(i) else { return }
            items[i].state = .started
            if let staging, items[i].staging == staging, items[i].offset != nil, evidence == nil {
                // Starting a resumed copy does not invalidate its last durable prefix.
                return
            }
            items[i].stagingWasAbsent = stagingWasAbsent
            items[i].staging = staging
            items[i].stagingFingerprint = evidence
            items[i].offset = nil
        case .copied(let i, let point):
            guard items.indices.contains(i) else { return }
            items[i].staging = point.staging
            items[i].offset = point.offset
            items[i].stagingFingerprint = evidence
        case .placed(let i, let target):
            guard items.indices.contains(i) else { return }
            items[i].state = .placed
            items[i].target = target
            items[i].targetFingerprint = evidence
            items[i].staging = nil
            items[i].offset = nil
        case .finished(let i, let outcome):
            guard items.indices.contains(i) else { return }
            switch outcome {
            case .done: items[i].state = .done
            case .skipped: items[i].state = .skipped
            case .failed: items[i].state = .failed
            case .cancelled: items[i].state = .cancelled
            }
        }
    }
}

/// The journals on disk (Application Support/Porpoise/Jobs). Thread-safe: jobs write from their own threads.
public final class JournalStore: @unchecked Sendable {
    public let folder: URL
    /// Every read and write, in the order they were asked for: a journal begun from the main thread is written here, not
    /// there, and a job's checkpoints, its removal and a later read still follow it.
    private let queue = DispatchQueue(label: "app.porpoise.jobs.journal", qos: .userInitiated)
    // Both the encoder and streams are confined to the journal queue. Cache the
    // path, never its existence: removal must still stop subsequent appends.
    private let eventEncoder = JSONEncoder()
    private struct EventStream {
        let baselinePath: String
        let handle: FileHandle
        let path: String
        let inode: ino_t
        var length: off_t

        func checkPath() throws {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_ino == inode, info.st_size == length,
                info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
            else { throw POSIXError(.ESTALE) }
        }
    }
    // Never append beyond a failed write. A complete replacement baseline starts
    // a new stream. Until then synchronization must surface the original error.
    private var streamFailures: [UUID: Error] = [:]
    private var fallbackCopies: [UUID: UUID] = [:]
    private var streams: [UUID: EventStream] = [:]
    /// Look up the selected source without decoding the baseline at each checkpoint.
    private var moveItems: [UUID: [JobJournal.Item]] = [:]
    private var recovering: Set<UUID> = []
    // A resumed job's completion must leave its unattempted siblings available for review.
    private var mixedJobs: Set<UUID> = []
    private struct Validation {
        let kind: FileOperationKind
        let check: (Int, URL?) -> Bool
    }
    private var nextValidation: Validation?
    private var validations: [UUID: Validation] = [:]
    /// The journal the next one begun takes the place of (`handOff`), and hand-offs whose new journal couldn't be written.
    private var replacing: UUID?
    private var failedHandOffs: Set<UUID> = []
    /// Tests: called before each journal file is written, to make it fail.
    var writeFault: ((URL) throws -> Void)?
    var eventWriteFault: ((FileHandle, Data) throws -> Void)?

    public init(folder: URL) { self.folder = folder }

    static var defaultFolder: URL {
        Settings.supportFolder.appendingPathComponent("Jobs")
    }

    private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json", isDirectory: false) }
    private func eventsURL(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".events.jsonl", isDirectory: false) }

    private struct Update: Codable {
        let event: JobEvent
        let stagingFingerprint: JobJournal.Fingerprint?
        let targetFingerprint: JobJournal.Fingerprint?
        let stagingWasAbsent: Bool?
        let sourceGeneration: JobJournal.Fingerprint?
        let renamed: Bool?

        /// The three common clone checkpoints have no evidence payload. Write
        /// their version-1 JSON envelopes directly while leaving URL escaping to
        /// Foundation. All other events retain full Codable serialization.
        func encoded(using encoder: JSONEncoder) throws -> Data {
            if stagingFingerprint == nil, targetFingerprint == nil, stagingWasAbsent == nil,
                sourceGeneration == nil, renamed == nil
            {
                switch event {
                case .started(let index, nil):
                    return Data(#"{"event":{"started":{"index":\#(index)}}}"#.utf8)
                case .placed(let index, let target):
                    var data = Data(#"{"event":{"placed":{"index":\#(index),"target":"#.utf8)
                    data.append(try encoder.encode(target))
                    data.append(contentsOf: "}}}".utf8)
                    return data
                case .finished(let index, .done):
                    return Data(#"{"event":{"finished":{"index":\#(index),"outcome":"done"}}}"#.utf8)
                default: break
                }
            }
            return try encoder.encode(self)
        }
    }

    deinit { for stream in streams.values { try? stream.handle.close() } }

    /// Append small checkpoints instead of re-encoding the entire source list for every completed file.
    /// The baseline remains compatible with existing version-1 journals; replay occurs under the same lock.
    @discardableResult
    public func record(_ event: JobEvent, id: UUID) -> Bool {
        // FileJob calls this on its worker. Only a move that actually copies a tree
        // needs a recursive baseline. Keep traversal outside the store's serial queue.
        var staging, target, sourceGeneration: JobJournal.Fingerprint?
        var absent, renamed: Bool?
        var removalPending = false
        func moveItem(_ index: Int) -> JobJournal.Item? {
            queue.sync {
                if moveItems[id] == nil, let journal = load(id) {
                    moveItems[id] = journal.operation == .move ? journal.items : []
                }
                guard let items = moveItems[id], items.indices.contains(index) else { return nil }
                return items[index]
            }
        }
        // FileJob checks interruption immediately after .started, including after conflict review.
        if case .started(let i, let stage) = event, let validate = queue.sync(execute: { validations[id] }),
            !validate.check(i, stage)
        {
            // The validation callback has already interrupted the job.
            return true
        }
        switch event {
        case .started(let i, let stage?):
            var info = stat()
            absent = lstat(stage.path, &info) != 0 && errno == ENOENT
            if let item = moveItem(i), let original = item.fingerprint,
                original.directoryStamp != nil, original.generation == nil, original.matchesRoot(item.source)
            {
                sourceGeneration = JobJournal.Fingerprint.snapshot(item.source)
            }
        case .copied(_, let point):
            staging = JobJournal.Fingerprint.root(point.staging)
        case .placed(let i, let url):
            guard let item = moveItem(i) else { break }
            var info = stat()
            if lstat(item.source.path, &info) == 0 {
                removalPending = true
                // A failed/missing source baseline cannot authorize a removal, even
                // with a complete target. Skip that walk as well.
                if item.fingerprint?.generation != nil {
                    target = JobJournal.Fingerprint.snapshot(url)
                }
            } else if errno == ENOENT, let original = item.fingerprint {
                // A rename has no pending source removal. Only trust this observation
                // together with FileJob's no-staging start event during replay.
                renamed = JobJournal.Fingerprint(url)?.inode == original.inode
            }
        default: break
        }
        let update = Update(
            event: event, stagingFingerprint: staging, targetFingerprint: target,
            stagingWasAbsent: absent, sourceGeneration: sourceGeneration, renamed: renamed)
        let recorded = queue.sync {
            guard streamFailures[id] == nil else { return false }
            do {
                // A failed copy hand-off explicitly keeps the prior journal instead.
                if let original = fallbackCopies[id] {
                    try checkBaseline(url(original).path)
                    return true
                }
                try append(update, id: id, beforeRemoval: removalPending)
                if case .started(let i, _) = event, let sourceGeneration,
                    moveItems[id]?.indices.contains(i) == true,
                    moveItems[id]?[i].fingerprint?.directoryStamp == sourceGeneration.directoryStamp
                {
                    moveItems[id]?[i].fingerprint = sourceGeneration
                }
                return true
            } catch {
                failStream(id, error)
                return false
            }
        }
        guard recorded else { return false }
        // Permanent deletion has no .started event. Its next cancellable boundary
        // follows the previous item's completion.
        if case .finished(let index, _) = event, let validate = queue.sync(execute: { validations[id] }), validate.kind == .delete {
            _ = validate.check(index + 1, nil)
        }
        return true
    }

    private func checkBaseline(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.ENOENT) }
    }

    /// Trash, deletion, and some directory merges have no start event.
    /// Wait on the worker for the queued baseline before the first mutation.
    func readyForMutation(_ id: UUID) -> Bool {
        queue.sync {
            guard streamFailures[id] == nil else { return false }
            do {
                try checkBaseline(url(fallbackCopies[id] ?? id).path)
                return true
            } catch {
                failStream(id, error)
                return false
            }
        }
    }

    func checkpointFailed(_ id: UUID) -> Bool {
        queue.sync { streamFailures[id] != nil }
    }

    private func failStream(_ id: UUID, _ error: Error) {
        streamFailures[id] = error
        try? streams.removeValue(forKey: id)?.handle.close()
    }

    private func openStream(_ id: UUID, baseline: String) throws -> EventStream {
        let path = eventsURL(id).path
        // Kernel append avoids a fallible seek and cannot overwrite earlier bytes.
        let fd = open(path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw POSIXError(.EINVAL) }
        if info.st_size > 0 {
            // A reopened log may end in a partial write. Require recovery to
            // fold its valid prefix into a fresh baseline before adding records.
            guard let data = try handle.readToEnd(), data.count == info.st_size, data.last == 10 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try Self.readEvents(data) { _ in }
        }
        return EventStream(baselinePath: baseline, handle: handle, path: path, inode: info.st_ino, length: info.st_size)
    }

    private func append(_ update: Update, id: UUID, beforeRemoval: Bool) throws {
        let cached = streams[id]
        let baseline = cached?.baselinePath ?? url(id).path
        try checkBaseline(baseline)
        var data = try update.encoded(using: eventEncoder)
        data.append(10)
        var stream = try cached ?? openStream(id, baseline: baseline)
        try stream.checkPath()
        try eventWriteFault?(stream.handle, data)
        try stream.handle.write(contentsOf: data)
        stream.length += off_t(data.count)
        // A copy-then-remove move needs its placement evidence before FileJob
        // advances to source verification and removal. Copies stay buffered.
        if beforeRemoval { try stream.handle.synchronize() }
        streams[id] = stream
    }

    private static func readEvents(_ data: Data, apply: (Update) -> Void) throws {
        let decoder = JSONDecoder()
        // The newline commits the record. A final unterminated fragment is
        // never a checkpoint, even if its JSON happens to be parseable.
        var start = data.startIndex
        while let end = data[start...].firstIndex(of: 10) {
            let update = try decoder.decode(Update.self, from: data[start..<end])
            apply(update)
            start = end + 1
        }
    }

    private func replay(_ journal: JobJournal) -> JobJournal {
        var journal = journal
        let path = eventsURL(journal.id)
        let fd = open(path.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT { return journal }
        do {
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw CocoaError(.fileReadCorruptFile) }
            let data = try handle.readToEnd() ?? Data()
            guard data.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
            try Self.readEvents(data) { update in
                if case .started(let i, _) = update.event, journal.items.indices.contains(i),
                    let captured = update.sourceGeneration, let original = journal.items[i].fingerprint,
                    original.generation == nil, let stamp = original.directoryStamp, captured.directoryStamp == stamp
                {
                    journal.items[i].fingerprint = captured
                }
                if case .placed(let i, _) = update.event, journal.items.indices.contains(i) {
                    let item = journal.items[i]
                    journal.apply(update.event, evidence: update.targetFingerprint)
                    if update.renamed == true, journal.operation == .move, item.state == .started, item.staging == nil {
                        journal.items[i].state = .done
                    }
                } else {
                    journal.apply(update.event, evidence: update.stagingFingerprint, stagingWasAbsent: update.stagingWasAbsent)
                }
            }
        } catch {
            journal.damagedEvents = true
        }
        return journal
    }

    private func load(_ id: UUID) -> JobJournal? {
        guard let data = try? Data(contentsOf: url(id)),
            let journal = try? JSONDecoder().decode(JobJournal.self, from: data), journal.id == id,
            journal.version == JobJournal.currentVersion
        else { return nil }
        return replay(journal)
    }

    /// Reject a second click or a stale plan whose record was replaced during review.
    func claim(_ journal: JobJournal) -> Bool {
        queue.sync {
            guard !recovering.contains(journal.id), load(journal.id) == journal else { return false }
            recovering.insert(journal.id)
            return true
        }
    }

    func release(_ id: UUID) {
        queue.async { self.recovering.remove(id) }
    }

    @discardableResult
    public func save(_ journal: JobJournal) -> Bool {
        queue.sync {
            do {
                try write(journal)
                return true
            } catch {
                failStream(journal.id, error)
                return false
            }
        }
    }

    /// Writes `journal` and waits until it is on disk, or says why it couldn't be.
    public func persist(_ journal: JobJournal) throws {
        try queue.sync { try write(journal) }
    }

    func validateResumption(of kind: FileOperationKind, _ check: @escaping (Int, URL?) -> Bool) {
        queue.sync { nextValidation = Validation(kind: kind, check: check) }
    }

    /// Begins a job's journal without waiting: `make` (which looks at every source) runs and the journal is written on the
    /// journal's queue, before the job's first checkpoint, its removal or any read.
    public func begin(_ make: @escaping @Sendable () -> JobJournal) {
        queue.async { [self] in
            var journal = make()
            guard let old = replacing else {
                do { try write(journal) } catch { failStream(journal.id, error) }
                return
            }
            replacing = nil
            validations[journal.id] = nextValidation
            nextValidation = nil
            journal.replaces = old
            // Carry forward the old evidence. Re-reading a path here could bless a replacement.
            if let previous = load(old) {
                journal.destinationIdentity = previous.destinationIdentity
                if previous.allowsAuthorization == false || previous.automationApproval != nil {
                    journal.allowsAuthorization = false
                    journal.automationApproval = previous.automationApproval
                }
                journal.shares = previous.shares ?? journal.shares
                let bySource = Dictionary(previous.items.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
                for i in journal.items.indices {
                    let item = journal.items[i]
                    if let saved = bySource[item.source] {
                        journal.items[i].parentIdentity = saved.parentIdentity
                        journal.items[i].fingerprint = saved.fingerprint
                        if item.staging != nil, item.staging == saved.staging {
                            journal.items[i].stagingFingerprint = saved.stagingFingerprint
                            journal.items[i].stagingWasAbsent = saved.stagingWasAbsent
                        }
                    }
                }
                // Keep FileJob's indices at the front. Append prior outcomes and every
                // unresolved item so the atomic replacement also covers a mixed job.
                let resumed = Set(journal.items.map(\.source))
                let others = previous.items.filter { !previous.unfinished($0) || !resumed.contains($0.source) }
                journal.items.append(contentsOf: others)
                if others.contains(where: previous.unfinished) { mixedJobs.insert(journal.id) }
            }
            do {
                try write(journal)
                removeFiles(old)
            } catch {
                failedHandOffs.insert(old)
                if journal.operation == .copy {
                    fallbackCopies[journal.id] = old
                } else {
                    failStream(journal.id, error)
                }
            }
        }
    }

    /// Runs `start` (on the main thread), whose job's journal takes the place of `old`: the new one is on disk, naming
    /// `old`, before `old` is removed, so a crash at any moment leaves exactly one record of the work. `then` is told on
    /// the main thread whether registration finished without a write failure; if the new journal couldn't be written, `old` stays.
    public func handOff(from old: UUID, start: () -> Void, then: @escaping (Bool) -> Void) {
        queue.sync { replacing = old }
        start()
        queue.async { [self] in
            if replacing == old {
                // A guard may reject the selection before enqueue. Keep the original
                // journal and report a failure only for an attempted write.
                replacing = nil
                nextValidation = nil
            }
            let writeSucceeded = failedHandOffs.remove(old) == nil
            DispatchQueue.main.async { then(writeSucceeded) }
        }
    }

    /// Flush a checkpoint stream without folding it into the baseline.
    public func synchronizeEvents(for id: UUID) throws {
        try queue.sync {
            if let error = streamFailures[id] { throw error }
            guard let stream = streams[id] else { throw POSIXError(.ENOENT) }
            do {
                try checkBaseline(stream.baselinePath)
                try stream.checkPath()
                try stream.handle.synchronize()
            } catch {
                failStream(id, error)
                throw error
            }
        }
    }

    /// Waits until every journal asked for is written (before quitting).
    public func flush() {
        queue.sync {}
    }

    /// Replaces the journal file whole and flushes it to disk (then its checkpoints are in it).
    private func write(_ journal: JobJournal) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = try enc.encode(journal)
        let target = url(journal.id)
        try writeFault?(target)
        let temporary = folder.appendingPathComponent(".\(journal.id.uuidString).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            unlink(temporary.path)
            throw error
        }
        let dir = open(folder.path, O_RDONLY | O_CLOEXEC)
        if dir >= 0 {
            fsync(dir)
            close(dir)
        }
        moveItems[journal.id] = journal.operation == .move ? journal.items : []
        try? streams.removeValue(forKey: journal.id)?.handle.close()
        let log = eventsURL(journal.id)
        guard unlink(log.path) == 0 || errno == ENOENT else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            failStream(journal.id, error)
            throw error
        }
        streamFailures[journal.id] = nil
        fallbackCopies[journal.id] = nil
    }

    public func remove(_ id: UUID) {
        queue.async { [self] in
            if mixedJobs.remove(id) != nil && !recovering.contains(id) {
                validations[id] = nil
                moveItems[id] = nil
                try? streams.removeValue(forKey: id)?.handle.close()
                return
            }
            removeFiles(id)
        }
    }

    private func removeFiles(_ id: UUID) {
        streamFailures[id] = nil
        fallbackCopies[id] = nil
        validations[id] = nil
        mixedJobs.remove(id)
        moveItems[id] = nil
        try? streams.removeValue(forKey: id)?.handle.close()
        // Even a malformed journal path must never trigger recursive removal.
        guard unlink(url(id).path) == 0 || errno == ENOENT else { return }
        unlink(eventsURL(id).path)
    }

    /// Every journal that can be read (newer versions and damaged files are left alone). One whose job was resumed
    /// under another journal, left behind by a crash during the hand-off, is removed instead.
    public func all() -> [JobJournal] {
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let journals = files.filter { $0.pathExtension == "json" }.compactMap { u -> JobJournal? in
                guard let d = try? Data(contentsOf: u), let j = try? JSONDecoder().decode(JobJournal.self, from: d),
                    j.version == JobJournal.currentVersion
                else { return nil }
                return replay(j)
            }
            let replaced = Set(journals.compactMap(\.replaces))
            for id in replaced where journals.contains(where: { $0.id == id }) { removeFiles(id) }
            return journals.filter { !replaced.contains($0.id) }.sorted { $0.created < $1.created }
        }
    }
}

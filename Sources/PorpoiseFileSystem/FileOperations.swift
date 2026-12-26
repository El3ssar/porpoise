import Foundation
import PorpoiseCore

/// Runs one file operation (copy/move/link/trash/delete) off the main thread.
///
/// Safety rules: an existing destination is never removed before its replacement is complete
/// (overwrites are staged next to the target and renamed into place), copies never overwrite silently,
/// and a failed copy leaves no partial item behind.
public final class FileJob: @unchecked Sendable {
    public let kind: FileOperationKind
    public let sources: [URL]
    private lazy var selectedNames = CopyNamePreflight.Selection(sources)
    public let destinationFolder: URL?
    /// Called on a background thread; must return the user's answer (UI blocks it with a dialog).
    public var resolveConflict: (ConflictInfo) -> ConflictAnswer = { _ in ConflictAnswer(.skip) }
    public var onProgress: (JobProgress) -> Void = { _ in }
    /// Logical destination metadata, loaded on the worker, never a hidden staging path.
    public var onIncoming: ((FileItem?, Int64) -> Void)?
    /// Called off main after a full-disk failure cleans its partial file. True retries this item.
    public var onNoSpace: ((Int64) -> Bool)?
    /// Published leaves in merged folders, retained by an in-session Stop → Resume.
    public var completedTransfers: [URL: URL] = [:]
    /// Each top-level item's start, resumable progress, placement and end (see `JobEvent`).
    public var onEvent: (JobEvent) -> Void = { _ in }
    /// Services persists private source claims so a crash never makes them undiscoverable.
    public var removalCheckpoint: (LocalMoveRemovalReceipt.Checkpoint) throws -> Void = { _ in }
    public var publicationCheckpoint: (FilePublication.Checkpoint) throws -> Void = { _ in }
    /// Partial copies to continue instead of starting over, by source (from a journal, after a relaunch).
    public var resumePoints: [URL: ResumePoint] = [:]
    /// Clone files where the volume can (APFS). Off in tests that need real byte copies on one volume.
    public var allowsClone = true
    /// Use the same volume decision for inventory and placement, including simulated volumes.
    package var transferPlan: [(crossVolume: Bool, acceptsMetadataLoss: Bool, canUndo: Bool)] = []
    private func recordsUndo(replacing: Bool = false) -> Bool {
        transferPlan.isEmpty || (!replacing && transferPlan[currentIndex].canUndo)
    }
    private var acceptsMetadataLoss: Bool { !transferPlan.isEmpty && transferPlan[currentIndex].acceptsMetadataLoss }
    package var confirmMetadataLoss: ((Int) -> Bool)?
    package var onResolvedTarget: ((Int, URL, Bool) -> Void)?

    /// Even a volume with full metadata support may reject a particular attribute.
    private func allowMetadataFailure() -> Bool {
        if acceptsMetadataLoss { return true }
        guard !isInterrupted, !isCancelled, confirmMetadataLoss?(currentIndex) == true else { return false }
        transferPlan[currentIndex].acceptsMetadataLoss = true
        if kind == .move && transferPlan[currentIndex].crossVolume {
            // Earlier children of this merge belong to the same top-level notice.
            transferPlan[currentIndex].canUndo = false
            moved.removeSubrange(moveRecordStart..<moved.count)
        }
        return !isInterrupted && !isCancelled
    }

    // A buffered write can succeed before the filesystem reports the actual I/O error.
    var flushCopyOutput: ((Int32) throws -> Void)? {
        didSet { requiresSerialCopy = true }
    }

    private func syncOutput(_ fd: Int32) throws {
        while fsync(fd) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    // A removable device may report a deferred write error only when closing the file.
    var closeCopyOutput: (Int32) -> Int32 = { Darwin.close($0) } {
        didSet { requiresSerialCopy = true }
    }

    package var copyMetadata: (URL, URL) -> Bool = { source, destination in
        copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_STAT)) == 0
    }
    { didSet { requiresSerialCopy = true } }
    /// Revalidate the approved batch after waiting for a worker, risk review,
    /// or inventory. No callback is installed for ordinary interactive jobs.
    package var checkAutomationApproval: (() throws -> Void)?
    package var checkAutomationItem: ((Int, Bool) throws -> Void)?
    package var shareCheck: ((String, URL, URL) throws -> Void)?
    package private(set) var lostShare = false
    private func checkShare(_ point: String, _ source: URL, _ target: URL) throws {
        do { try shareCheck?(point, source, target) } catch { lostShare = true; throw error }
    }
    /// Recheck the resolved path on the worker. Returns whether to use the cross-volume path.
    package var validateTransfer: ((_ index: Int, _ source: URL, _ target: URL, _ replacing: Bool) throws -> Bool)? {
        didSet { parallelValidationSafe = false }
    }
    package var parallelValidationSafe = false

    /// Upfront name-clash policy; nil asks through resolveConflict.
    public var conflictRule: TransferConflictRule = .ask
    public var comparisonOptions = TransferCompareOptions()
    /// App moves the displaced complete item to Trash; tests may inject an isolated disposal.
    public var trashItem: (URL) throws -> URL? = FileActions.trashItem
    public var disposeReplacedItem: ((URL, URL) throws -> Void)?
    /// Files at least this large are copied in chunks that can resume where they stopped.
    public var resumableSize: Int64 = 8 << 20
    static let chunkSize = 4 << 20
    /// Tests: a wait after each chunk, so a copy lasts long enough to be paused or interrupted.
    public var chunkDelay: TimeInterval = 0
    /// Test instrumentation for an observable preparation phase; production leaves this at zero.
    public var inventoryDelay: TimeInterval = 0

    public private(set) var errors: [String] = []
    public private(set) var failures: [TransferFailure] = []
    /// The first error behind `errors`, kept only to be classified (`DiagnosticFailure`), never shown or saved.
    public private(set) var firstError: Error?
    /// Items that failed only for lack of permission (the app may retry them with authorization).
    /// Includes items nested in a folder merge.
    public private(set) var denied: [URL] = []
    /// Where each denied copy/move/link was headed (after conflict resolution, e.g. a renamed target).
    public private(set) var deniedTargets: [URL: URL] = [:]
    /// Top-level results (where each source ended up), used to select pasted items.
    public private(set) var results: [URL] = []
    /// Successful top-level moves, keyed by the original source rather than selection position or name.
    public private(set) var movedItems: [URL: URL] = [:]
    /// Items that could not go to the Trash because their volume has none (network shares, some
    /// external disks). Finder offers to delete these immediately instead.
    public private(set) var untrashable: [URL] = []
    /// Top-level sources that failed (for Retry).
    public private(set) var failedSources: [URL] = []
    public private(set) var completedSources: Set<URL> = []
    public var remainingSources: [URL] { sources.filter { !completedSources.contains($0) } }
    public let control: JobControl

    /// Minimum interval between progress callbacks (tests set 0 to see every chunk).
    var publishInterval: TimeInterval = 0.25

    private let fm = FileManager.default
    private var progress: JobProgress
    /// Tree sizes by item, walked once: the total, a skip, a same-volume move and a copy's end all need them.
    private var sizes: [URL: Int64] = [:]
    private var renameOnly: Set<URL> = []
    private var longestInsidePaths: [URL: Int] = [:]
    private var folderNames: [URL: Set<String>] = [:]
    private var lastPublish = Date.distantPast
    private var sticky: ConflictResolution?
    private var created: [URL] = []
    /// The top-level item being processed (for events), and how deep in a folder merge the job is.
    private var currentIndex = 0
    private var placedCurrentItem = false
    private var pendingIncoming: (source: URL, target: URL, began: Date, base: Int64, emitted: Bool)?
    private var knownConflicts: Set<URL> = []
    private var inventoryMethod: TransferCompareMethod = .sizeAndDate
    private var childCounts: [URL: Int] = [:]
    private var differentItems = 0
    private var identicalItems = 0
    private var directorySources: Set<URL> = []
    private var depth = 0
    private var mergeParents: [(url: URL, identity: stat)] = []

    /// A conflict sheet can outlive a folder. Check every enclosing pair, since
    /// checking only the selected roots misses replacement of an inner folder.
    private func validateTransferParents() throws {
        try checkAutomationItem?(currentIndex, depth > 0)
        for parent in mergeParents {
            var current = stat()
            guard lstat(parent.url.path, &current) == 0, current.st_mode & S_IFMT == S_IFDIR,
                current.st_dev == parent.identity.st_dev, current.st_ino == parent.identity.st_ino,
                current.st_birthtimespec.tv_sec == parent.identity.st_birthtimespec.tv_sec,
                current.st_birthtimespec.tv_nsec == parent.identity.st_birthtimespec.tv_nsec
            else { throw FileOperationError.failed("A folder changed during the merge. Review the files before continuing.") }
        }
    }
    private var moveRecordStart = 0
    private var moved: [(URL, URL)] = []
    private var trashed: [(URL, URL)] = []
    /// Byte counters for the file copyfile() is working on.
    private var currentFileBase: Int64 = 0
    private var currentFileCopied: Int64 = 0
    private var copyRootPath = ""
    // copyfile callbacks are synchronous. Remember the top-level output before yielding to a pause or progress observer.
    private var copyingTo: URL?
    private var createdOutput: stat?

    private func rememberOutput(_ dest: URL) throws {
        if createdOutput == nil {
            var value = stat()
            guard lstat(dest.path, &value) == 0 else { throw POSIXError(.ESTALE) }
            createdOutput = value
            return
        }
        try checkOutput(dest)
    }

    @discardableResult
    private func checkOutput(_ dest: URL) throws -> EntryStamp {
        guard let value = createdOutput, let current = try? EntryStamp(dest),
            current.identifies(value)
        else { throw POSIXError(.ESTALE) }
        return current
    }
    /// First error copyfile() reported through its callback during a recursive copy.
    fileprivate var copyFailure: (code: Int32, path: String?)?

    public var isCancelled: Bool { control.isCancelled }
    public var isPaused: Bool { control.isPaused }
    public var isInterrupted: Bool { control.isInterrupted }
    public var hasEnded: Bool { control.hasEnded }
    public func cancel() { control.cancel() }
    public func pause() { control.pause() }
    public func resume() { control.resume() }
    public func interrupt() { control.interrupt() }
    private func checkpoint() throws { try control.checkpoint() }

    public init(kind: FileOperationKind, sources: [URL], destinationFolder: URL? = nil, control: JobControl = JobControl()) {
        self.control = control
        self.kind = kind
        self.sources = sources
        self.destinationFolder = destinationFolder
        progress = JobProgress(
            kind: kind, totalBytes: 0, doneBytes: 0, totalItems: sources.count, doneItems: 0,
            currentName: sources.first?.exactFileName ?? "", destination: destinationFolder)
    }

    /// Runs synchronously. Returns the undo record (nil if nothing happened).
    public func run() throws -> UndoRecord? {
        defer { control.finish() }
        try checkAutomationApproval?()
        progress.phase = .preparing
        inventoryMethod = comparisonOptions.method
        publish(force: true)
        var completeCounts = kind == .copy || kind == .move
        let selection = prepareSelection()
        if let selection {
            progress.totalFiles = selection.files.count
            progress.totalBytes = selection.bytes
        } else if kind == .copy || kind == .move {
            for (index, source) in sources.enumerated() {
                do {
                    // Inventory explicitly probes each destination, so avoid an implicit URL directory probe.
                    let target = destinationFolder?.appendingPathComponent(source.exactFileName, isDirectory: false)
                    if kind == .move, shareCheck == nil, control.policy.exclusions.isEmpty, let target, !Self.itemExists(at: target),
                        (transferPlan.isEmpty ? Self.sameVolume(source, target.deletingLastPathComponent()) : !transferPlan[index].crossVolume)
                    {
                        // A rename has no byte-transfer work. Count the selected item without opening its tree.
                        try checkpoint()
                        renameOnly.insert(source)
                        sizes[source] = 0
                        var metadata = stat()
                        if lstat(source.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR {
                            // Preserve the constant-time rename: descendants were never enumerated.
                            completeCounts = false
                            fileCounts[source] = 0
                            folderCounts[source] = 1
                            progress.totalFolders += 1
                        } else {
                            fileCounts[source] = 1
                            progress.totalFiles += 1
                        }
                    } else {
                        _ = try inventory(source, target: target)
                    }
                } catch FileOperationError
                    .cancelled
                { return nil } catch FileOperationError.interrupted { return nil } catch {
                    completeCounts = false /* The actual operation reports unreadable/missing sources. */
                }
            }
        }
        try checkAutomationApproval?()
        progress.phase = .transferring
        progress.countsAreComplete = completeCounts && inventoryCountsComplete
        publish(force: true)
        if let selection { copySelection(selection); publish(force: true); return undoRecord }
        for (index, src) in sources.enumerated() {
            if (try? checkpoint()) == nil { break }
            progress.currentName = src.exactFileName
            currentIndex = index
            moveRecordStart = moved.count
            let filesBefore = progress.doneFiles
            let foldersBefore = progress.doneFolders
            let errorsBefore = errors.count + denied.count
            let resultsBefore = results.count
            do {
                try process(src)
            } catch FileOperationError.interrupted {
                break
            } catch FileOperationError.cancelled {
                onEvent(.finished(index: index, outcome: .cancelled))
                break
            } catch is CancellationError {
                if control.isInterrupted { break }
                if control.isCancelled {
                    onEvent(.finished(index: index, outcome: .cancelled))
                    break
                }
                record(CancellationError(), for: src, target: nil)
            } catch {
                record(error, for: src, target: nil)
                if lostShare { failedSources.append(src); break }
            }
            let failed = errors.count + denied.count > errorsBefore
            if failed { failedSources.append(src) }
            let skipped = !failed && (kind == .copy || kind == .move || kind == .link) && results.count == resultsBefore
            if !failed { completedSources.insert(src) }
            onEvent(.finished(index: index, outcome: failed ? .failed : skipped ? .skipped : .done))
            progress.doneItems += 1
            if !failed { progress.doneFiles = max(progress.doneFiles, filesBefore + (fileCounts[src] ?? 1)) }
            if !failed { progress.doneFolders = max(progress.doneFolders, foldersBefore + (folderCounts[src] ?? 0)) }
            if directorySources.contains(src), !knownConflicts.isEmpty {
                let prefix = src.standardizedFileURL.path + "/"
                knownConflicts = knownConflicts.filter { $0 != src && !$0.standardizedFileURL.path.hasPrefix(prefix) }
            } else {
                knownConflicts.remove(src)
            }
            publish()
        }
        publish(force: true)
        return undoRecord
    }

    // Keep conflict review, recovery, moves, network guards and paced transfers on the
    // serial path. Only independent fresh files from one directory share a worker pool.
    private var requiresSerialCopy = false
    package var parallelLimit: Int?
    package static func copyWorkerLimit(source: URL, destination: URL) -> Int {
        CopyStorage.route(source: source, destination: destination).workers
    }

    private final class SelectedFile {
        let name: String
        let stamp: EntryStamp
        let target: URL
        // Only a staged copy or an error needs a private job after the wave.
        var worker: FileJob?
        var cloned = false
        var undo = false

        init(name: String, stamp: EntryStamp, target: URL) {
            self.name = name
            self.stamp = stamp
            self.target = target
        }
    }

    private final class Selection {
        let folder: URL
        let limit: Int
        let fd: Int32
        let parent: stat
        let byteSlots: DispatchSemaphore
        var files: [SelectedFile] = []
        var bytes: Int64 = 0

        init?(folder: URL, limit: Int) {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                withUnsafeBytes(of: volume.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) })
            else { close(fd); return nil }
            byteSlots = DispatchSemaphore(value: min(4, limit))
            self.folder = folder
            self.limit = limit
            self.fd = fd
            parent = info
        }

        deinit { close(fd) }
    }

    // Fuse inventory and eligibility. Keep the source generation and directory descriptor
    // through publication. A rejected candidate leaves ordinary conflict inventory untouched.
    private func prepareSelection() -> Selection? {
        guard kind == .copy, !requiresSerialCopy, sources.count > 1, let folder = destinationFolder, let first = sources.first,
            knownConflicts.isEmpty, directorySources.isEmpty, inventoryCountsComplete, completedTransfers.isEmpty,
            resumePoints.isEmpty, control.policy.exclusions.isEmpty, control.policy.bytesPerSecond == 0,
            checkAutomationApproval == nil, checkAutomationItem == nil, shareCheck == nil,
            chunkDelay == 0, inventoryDelay == 0, !transferPlan.contains(where: { $0.acceptsMetadataLoss })
        else { return nil }
        let target = folder.appendingPathComponent(first.exactFileName, isDirectory: false)
        let limit = parallelLimit ?? Self.copyWorkerLimit(source: first, destination: target)
        guard limit > 1, let batch = Selection(folder: folder, limit: limit) else { return nil }
        let parent = first.deletingLastPathComponent()
        let prefixLength = folder.path.utf8.count + 1 + "..porpoise-12345678".utf8.count
        var names = Set<String>()
        names.reserveCapacity(sources.count)
        batch.files.reserveCapacity(sources.count)
        // Contiguous chunks keep the selection order. Each lane owns its result until join.
        final class Chunk: @unchecked Sendable { var files: [SelectedFile] = [] }
        let width = min(limit, 4, max(1, sources.count / 32))
        let chunks = (0..<width).map { _ in Chunk() }
        DispatchQueue.concurrentPerform(iterations: width) { lane in
            let start = self.sources.count * lane / width
            let end = self.sources.count * (lane + 1) / width
            let chunk = chunks[lane]
            chunk.files.reserveCapacity(end - start)
            for src in self.sources[start..<end] {
                guard (try? self.checkpoint()) != nil else { return }
                let name = src.exactFileName
                var existing = stat()
                guard src.deletingLastPathComponent() == parent, !name.hasPrefix("._"),
                    prefixLength + min(name.utf8.count, 200) < Int(PATH_MAX) - 1,
                    let stamp = try? EntryStamp(src), stamp.regular,
                    fstatat(batch.fd, name, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
                else { return }
                chunk.files.append(SelectedFile(name: name, stamp: stamp, target: folder.appendingPathComponent(name, isDirectory: false)))
            }
        }
        for chunk in chunks {
            for file in chunk.files {
                guard names.insert(file.name.lowercased()).inserted else { return nil }
                batch.bytes += file.stamp.length
                batch.files.append(file)
            }
        }
        guard batch.files.count == sources.count else { return nil }
        return sources.count >= 8 || batch.bytes >= 8 << 20 ? batch : nil
    }

    private func copySelection(_ batch: Selection) {
        let folder = batch.folder
        let limit = batch.limit
        let callbacks = NSLock()
        var incomingIndex: Int?
        completedTransfers.reserveCapacity(sources.count)
        completedSources.reserveCapacity(sources.count)
        results.reserveCapacity(sources.count)
        created.reserveCapacity(sources.count)
        let cloning = allowsClone && batch.files.allSatisfy { $0.stamp.device == batch.parent.st_dev }
        let lanes = cloning && parallelLimit == nil ? min(12, ProcessInfo.processInfo.activeProcessorCount) : limit
        var tuner = CopyStorage.Tuner(limit: lanes, cloning: cloning)
        var lower = 0
        while lower < sources.count, !isCancelled, !isInterrupted {
            let width = tuner.width
            let count = min(sources.count - lower, width * 32)
            let start = DispatchTime.now().uptimeNanoseconds
            func makeWorker() -> FileJob {
                let worker = FileJob(kind: .copy, sources: sources, destinationFolder: folder, control: control)
                worker.transferPlan = transferPlan
                worker.allowsClone = allowsClone
                worker.pipelineOverride = pipelineOverride
                worker.resumableSize = resumableSize

                worker.publishInterval = publishInterval
                if let onIncoming {
                    worker.onIncoming = { [unowned worker] item, _ in
                        let index = worker.currentIndex
                        callbacks.withLock {
                            if item != nil, incomingIndex == nil {
                                incomingIndex = index
                                onIncoming(item, self.progress.doneBytes)
                            } else if item == nil, incomingIndex == index {
                                incomingIndex = nil
                                onIncoming(nil, 0)
                            }
                        }
                    }
                }
                worker.onEvent = { event in callbacks.withLock { self.onEvent(event) } }
                worker.onNoSpace = onNoSpace.map { ask in { bytes in callbacks.withLock { ask(bytes) } } }
                worker.confirmMetadataLoss = confirmMetadataLoss.map { ask in { i in callbacks.withLock { ask(i) } } }
                worker.validateTransfer =
                    parallelValidationSafe
                    ? validateTransfer
                    : validateTransfer.map { validate in
                        { i, src, dst, replacing in try callbacks.withLock { try validate(i, src, dst, replacing) } }
                    }
                worker.onResolvedTarget = onResolvedTarget.map { resolved in
                    { i, dst, replacing in callbacks.withLock { resolved(i, dst, replacing) } }
                }
                var credited: Int64 = 0
                var skipped: Int64 = 0
                worker.onProgress = { [unowned worker] update in
                    let index = worker.currentIndex
                    callbacks.withLock {
                        self.progress.currentName = batch.files[index].name
                        self.progress.doneBytes += update.doneBytes - credited
                        self.progress.nonTransferredBytes += update.nonTransferredBytes - skipped
                        credited = update.doneBytes
                        skipped = update.nonTransferredBytes
                        self.publish()
                    }
                }
                return worker
            }
            // Uneven file sizes should not leave a lane idle behind one slow transfer.
            let claim = NSLock()
            var next = 0
            func take() -> Int? {
                claim.withLock {
                    guard next < count else { return nil }
                    defer { next += 1 }
                    return lower + next
                }
            }
            DispatchQueue.concurrentPerform(iterations: min(width, count)) { _ in
                var worker = makeWorker()
                while !self.isCancelled, let index = take() {
                    autoreleasepool {
                        let file = batch.files[index]
                        worker.currentIndex = index
                        worker.copyIndependentFile(file, in: batch)
                        if !file.cloned {
                            file.worker = worker
                            worker = makeWorker()
                        }
                    }
                }
            }
            // Publish bookkeeping in selection order, regardless of completion order.
            for file in batch.files[lower..<(lower + count)] {
                let worker = file.worker
                file.worker = nil
                let src = file.stamp.url
                if let result = file.cloned ? file.target : worker?.results.first {
                    results.append(result)
                    completedTransfers[src] = result
                    completedSources.insert(src)
                    if file.undo { created.append(result) }
                    if let worker { created.append(contentsOf: worker.created) }
                    progress.doneFiles += 1
                    progress.copiedItems += 1
                } else if let worker, !worker.errors.isEmpty || !worker.denied.isEmpty {
                    firstError = firstError ?? worker.firstError
                    failedSources.append(src)
                    errors += worker.errors
                    failures += worker.failures
                    denied += worker.denied
                    deniedTargets.merge(worker.deniedTargets) { _, latest in latest }
                } else {
                    continue
                }
                progress.doneItems += 1
            }
            tuner.record(items: count, seconds: Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            lower += count
            publish()
        }
    }

    /// APFS atomically creates a new entry or fails without overwriting. The descriptor
    /// pins the source bytes and the parent. There is no private partial file to recover.
    private func publishClone(_ selection: SelectedFile, folder: URL, pin: (Int32, stat)) throws -> Bool {
        let source = selection.stamp, target = selection.target
        let input = open(source.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { return false }
        defer { close(input) }
        var file = stat(), current = stat()
        guard fstat(input, &file) == 0, file.st_dev == pin.1.st_dev else { return false }
        try source.validate(file)
        onEvent(.started(index: currentIndex, staging: nil))
        _ = try checkTransfer(source.url, target, replacing: false, expected: false)
        try source.validate()
        guard stat(folder.path, &current) == 0, current.st_dev == pin.1.st_dev, current.st_ino == pin.1.st_ino else {
            throw POSIXError(.ESTALE)
        }
        guard fclonefileat(input, pin.0, selection.name, UInt32(CLONE_ACL)) == 0 else {
            if errno == EEXIST { throw POSIXError(.EEXIST) }
            // A second started event supplies the real staging URL if cloning is unavailable.
            return false
        }
        placedCurrentItem = true
        onEvent(.placed(index: currentIndex, target: target))
        selection.undo = recordsUndo()
        progress.doneBytes += file.st_size
        progress.nonTransferredBytes += file.st_size
        return true
    }

    /// The coordinator owns the shared control's lifetime. Each worker exclusively
    /// publishes one fresh target, using normal resumable staging for byte copies.
    private func copyIndependentFile(_ file: SelectedFile, in batch: Selection) {
        let folder = batch.folder, parent = batch.parent
        let src = file.stamp.url
        placedCurrentItem = false
        let target = file.target
        let source = file.stamp
        do {
            try checkpoint()
            var current = stat()
            guard fstatat(batch.fd, file.name, &current, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw POSIXError(.EEXIST) }
            guard stat(folder.path, &current) == 0, current.st_dev == parent.st_dev, current.st_ino == parent.st_ino else {
                throw POSIXError(.ESTALE)
            }
            let crossing = try checkTransfer(src, target, replacing: false)
            onResolvedTarget?(currentIndex, target, false)
            if onIncoming != nil { pendingIncoming = (src, target, Date(), progress.doneBytes, false) }
            defer { if pendingIncoming?.emitted == true { onIncoming?(nil, 0) } }
            if !crossing, allowsClone, try publishClone(file, folder: folder, pin: (batch.fd, parent)) {
                file.cloned = true
            } else {
                // A failed clone must not multiply the memory budget of the byte pipeline.
                batch.byteSlots.wait()
                defer { batch.byteSlots.signal() }
                try checkpoint()
                try source.validate()
                guard !Self.itemExists(at: target), errno == ENOENT else { throw POSIXError(.EEXIST) }
                try selectedNames.validateCopy(src, to: target, cancellation: control.asDiskCancellation())
                mergeParents.append((folder, parent))
                try validateTransferParents()
                sizes[src] = source.length
                longestInsidePaths[src] = 0
                let output = try place(src, at: target, replacing: false, crossing: crossing, reviewed: [source])
                results.append(output)
            }
            publish(force: true)
            onEvent(.finished(index: currentIndex, outcome: .done))
        } catch FileOperationError.interrupted {
            return
        } catch FileOperationError.cancelled {
            onEvent(.finished(index: currentIndex, outcome: .cancelled))
        } catch {
            record(error, for: src, target: target)
            onEvent(.finished(index: currentIndex, outcome: .failed))
        }
    }

    private var undoRecord: UndoRecord? {
        switch kind {
        case .copy, .link: return created.isEmpty ? nil : .created(created)
        case .move: return moved.isEmpty ? nil : .moved(moved.map { (from: $0.0, to: $0.1) })
        case .trash: return trashed.isEmpty ? nil : .trashed(trashed.map { (original: $0.0, inTrash: $0.1) })
        case .delete: return nil
        }
    }

    private func process(_ src: URL) throws {
        switch kind {
        case .copy, .move, .link:
            guard let dest = destinationFolder else { return }
            // The destination is where the items go, so it is resolved fully: dropping a folder onto a symlink to
            // itself must count as "into itself" (a copy would otherwise recurse until the disk is full).
            // A regular file cannot contain its destination. Avoid two realpath walks per selected
            // file, but check the live type here instead of trusting an earlier inventory.
            var sourceInfo = stat()
            let regular = kind == .copy && lstat(src.path, &sourceInfo) == 0 && sourceInfo.st_mode & S_IFMT == S_IFREG
            if kind != .link && !regular && FilePath(entry: src).contains(FilePath(canonical: dest)) {
                throw FileOperationError.intoItself(src.exactFileName)
            }
            if let r = try transfer(src, into: dest) {
                results.append(r)
                // A merged/filtered move may publish a destination but retain skipped source children.
                if kind == .move, r != src, !Self.itemExists(at: src) { movedItems[src] = r }
            }
        case .trash:
            do {
                try checkShare("removal", src, src)
                if let out = try trashItem(src) { trashed.append((src, out)) }
            } catch  where Self.isTrashUnsupportedError(error) {
                untrashable.append(src)
            }
        case .delete:
            try checkShare("removal", src, src)
            try fm.removeItem(at: src)
        }
    }

    /// Keep denied items for reporting. Queued local transfers have no administrator fallback.
    private func record(_ error: Error, for src: URL, target: URL?) {
        if !(error is LocalMoveRemovalReceipt.Retained || error is FilePublication.Retained), FileErrorKind.classify(error) == .permission {
            denied.append(src)
            if let t = target { deniedTargets[src] = t }
            guard validateTransfer != nil else { return }
        }
        firstError = firstError ?? error
        var message = Self.describe(error)
        if let target, deniedTargets[src] == target, Self.itemExists(at: target), !placedCurrentItem {
            message += " The transfer was denied and the existing item was left unchanged."
        }
        errors.append(message)
        failures.append(TransferFailure(source: src, message: message))
    }

    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// The volume has no Trash (NSFeatureUnsupportedError from `trashItem`).
    public static func isTrashUnsupportedError(_ error: Error) -> Bool {
        let n = error as NSError
        return n.domain == NSCocoaErrorDomain && n.code == NSFeatureUnsupportedError
    }

    private func publish(force: Bool = false) {
        let now = Date()
        if force || now.timeIntervalSince(lastPublish) > publishInterval {
            lastPublish = now
            // Fast files should neither load display metadata nor enqueue a flash of a placeholder each.
            if let incoming = pendingIncoming, !incoming.emitted, now.timeIntervalSince(incoming.began) >= 0.1,
                let onIncoming, let item = FileItem.load(incoming.source)
            {
                pendingIncoming?.emitted = true
                onIncoming(
                    FileItem(
                        url: incoming.target, name: incoming.target.exactFileName, isDirectory: item.isDirectory,
                        isSymlink: item.isSymlink, isHidden: incoming.target.exactFileName.hasPrefix("."),
                        isPackage: item.isPackage, isApplication: item.isApplication, size: size(of: incoming.source),
                        modificationDate: item.modificationDate, contentType: item.contentType), incoming.base)
            }
            onProgress(progress)
        }
    }

    // MARK: Transfer (copy / move / link)

    private enum Placement { case new, replace, merge }

    /// Capture the actual directory entry, including a leaf link, before waiting for a decision.
    private struct EntryStamp {
        let url: URL
        private var value = stat()

        init(_ url: URL) throws {
            self.url = url
            guard lstat(url.path, &value) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ESTALE) }
        }

        var device: dev_t { value.st_dev }
        var length: Int64 { value.st_size }
        var regular: Bool { value.st_mode & S_IFMT == S_IFREG }

        func identifies(_ other: stat) -> Bool {
            value.st_dev == other.st_dev && value.st_ino == other.st_ino
                && value.st_mode & S_IFMT == other.st_mode & S_IFMT
        }

        func validate() throws {
            var now = stat()
            guard lstat(url.path, &now) == 0 else { throw POSIXError(.ESTALE) }
            try validate(now)
        }

        func validate(_ now: stat) throws {
            guard now.st_dev == value.st_dev, now.st_ino == value.st_ino,
                now.st_mode == value.st_mode, now.st_size == value.st_size,
                now.st_ctimespec.tv_sec == value.st_ctimespec.tv_sec,
                now.st_ctimespec.tv_nsec == value.st_ctimespec.tv_nsec
            else { throw FileOperationError.failed("An item changed while waiting. Review the files and try again.") }
        }
    }

    /// Keep the reviewed route fixed across conflict dialogs, staging, retries and removal.
    private func checkTransfer(_ source: URL, _ target: URL, replacing: Bool, expected: Bool? = nil) throws -> Bool {
        try checkpoint()
        try checkShare("validate", source, target)
        guard let validateTransfer else {
            return expected ?? (kind == .move && !Self.sameVolume(source, target.deletingLastPathComponent()))
        }
        let crossing = try validateTransfer(currentIndex, source, target, replacing)
        if let expected, crossing != expected {
            throw FileOperationError.failed("The transfer volume changed. Review the destination and retry.")
        }
        try checkpoint()
        return crossing
    }

    /// Copies/moves/links one item into `folder`, asking about conflicts. Returns the resulting URL
    /// (nil when skipped or denied).
    private func transfer(_ src: URL, into folder: URL) throws -> URL? {
        try checkpoint()
        try validateTransferParents()
        placedCurrentItem = false
        if (kind == .copy || kind == .move), control.policy.excludes(src, sources: sources) {
            control.recordExcluded(src); return nil
        }
        if let target = completedTransfers[src], Self.itemExists(at: target) {
            progress.doneBytes += size(of: src)
            progress.nonTransferredBytes += size(of: src)
            progress.doneFiles += fileCounts[src] ?? 1
            knownConflicts.remove(src)
            return target
        }
        // Moving an item to the folder it is already in: nothing to do, but it is still the result.
        if kind == .move && FilePath.sameItem(folder.appendingPathComponent(src.exactFileName), src) {
            return src
        }
        if renameOnly.remove(src) != nil,
            Self.itemExists(at: folder.appendingPathComponent(src.exactFileName))
                || (transferPlan.isEmpty ? !Self.sameVolume(src, folder) : transferPlan[currentIndex].crossVolume)
        {
            // A target or mount may have changed since preparation; recover the full conflict/copy inventory.
            sizes[src] = nil
            progress.totalFiles -= fileCounts[src] ?? 0
            progress.totalFolders -= folderCounts[src] ?? 0
            fileCounts[src] = nil; folderCounts[src] = nil
            _ = try inventory(src, target: folder.appendingPathComponent(src.exactFileName))
        }
        // Avoid offering overwrite or merge when even a fresh destination would be denied.
        if validateTransfer != nil {
            _ = try checkTransfer(src, folder.appendingPathComponent(src.exactFileName), replacing: false)
        }
        var reviewed: [EntryStamp] = []
        guard let (target, placement) = try resolveTarget(for: src, in: folder, reviewed: &reviewed) else { return nil }
        if depth == 0 { onResolvedTarget?(currentIndex, target, placement == .replace) }
        let tracksIncoming = depth == 0 && onIncoming != nil && (kind == .copy || kind == .move)
        if tracksIncoming { pendingIncoming = (src, target, Date(), progress.doneBytes, false) }
        defer {
            if tracksIncoming {
                let incoming = pendingIncoming
                pendingIncoming = nil
                if incoming?.emitted == true { onIncoming?(nil, incoming?.base ?? 0) }
            }
        }
        do {
            let crossing = try checkTransfer(src, target, replacing: placement == .replace)
            if kind == .copy || (kind == .move && crossing) {
                try selectedNames.validateCopy(
                    src, to: target, cancellation: control.asDiskCancellation(),
                    excluded: { self.control.policy.excludes($0, sources: self.sources) })
            }
            if !control.policy.exclusions.isEmpty, placement == .new, let item = Self.transferItem(src), item.isDirectory, !item.isSymlink {
                // A filtered move can remove the empty source folder during merge. Keep its complete
                // metadata separately, so ACLs, xattrs, modes and dates survive even in that case.
                // Keep it next to the destination, outside the source even when the source is /tmp.
                let metadata = folder.appendingPathComponent(".porpoise-folder-metadata-" + UUID().uuidString)
                _ = try checkTransfer(src, target, replacing: false, expected: crossing)
                try validateTransferParents()
                try fm.createDirectory(at: metadata, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: metadata) }
                let savedMetadata = copyMetadata(src, metadata)
                guard savedMetadata || allowMetadataFailure() else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                _ = try checkTransfer(src, target, replacing: false, expected: crossing)
                try validateTransferParents()
                try fm.createDirectory(at: target, withIntermediateDirectories: false)
                let createdStart = created.count
                try merge(src, into: target, folderMetadata: savedMetadata ? metadata : nil)
                if kind == .copy && recordsUndo() {
                    created.removeSubrange(createdStart..<created.count); created.append(target)
                }
                return target
            }
            if placement == .merge {
                try reviewed.forEach { try $0.validate() }
                try validateTransferParents()
                try merge(src, into: target)
                return target
            }
            let result = try place(src, at: target, replacing: placement == .replace, crossing: crossing, reviewed: reviewed)
            completedTransfers[src] = result
            folderNames[folder]?.insert(result.exactFileName)
            return result
        } catch FileOperationError.cancelled {
            throw FileOperationError.cancelled
        } catch FileOperationError.interrupted {
            throw FileOperationError.interrupted
        } catch
            where !(error is LocalMoveRemovalReceipt.Retained || error is FilePublication.Retained) && FileErrorKind.classify(error) == .permission
        {
            record(error, for: src, target: target)
            return nil
        }
    }

    /// Launch Services can be unavailable even when the entry is accessible.
    /// A missing content type must not silently skip a conflict or change link handling.
    private static func transferItem(_ url: URL) -> FileItem? {
        if let item = FileItem.load(url) { return item }
        let keys = FileItem.resourceKeySet.subtracting([.contentTypeKey])
        guard let values = try? url.resourceValues(forKeys: keys),
            values.isSymbolicLink != nil, values.isDirectory != nil
        else { return nil }
        return FileItem.load(url, values: values)
    }

    /// Picks the target URL, asking the user while it exists. nil = skip.
    private func resolveTarget(for src: URL, in folder: URL, reviewed: inout [EntryStamp]) throws -> (URL, Placement)? {
        let name = src.exactFileName
        let candidate = folder.appendingPathComponent(name, isDirectory: false)
        // A missing entry cannot be a duplicate. Preserve dangling-link conflicts via lstat
        // and rely on exclusive publication if another writer wins after this probe.
        if !Self.itemExists(at: candidate), errno == ENOENT { return (candidate, .new) }
        var target = folder.appendingPathComponent(name)
        // Copying onto itself (paste in the same folder) → automatic "copy" name, like Dolphin's Duplicate.
        if FilePath.sameItem(target, src) {
            target = folder.appendingPathComponent(FileFormat.duplicateName(for: src.exactFileName, existing: names(in: folder)))
        }
        var originalSource: EntryStamp?
        while Self.itemExists(at: target) {
            folderNames[folder]?.insert(target.exactFileName)
            if isCancelled { throw FileOperationError.cancelled }
            let sourceStamp: EntryStamp
            if let originalSource {
                try originalSource.validate()
                sourceStamp = originalSource
            } else {
                do { sourceStamp = try EntryStamp(src) } catch POSIXError.ENOENT { return skipped(src) }
                originalSource = sourceStamp
            }
            let entries = try [sourceStamp, EntryStamp(target)]
            let srcItem = Self.transferItem(src)
            let dstItem = Self.transferItem(target)
            guard let source = srcItem, let destination = dstItem else { return skipped(src) }
            let policy = ConflictPolicy(source: source, destination: destination, mergePackages: false)
            // Only worked out when needed: listing the folder for every conflict of a big merge is quadratic.
            let suggestion = { FileFormat.suggestedName(for: src.exactFileName, existing: self.names(in: folder)) }
            let answer = conflictAnswer(source, destination, policy: policy, suggestion: suggestion)
            if answer != .cancel {
                try validateTransferParents()
                try entries.forEach { try $0.validate() }
            }
            var decision = policy.decision(for: answer, suggestedName: suggestion, options: comparisonOptions)
            if decision == .compareContents {
                decision = try identical(source, destination) ? .skip(identical: true) : .replace
            }
            switch decision {
            case .cancel:
                cancel()
                throw FileOperationError.cancelled
            case .skip(let identical): return skipped(src, identical: identical)
            case .rename(let name):
                guard FileActions.isValidName(name) else { throw FileOperationError.failed("“\(name)” is not a valid name.") }
                target = folder.appendingPathComponent(name)  // loop: the new name may exist too
            case .merge: reviewed = entries; return (target, .merge)
            case .replace: reviewed = entries; return try replaceable(target, by: src)
            case .compareContents: preconditionFailure("Content comparison must be resolved before placement")
            }
        }
        if let originalSource {
            try originalSource.validate()
            reviewed = [originalSource]
        }
        return (target, .new)
    }

    private func conflictAnswer(_ s: FileItem, _ d: FileItem, policy: ConflictPolicy, suggestion: () -> String) -> ConflictResolution {
        defer { knownConflicts.remove(s.url) }
        if let choice = policy.automaticResolution(sticky: sticky, rule: conflictRule) { return choice }
        let a = resolveConflict(
            ConflictInfo(
                source: s, destination: d, suggestedName: suggestion(), remainingConflicts: max(1, knownConflicts.count),
                comparisonOptions: comparisonOptions,
                replacedItems: progress.replacedItems, skippedIdenticalItems: progress.skippedIdenticalItems,
                differentItems: inventoryMethod == comparisonOptions.method && inventoryMethod != .content ? differentItems : nil,
                identicalItems: inventoryMethod == comparisonOptions.method && inventoryMethod != .content ? identicalItems : nil,
                sourceFolder: policy.isFolderPair ? childCounts[s.url].map { TransferFolderSummary(itemCount: $0, bytes: sizes[s.url]) } : nil,
                destinationFolder: policy.isFolderPair
                    ? (try? fm.contentsOfDirectory(atPath: d.url.path)).map { TransferFolderSummary(itemCount: $0.count) } : nil))
        if let method = a.comparisonMethod { comparisonOptions.method = method }
        knownConflicts.remove(s.url)
        if a.applyToAll { sticky = a.resolution }
        return a.resolution
    }

    private func skipped(_ src: URL, identical: Bool = false) -> (URL, Placement)? {
        if identical { progress.skippedIdenticalItems += fileCounts[src] ?? 1 }
        progress.doneBytes += size(of: src)
        progress.nonTransferredBytes += size(of: src)
        return nil
    }

    /// Overwriting a folder with something inside it would delete the source too.
    private func replaceable(_ target: URL, by src: URL) throws -> (URL, Placement) {
        if FilePath(entry: target).contains(FilePath(entry: src)) {
            throw FileOperationError.failed("“\(target.exactFileName)” cannot be overwritten by an item inside it.")
        }
        return (target, .replace)
    }

    /// Undo has an exact destination, including when a conflict changed the original name.
    /// Reuse normal staging and verified removal without conflict renaming or replacement.
    package func placeForUndo(at target: URL) throws {
        guard kind == .move, sources.count == 1, let source = sources.first, validateTransfer != nil,
            !Self.itemExists(at: target)
        else { throw CocoaError(.fileWriteFileExists) }
        guard !FilePath(entry: source).contains(FilePath(canonical: target.deletingLastPathComponent())) else {
            throw FileOperationError.intoItself(source.exactFileName)
        }
        let crossing = try checkTransfer(source, target, replacing: false)
        if crossing {
            try selectedNames.validateCopy(source, to: target, cancellation: control.asDiskCancellation())
        }
        _ = try place(source, at: target, replacing: false, crossing: crossing)
    }

    /// Writes `src` to `target`. A copy is written under a hidden name next to the target and takes the target's
    /// name only once complete, so neither a failed nor an interrupted copy ever sits at the target (and a replaced
    /// item is removed only then). Links and moves within a volume are a single step.
    private func place(_ src: URL, at target: URL, replacing: Bool, crossing: Bool, reviewed: [EntryStamp] = []) throws -> URL {
        try checkShare("transfer", src, target)
        let sameVolumeMove = kind == .move && !crossing && shareCheck == nil
        let copying = kind != .link && !sameVolumeMove
        let removal =
            kind == .move && copying
            ? try LocalMoveRemovalReceipt(
                source: src, cancellation: control.asDiskCancellation(),
                onRead: { bytes in
                    self.progress.verifiedBytes += bytes; self.publish()
                }, onCheckpoint: removalCheckpoint) : nil
        let top = depth == 0
        // A path too long for a hidden name next to it is written in place, as before.
        var dest =
            replacing && sameVolumeMove
            ? src
            : replacing
                ? Self.stagingURL(for: target)
                : copying ? Self.copyStagingURL(for: target, of: src, insideLength: longestInsidePaths[src]) ?? target : target
        if shareCheck != nil && copying && dest == target {
            throw FileOperationError.failed("A network transfer needs a private staging name.")
        }
        var resumeFrom: Int64 = 0
        if copying, top, let point = resumePoints[src], Self.itemExists(at: point.staging) {
            dest = point.staging
            resumeFrom = point.offset
        }
        let resumed = resumeFrom > 0 ? try EntryStamp(dest) : nil
        if top { onEvent(.started(index: currentIndex, staging: copying ? dest : nil)) }
        _ = try checkTransfer(src, target, replacing: replacing, expected: crossing)
        try validateTransferParents()
        try reviewed.forEach { try $0.validate() }
        let staging = shareCheck != nil && copying && resumeFrom == 0 ? ShareStaging(dest) : nil
        let rollbackSource = replacing && kind == .copy && dest != src && shareCheck == nil && resumed == nil ? try EntryStamp(src) : nil
        var renamed = false
        var staged: EntryStamp?
        switch kind {
        case .link:
            try fm.createSymbolicLink(at: dest, withDestinationURL: src)
        case .move where sameVolumeMove:
            if dest != src { try FilePublication.renameExclusively(src, to: dest) }
            renamed = true
            progress.doneBytes += size(of: src)  // what was there before the rename
            progress.nonTransferredBytes += size(of: src)
        default:
            let filesBefore = progress.doneFiles, foldersBefore = progress.doneFolders
            let bytesBefore = progress.doneBytes
            let creditsBefore = progress.nonTransferredBytes
            while true {
                do {
                    createdOutput = nil
                    if kind == .copy, shareCheck == nil, allowsClone, control.policy.exclusions.isEmpty,
                        control.policy.bytesPerSecond == 0, let folderCount = folderCounts[src], (1...64).contains(folderCount),
                        let count = fileCounts[src], count >= 64,
                        dest != target, resumeFrom == 0,
                        try ParallelTree.copy(
                            source: src, destination: dest, expectedFiles: count, expectedFolders: folderCount, control: control,
                            progress: { name, files, bytes in
                                self.progress.currentName = name
                                self.progress.doneFiles += files
                                self.progress.doneBytes += bytes
                                self.progress.nonTransferredBytes += bytes
                                self.publish()
                            }, created: { self.createdOutput = $0 })
                    {
                        progress.doneFolders += folderCount
                    } else {
                        try copyItem(src, to: dest, resumeFrom: resumeFrom, report: top, resumed: resumeFrom > 0 ? resumed : nil)
                    }
                    // Capture the publication stamp from the very lookup that proved ownership.
                    let output = try checkOutput(dest)
                    if dest != target { staged = output }
                    break
                } catch FileOperationError.interrupted {
                    throw FileOperationError.interrupted
                } catch {
                    // A long path may force an in-place copy. Preserve a competing
                    // target on EEXIST, but clean up our private staging path.
                    let failure = error as NSError
                    if dest == target && failure.domain == NSPOSIXErrorDomain && failure.code == Int(EEXIST) { throw error }
                    if (try? checkOutput(dest)) != nil { try? fm.removeItem(at: dest) }
                    guard FileErrorKind.classify(error) == .noSpace, let onNoSpace else { throw error }
                    progress.doneFiles = filesBefore
                    progress.doneFolders = foldersBefore
                    progress.doneBytes = bytesBefore
                    progress.nonTransferredBytes = creditsBefore
                    publish(force: true)
                    guard onNoSpace(size(of: src)) else { cancel(); throw FileOperationError.cancelled }
                    _ = try checkTransfer(src, target, replacing: replacing, expected: crossing)
                    resumeFrom = 0
                    try checkpoint()
                    try validateTransferParents()
                    try reviewed.forEach { try $0.validate() }
                }
            }
        }
        if !copying, dest != target { staged = try EntryStamp(dest) }
        func validatePublication() throws {
            try validateTransferParents()
            try reviewed.forEach { try $0.validate() }
            try staged?.validate()
        }
        func discardStaging() {
            guard dest != src, let staged, (try? staged.validate()) != nil else { return }
            if let rollbackSource, (try? rollbackSource.validate()) == nil { return }
            try? fm.removeItem(at: dest)
        }
        try staging?.pin()
        do { try checkShare("publication", src, target) } catch {
            staging?.discardIfUnchanged()
            throw error
        }
        if replacing {
            do {
                _ = try checkTransfer(src, target, replacing: true, expected: crossing)
                try validatePublication()
                try FilePublication.replace(
                    dest, at: target,
                    discardRestoredCopy: {
                        guard let rollbackSource else { return false }
                        return (try? rollbackSource.validate()) != nil
                    },
                    dispose: { previous in
                        if let disposeReplacedItem { try disposeReplacedItem(previous, target) } else { try fm.removeItem(at: previous) }
                    }, checkpoint: publicationCheckpoint)
            } catch {
                if error is FilePublication.Retained { throw error }
                if renamed {
                    if dest != src { try? FilePublication.renameExclusively(dest, to: src) }
                } else {
                    discardStaging()
                }
                throw error
            }
        } else if dest != target {
            do {
                _ = try checkTransfer(src, target, replacing: false, expected: crossing)
                try validatePublication()
            } catch {
                discardStaging()
                throw error
            }
            do { try FilePublication.renameExclusively(dest, to: target) } catch {
                let code = (error as? POSIXError)?.code.rawValue ?? EIO
                discardStaging()
                throw NSError(
                    domain: NSPOSIXErrorDomain, code: Int(code),
                    userInfo: [NSLocalizedDescriptionKey: "Could not copy “\(src.exactFileName)”: \(String(cString: strerror(code)))"])
            }
        }
        progress.copiedItems += max(1, fileCounts[src] ?? 1)
        if replacing { progress.replacedItems += fileCounts[src] ?? 1 }
        placedCurrentItem = true
        if top { onEvent(.placed(index: currentIndex, target: target)) }
        if kind == .move {
            // A published copy does not authorize deleting a newer source generation.
            if !renamed, let removal {
                progress.phase = .verifying
                progress.verifiedBytes = 0
                publish(force: true)
                defer { progress.phase = .transferring }
                do {
                    _ = try checkTransfer(src, target, replacing: false, expected: crossing)
                    try checkShare("removal", src, target)
                    try removal.removeSource(afterVerifying: target)
                } catch is CancellationError {
                    progress.retainedCopies += 1
                    publish(force: true)
                    try checkpoint()
                    throw CancellationError()
                } catch FileOperationError.cancelled {
                    progress.retainedCopies += 1
                    publish(force: true)
                    throw FileOperationError.cancelled
                }
            }
            if recordsUndo(replacing: replacing) { moved.append((src, target)) }
        } else if recordsUndo(replacing: replacing) {
            created.append(target)
        }
        return target
    }

    /// Try a direct clone for regular files of any size before setting up copyfile's recursive callbacks.
    /// Large files can pause and resume (`resumeFrom` bytes already there) when cloning isn't possible.
    private func copyItem(_ src: URL, to dest: URL, resumeFrom: Int64, report: Bool, resumed: EntryStamp?) throws {
        var st = stat()
        guard lstat(src.path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ESTALE) }
        if st.st_mode & S_IFMT == S_IFDIR, FilePath(entry: src).contains(FilePath(canonical: dest.deletingLastPathComponent())) {
            throw FileOperationError.intoItself(src.exactFileName)
        }
        let size = Int64(st.st_size)
        guard st.st_mode & S_IFMT == S_IFREG else { return try copyRecursively(src, to: dest) }
        if resumeFrom == 0, allowsClone, control.policy.bytesPerSecond == 0,
            clonefile(src.path, dest.path, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0
        {
            try rememberOutput(dest)
            progress.doneBytes += size
            progress.nonTransferredBytes += size
            publish()
            return
        }
        // Keep a descriptor through final sync even for tiny files on the USB
        // filesystems. It also witnesses FAT file IDs changing on allocation.
        guard
            acceptsMetadataLoss || size >= resumableSize || control.policy.bytesPerSecond > 0
                || CopyStorage.needsStagedWrites(dest.deletingLastPathComponent())
        else {
            return try copyRecursively(src, to: dest)
        }
        try copyInChunks(src, to: dest, source: st, from: resumeFrom, report: report, resumed: resumed)
    }

    /// Benchmarks can exercise both paths on the same pair of volumes.
    package var pipelineOverride: Bool?

    /// A regular file copied a chunk at a time, stopping between chunks while paused. Interrupted, the bytes
    /// written so far stay (flushed, and reported with `.copied`) for a later job to continue from.
    private func copyInChunks(_ src: URL, to dest: URL, source: stat, from start: Int64, report: Bool, resumed: EntryStamp?) throws {
        func posix(_ what: String, code: Int32 = errno) -> NSError {
            return NSError(
                domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "Could not copy “\(src.exactFileName)”: \(String(cString: strerror(code)))"])
        }
        let input = open(src.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw posix("open") }
        defer { close(input) }
        func checkSource(atPath: Bool) throws {
            var current = stat()
            let result = atPath ? lstat(src.path, &current) : fstat(input, &current)
            guard result == 0 else { throw posix("stat") }
            guard current.st_mode & S_IFMT == S_IFREG, current.st_dev == source.st_dev, current.st_ino == source.st_ino,
                current.st_size == source.st_size, current.st_mtimespec.tv_sec == source.st_mtimespec.tv_sec,
                current.st_mtimespec.tv_nsec == source.st_mtimespec.tv_nsec,
                current.st_ctimespec.tv_sec == source.st_ctimespec.tv_sec, current.st_ctimespec.tv_nsec == source.st_ctimespec.tv_nsec
            else { throw POSIXError(.ESTALE) }
        }
        try checkSource(atPath: false)
        var offset: Int64 = 0
        let output: Int32
        if start > 0 {
            output = open(dest.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard output >= 0 else { throw posix("open") }
            var ds = stat()
            guard let resumed, fstat(output, &ds) == 0, ds.st_mode & S_IFMT == S_IFREG, ds.st_nlink == 1,
                ds.st_dev != source.st_dev || ds.st_ino != source.st_ino,
                (try? resumed.validate(ds)) != nil
            else {
                close(output)
                throw POSIXError(.ESTALE)
            }
            // Only what was written before (and flushed) counts.
            offset = min(start, Int64(ds.st_size))
            guard ftruncate(output, off_t(offset)) == 0, lseek(input, off_t(offset), SEEK_SET) == off_t(offset),
                lseek(output, off_t(offset), SEEK_SET) == off_t(offset)
            else {
                close(output)
                throw posix("seek")
            }
        } else {
            output = open(dest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw posix("create") }
        }
        var outputOpen = true
        defer { if outputOpen { close(output) } }
        var opened = stat()
        guard fstat(output, &opened) == 0 else { throw posix("stat") }
        createdOutput = opened
        func refreshOutput() throws {
            var current = stat()
            guard fstat(output, &current) == 0 else { throw posix("stat") }
            createdOutput = current
            try checkOutput(dest)
        }
        // On interruption the caller must also compare the path with the last
        // descriptor identity before removing a partial copy.
        defer { if outputOpen { try? refreshOutput() } }
        try checkOutput(dest)
        progress.doneBytes += offset
        progress.nonTransferredBytes += offset
        publish()
        let limited = control.policy.bytesPerSecond > 0
        let remaining = source.st_size - offset
        let adaptive = !limited && chunkDelay == 0 && remaining >= 16 << 20
        let route = adaptive ? CopyStorage.route(source: src, destination: dest) : nil
        let initial = route?.initialBlock ?? (shareCheck == nil && !limited && chunkDelay == 0 ? 512 << 10 : Self.chunkSize)
        var lastReport = Date()
        func reportPoint() throws {
            guard report else { return }
            try control.withDriveFlush { try syncOutput(output) }
            onEvent(.copied(index: currentIndex, point: ResumePoint(staging: dest, offset: offset)))
            lastReport = Date()
        }
        do {
            try CopyBytePipeline.transfer(
                input: input, output: output, bytes: remaining, initial: initial, maximum: route?.maxBlock ?? initial,
                overlap: adaptive && (pipelineOverride ?? route?.pipeline ?? false), adaptive: adaptive,
                checkpoint: checkpoint,
                beforeWrite: { count in
                    if limited { try control.throttle(bytes: Int64(count)) } else { try checkpoint() }
                },
                didWrite: { count in
                    offset += Int64(count)
                    progress.doneBytes += Int64(count)
                    publish()
                    if report && Date().timeIntervalSince(lastReport) > 1 { try reportPoint() }
                    if chunkDelay > 0 { Thread.sleep(forTimeInterval: chunkDelay) }
                })
            try checkpoint()
        } catch let failure as POSIXError {
            throw posix("transfer", code: failure.code.rawValue)
        } catch FileOperationError.interrupted {
            try reportPoint()
            throw FileOperationError.interrupted
        }
        guard offset == source.st_size else { throw POSIXError(.ESTALE) }
        // Metadata is path-based. Never publish bytes from the open file with permissions or
        // attributes from a replacement that appeared while copying or handling a prompt.
        try refreshOutput()
        try checkSource(atPath: true)
        var fs = statfs()
        guard fstatfs(output, &fs) == 0 else { throw posix("statfs") }
        let needsFlush = CopyStorage.requiresFlush(fs) || flushCopyOutput != nil
        // On removable filesystems the metadata call itself can drain buffered
        // data. Keep any permission prompt outside the drive wait.
        let preserved = needsFlush ? control.withDriveFlush { copyMetadata(src, dest) } : copyMetadata(src, dest)
        if !preserved, validateTransfer != nil, !allowMetadataFailure() {
            throw FileOperationError.failed("Could not preserve metadata for “\(src.exactFileName)”. The original was kept.")
        }
        // Metadata can dirty the file again after a resume checkpoint.
        // Recheck both identities after the potentially blocking flush.
        if needsFlush {
            try control.withDriveFlush { try (flushCopyOutput ?? syncOutput)(output) }
        }
        try checkSource(atPath: true)
        try refreshOutput()
        // Never retry close. The descriptor number can already belong to another worker.
        outputOpen = false
        guard closeCopyOutput(output) == 0 else { throw posix("close") }
    }

    /// "Write Into": transfers the children one by one; a failing child doesn't stop the others.
    private func merge(_ src: URL, into target: URL, folderMetadata: URL? = nil) throws {
        var destination = stat()
        guard lstat(target.path, &destination) == 0, destination.st_mode & S_IFMT == S_IFDIR else {
            throw FileOperationError.failed("The destination folder changed before the merge.")
        }
        let removal =
            kind == .move
            ? try LocalMoveRemovalReceipt(
                source: src, directoryOnly: true, cancellation: control.asDiskCancellation(), onCheckpoint: removalCheckpoint) : nil
        var source = stat()
        guard lstat(src.path, &source) == 0, source.st_mode & S_IFMT == S_IFDIR else {
            throw FileOperationError.failed("The source folder changed before the merge.")
        }
        mergeParents.append((src, source))
        mergeParents.append((target, destination))
        depth += 1
        defer { depth -= 1; mergeParents.removeLast(2) }
        let children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil).sorted { $0.exactFileName < $1.exactFileName }
        var transferred: Set<URL> = []
        for child in children {
            try checkpoint()
            do {
                let result = try autoreleasepool { try transfer(child, into: target) }
                if result != nil, completedTransfers[child] != nil || !Self.itemExists(at: child) { transferred.insert(child) }
            } catch FileOperationError.cancelled {
                throw FileOperationError.cancelled
            } catch FileOperationError.interrupted {
                throw FileOperationError.interrupted
            } catch {
                firstError = firstError ?? error
                errors.append(Self.describe(error))
                failures.append(TransferFailure(source: child, message: Self.describe(error)))
            }
        }
        try validateTransferParents()
        if let folderMetadata {
            _ = try checkTransfer(src, target, replacing: false)
            var current = stat()
            guard lstat(target.path, &current) == 0, current.st_dev == destination.st_dev, current.st_ino == destination.st_ino else {
                throw FileOperationError.failed("The destination folder changed before metadata could be applied.")
            }
            if !copyMetadata(folderMetadata, target), !allowMetadataFailure() {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        // A merged move leaves the source folder empty; rmdir() refuses if anything is left behind.
        if kind == .move {
            try removal?.verifyDirectoryIdentity()
            let remaining = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)
            if remaining.isEmpty {
                _ = try checkTransfer(src, target, replacing: false)
                var current = stat()
                guard lstat(target.path, &current) == 0, current.st_dev == destination.st_dev, current.st_ino == destination.st_ino else {
                    throw FileOperationError.failed("The destination folder changed. The source folder was kept.")
                }
                try removal?.removeEmptyDirectory()
            } else if remaining.contains(where: { !children.contains($0) || transferred.contains($0) }) {
                throw FileOperationError.failed("Copy published; source retained because new items appeared in the source folder.")
            }
        }
    }

    /// copyfile() with byte progress and cancellation; clones on APFS when possible. Never overwrites
    /// (COPYFILE_EXCL) and removes a partial copy when it fails.
    private func copyRecursively(_ src: URL, to dst: URL) throws {
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), ctx)
        let cb: copyfile_callback_t = { what, stage, state, src, _, ctx in
            guard let ctx else { return COPYFILE_CONTINUE }
            let job = Unmanaged<FileJob>.fromOpaque(ctx).takeUnretainedValue()
            // A recursive copy creates the destination root before walking children.
            if let output = job.copyingTo, job.createdOutput == nil,
                stage == COPYFILE_PROGRESS || stage == COPYFILE_FINISH
                    || (stage == COPYFILE_START && src.map { String(cString: $0) != job.copyRootPath } == true)
            {
                try? job.rememberOutput(output)
            }
            if stage == COPYFILE_PROGRESS { job.control.waitWhilePaused() }
            if job.isCancelled { return COPYFILE_QUIT }
            if stage == COPYFILE_ERR {
                // In recursive mode errors arrive here. Continuing after a content error would silently
                // skip the item and report an incomplete copy as done (a cross-volume move would then
                // delete the source). Queued transfers also need consent to tolerate metadata errors.
                let code = errno
                if what == COPYFILE_COPY_XATTR || what == COPYFILE_RECURSE_DIR_CLEANUP {
                    if job.validateTransfer == nil || job.allowMetadataFailure() { return COPYFILE_CONTINUE }
                }
                job.copyFailure = (code, src.map { String(cString: $0) })
                return COPYFILE_QUIT
            }
            if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                do { try job.control.throttle(bytes: max(0, Int64(copied) - job.currentFileCopied)) } catch { return COPYFILE_QUIT }
                job.dataProgress(Int64(copied))
            } else if what == COPYFILE_COPY_DATA && stage == COPYFILE_FINISH {
                job.fileFinished()
            } else if what == COPYFILE_RECURSE_DIR && stage == COPYFILE_FINISH {
                job.progress.doneFolders += 1
            } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START, let s = src {
                let name = String(cString: strrchr(s, 47).map { UnsafePointer($0.advanced(by: 1)) } ?? s)
                // copyfile reads packed attributes through the counterpart. Do not also publish its
                // generated sidecar as ordinary data during folder recursion (including onto APFS).
                if name.hasPrefix("._") {
                    let path = String(cString: s)
                    let url = URL(fileURLWithPath: path, isDirectory: false)
                    if path != job.copyRootPath,
                        FileJob.itemExists(at: url.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst(2)))),
                        CopyVerification.isGeneratedAppleDouble(url)
                    {
                        return COPYFILE_SKIP
                    }
                }
                job.progress.currentName = name
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(cb, to: UnsafeRawPointer.self))
        let flags = copyfile_flags_t(
            COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL
                | (allowsClone && control.policy.bytesPerSecond == 0 ? COPYFILE_CLONE : 0))
        currentFileBase = progress.doneBytes
        currentFileCopied = 0
        copyFailure = nil
        copyRootPath = src.path
        copyingTo = dst
        defer { copyingTo = nil }
        if copyfile(src.path, dst.path, state, flags) != 0 || copyFailure != nil {
            let code = copyFailure?.code ?? errno
            let failed = copyFailure?.path.map { ($0 as NSString).lastPathComponent } ?? src.exactFileName
            // Only the owner of a verified partial output may clean it up.
            if isInterrupted, (try? checkOutput(dst)) != nil { try? fm.removeItem(at: dst) }
            if isInterrupted { throw FileOperationError.interrupted }
            if isCancelled { throw FileOperationError.cancelled }
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [
                    NSLocalizedDescriptionKey: "Could not copy “\(failed)”: \(String(cString: strerror(code)))"
                ])
        }
        try rememberOutput(dst)
        // Clones report no data progress; account for the bytes anyway.
        let expected = size(of: src)
        if progress.doneBytes < currentFileBase + expected {
            progress.nonTransferredBytes += currentFileBase + expected - progress.doneBytes
            progress.doneBytes = currentFileBase + expected
        }
        publish()
    }

    fileprivate func dataProgress(_ copied: Int64) {
        progress.doneBytes += max(0, copied - currentFileCopied)
        currentFileCopied = copied
        publish()
    }

    fileprivate func fileFinished() { currentFileCopied = 0; progress.doneFiles += 1 }

    // MARK: Helpers

    private func names(in folder: URL) -> Set<String> {
        if let cached = folderNames[folder] { return cached }
        let names = Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
        folderNames[folder] = names
        return names
    }

    /// Exists, including dangling symlinks (which `fileExists` reports as missing).
    public static func itemExists(at url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// Hidden sibling a new copy is written to, within the limits on names and paths (nil when the folder's path
    /// leaves no room).
    static func copyStagingURL(for target: URL, of src: URL, insideLength: Int? = nil) -> URL? {
        var name = Substring(target.exactFileName)
        while name.utf8.count > 200 { name = name.dropLast() }
        let url = target.deletingLastPathComponent().appendingPathComponent(
            ".\(name).porpoise-\(UUID().uuidString.prefix(8))", isDirectory: false)
        // A folder's insides get longer paths under the hidden name: its deepest one must still fit.
        var inside = insideLength ?? 0
        var st = stat()
        if insideLength == nil, lstat(src.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR {
            let e = FileManager.default.enumerator(atPath: src.path)
            while let length = autoreleasepool(invoking: { (e?.nextObject() as? String).map { $0.utf8.count + 1 } }) {
                inside = max(inside, length)
            }
        }
        return url.path.utf8.count + inside < Int(PATH_MAX) - 1 ? url : nil
    }

    /// Hidden sibling used while an overwrite is in progress.
    static func stagingURL(for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".\(target.exactFileName).porpoise-\(UUID().uuidString.prefix(8))")
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let ka = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let kb = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        guard let x = ka, let y = kb else { return false }
        return x.isEqual(y)
    }

    private func identical(_ source: FileItem, _ destination: FileItem) throws -> Bool {
        var left = TransferComparison.entry(source), right = TransferComparison.entry(destination)
        if comparisonOptions.method == .content, left.kind == .file, right.kind == .file, left.size == right.size {
            left.hash = try digest(source.url)
            right.hash = try digest(destination.url)
        }
        return TransferComparator.statusOf(left, right, options: comparisonOptions) == .same
    }

    private func digest(_ url: URL) throws -> String {
        try checkpoint()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var before = stat(), after = stat()
        guard fstat(file.fileDescriptor, &before) == 0 else { throw FileOperationError.failed("Could not read “\(url.exactFileName)”.") }
        var hasher = ChecksumHasher(.sha256)
        while true {
            try checkpoint()
            let count = try autoreleasepool {
                let data = try file.read(upToCount: 1 << 20) ?? Data()
                hasher.update(data)
                return data.count
            }
            if count == 0 { break }
        }
        guard fstat(file.fileDescriptor, &after) == 0, before.st_ino == after.st_ino, before.st_size == after.st_size,
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
        else { throw FileOperationError.failed("“\(url.exactFileName)” changed while comparing; try again.") }
        return hasher.finalize()
    }

    private var fileCounts: [URL: Int] = [:]
    private var folderCounts: [URL: Int] = [:]
    private var inventoryCountsComplete = true

    // Packed sidecars and filesystem-specific enumeration rules stay on the Foundation path.
    private func localAPFS(_ folder: URL) -> Bool {
        var volume = statfs()
        guard statfs(folder.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        return withUnsafeBytes(of: volume.f_fstypename) { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }
    }

    /// Inventory without following directory symlinks. Cancellation/pause remains responsive while counting.
    @discardableResult
    private func inventory(_ url: URL, target: URL?) throws -> Int64 {
        try checkpoint()
        if control.policy.excludes(url, sources: sources) { sizes[url] = 0; fileCounts[url] = 0; folderCounts[url] = 0; return 0 }
        if inventoryDelay > 0 { Thread.sleep(forTimeInterval: inventoryDelay) }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { inventoryCountsComplete = false; return 0 }
        let targetExists = target.map { Self.itemExists(at: $0) } ?? false
        if targetExists || st.st_mode & S_IFMT != S_IFREG { requiresSerialCopy = true }
        if let target, targetExists, !FilePath.sameItem(url, target) {
            knownConflicts.insert(url)
            if st.st_mode & S_IFMT != S_IFDIR, inventoryMethod != .content, let source = Self.transferItem(url),
                let destination = Self.transferItem(target)
            {
                let status = TransferComparator.statusOf(
                    TransferComparison.entry(source), TransferComparison.entry(destination), options: comparisonOptions)
                if status == .same { identicalItems += 1 } else { differentItems += 1 }
            }
        }
        let directory = st.st_mode & S_IFMT == S_IFDIR
        var bytes: Int64 = directory || st.st_mode & S_IFMT == S_IFLNK ? 0 : Int64(st.st_size)
        var files = directory ? 0 : 1
        var folders = directory ? 1 : 0
        if directory {
            directorySources.insert(url)
            progress.totalFolders += 1
            var longest = 0
            // A new tree has no child conflicts. Read leaf lengths in bulk, retaining only
            // directory summaries. Publication still checks for a destination that appeared late.
            if kind == .copy, !targetExists, target != nil, control.policy.exclusions.isEmpty, inventoryDelay == 0,
                localAPFS(url), let entries = try? PhysicalTreeScanner.inventory(url, cancellation: control.asDiskCancellation())
            {
                try checkpoint()
                childCounts[url] = entries.count
                for child in entries {
                    try checkpoint()
                    let name = child.name
                    if let directory = child.directory {
                        bytes += try inventory(directory, target: target?.appendingPathComponent(name, isDirectory: false))
                        files += fileCounts[directory] ?? 0
                        folders += folderCounts[directory] ?? 0
                    } else {
                        let length = child.bytes
                        bytes += length
                        files += 1
                        progress.totalFiles += 1
                        progress.totalBytes += length
                        progress.currentName = name
                        publish()
                    }
                    longest = max(longest, name.utf8.count + 1 + (child.directory.flatMap { longestInsidePaths[$0] } ?? 0))
                }
            } else {
                try checkpoint()
                let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                childCounts[url] = children.count
                for child in children {
                    bytes += try autoreleasepool { try inventory(child, target: target?.appendingPathComponent(child.exactFileName)) }
                    files += fileCounts[child] ?? 0
                    folders += folderCounts[child] ?? 0
                    longest = max(longest, child.exactFileName.utf8.count + 1 + (longestInsidePaths[child] ?? 0))
                }
            }
            longestInsidePaths[url] = longest
        } else {
            progress.totalFiles += 1
            progress.totalBytes += bytes
        }
        progress.currentName = url.exactFileName
        sizes[url] = bytes
        fileCounts[url] = files
        folderCounts[url] = folders
        publish()
        return bytes
    }

    private func size(of url: URL) -> Int64 {
        if let s = sizes[url] { return s }
        let s = TreeMeasure.measure([url], followTopLevelLink: false, crossVolumes: true)?.bytes ?? 0
        sizes[url] = s
        return s
    }

}

extension FileActions {
    /// Apply the same checked move to forward steps and rollback, preserving partial-history accounting.
    package static func checkedUndo(
        _ record: UndoRecord, trash: ([URL]) throws -> [(original: URL, inTrash: URL)],
        move: (URL, URL) throws -> Void
    ) throws -> UndoRecord? {
        try undo(record, trash: trash, move: move)
    }
}

/// Cleanup must not follow the original path after the export disappears.
/// Pin the directory before copying and the private file before publication.
private final class ShareStaging {
    private let folder: Int32
    private let name: String
    private var descriptor: Int32 = -1
    private var pinned = stat()

    init?(_ file: URL) {
        name = file.exactFileName
        folder = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return nil }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
        if folder >= 0 { close(folder) }
    }

    func pin() throws {
        descriptor = openat(folder, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0, fstat(descriptor, &pinned) == 0 else { throw POSIXError(.ESTALE) }
    }

    func discardIfUnchanged() {
        var current = stat()
        guard descriptor >= 0, pinned.st_mode & S_IFMT == S_IFREG, pinned.st_nlink == 1,
            fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
            current.st_dev == pinned.st_dev, current.st_ino == pinned.st_ino,
            current.st_size == pinned.st_size, current.st_mode == pinned.st_mode, current.st_nlink == 1,
            current.st_ctimespec.tv_sec == pinned.st_ctimespec.tv_sec,
            current.st_ctimespec.tv_nsec == pinned.st_ctimespec.tv_nsec
        else { return }
        _ = unlinkat(folder, name, 0)
    }
}

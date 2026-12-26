import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// One job as the Activity window shows it: waiting in the queue, running, paused, waiting for an answer, or ended.
/// Main thread only.
public final class Activity: Identifiable {
    public enum State: String, Sendable {
        case queued, running, paused, waiting, verifying, completed, failed, cancelled, interrupted

        public var isActive: Bool { self == .running || self == .paused || self == .waiting || self == .verifying }
        public var isEnded: Bool { self == .completed || self == .failed || self == .cancelled || self == .interrupted }
    }

    public let id: UUID
    public let kind: FileOperationKind
    public let sources: [URL]
    public let destination: URL?
    public weak var originWindow: AnyObject?
    /// Automation never gets administrator retries, including Activity Retry and journal recovery.
    public internal(set) var allowsAuthorization = true
    var awaitingAutomationApproval = false
    var automationJournal: JobJournal?
    public internal(set) var incomingItem: FileItem?
    var incomingStartBytes: Int64 = 0
    public var incomingFraction: Double {
        guard let incomingItem else { return 0 }
        return incomingItem.size > 0 ? min(1, Double(max(0, (progress?.doneBytes ?? 0) - incomingStartBytes)) / Double(incomingItem.size)) : fraction
    }
    public internal(set) var state: State = .queued {
        didSet {
            if state != oldValue {
                speedHistory.interrupt()
                driveWait = nil
                lastProgressTime = state == .running && oldValue == .paused ? ProcessInfo.processInfo.systemUptime : nil
            }
        }
    }
    public internal(set) var progress: JobProgress?
    public internal(set) var rate = TransferRate()
    var speedHistory = TransferSpeedHistory()
    public internal(set) var errors: [String] = []
    var failures: [TransferFailure] = []
    public var errorDetails: [TransferFailure] { failures.isEmpty ? errors.map { TransferFailure(source: nil, message: $0) } : failures }
    public internal(set) var verification: CopyVerification.Result?
    public internal(set) var queuedAt = Date()
    public internal(set) var startedAt: Date? {
        didSet {
            if startedAt != nil && oldValue == nil { speedHistory.begin(at: ProcessInfo.processInfo.systemUptime) }
        }
    }
    public internal(set) var finishedAt: Date?
    /// Sources that failed, for Retry.
    public internal(set) var failedSources: [URL] = []
    /// Why it can't pause (remote locations); nil when it can.
    public let pauseUnavailable: String?
    /// The job doing the work (nil for remote transfers, which have their own loop).
    public internal(set) var job: FileJob?
    public let control: JobControl
    var verificationControl: JobControl?
    var verificationCancelled = false
    var remoteComparisonMethod: TransferCompareMethod = .sizeAndDate
    var retryUnsafe = false
    var reviewedTrash = false
    var originalShares: [ShareBinding]?
    var remoteRemaining: [URL] = []
    var remoteResults: [URL] = []
    var retryTransfer: (() -> Void)?

    var localTransfer: Bool { job != nil && (kind == .copy || kind == .move) }
    private var lastProgressTime: TimeInterval?
    private var driveWait: String?

    // Completion of write() only accounts for bytes accepted by the OS.
    // Publication, flushing and move verification can all still fail.
    var pendingTransfer: Bool { localTransfer && state.isActive }
    // A provider can accept all bytes before its commit succeeds, even when
    // there's no local FileJob. Only confirmed success permits a full bar.
    var unconfirmedTransfer: Bool { (kind == .copy || kind == .move) && (state != .completed || hasTransferFailures) }
    public var fraction: Double {
        let logical = progress?.fraction ?? 0
        return unconfirmedTransfer ? min(0.99, logical) : logical
    }

    var transferWait: String? {
        guard state == .running, localTransfer, let p = progress, p.phase == .transferring,
            environmentNotice == nil, notice == nil || notice == transferNoticeText
        else { return nil }
        if let driveWait { return driveWait }
        return p.totalBytes > 0 && p.doneBytes >= p.totalBytes ? "Finishing…" : nil
    }

    /// Called only on the main queue. A blocked worker cannot emit a progress callback.
    /// Keep synthetic timer ticks out of the byte counts, speed samples and journal.
    @discardableResult
    func refreshDriveWait(at time: TimeInterval) -> Bool {
        let previous = driveWait
        driveWait = nil
        guard state == .running, localTransfer, progress?.phase == .transferring,
            environmentNotice == nil, notice == nil || notice == transferNoticeText,
            let lastProgressTime, time - lastProgressTime >= 0.5
        else { return previous != nil }
        if control.isFlushing {
            driveWait = "Flushing to drive…"
        } else if time - lastProgressTime >= 3 && control.policy.bytesPerSecond == 0 {
            driveWait = "Waiting for progress…"
        }
        return previous != driveWait
    }

    func creditProgress(bytes: Int64) {
        if progress == nil {
            progress = JobProgress(
                kind: kind, totalBytes: 0, doneBytes: 0, totalItems: sources.count, doneItems: 0, currentName: "", destination: destination)
        }
        progress?.nonTransferredBytes += max(0, bytes)
    }

    /// Logical completion credits never enter the current session's measured throughput.
    func updateProgress(_ p: JobProgress, at time: TimeInterval) {
        // After a long I/O gap discard the stale ETA. The new rate still includes
        // the time spent waiting for the drive, without counting pauses.
        if driveWait != nil, let previous = progress, let lastProgressTime, time - lastProgressTime >= 3 {
            rate.reset()
            rate.add(bytes: previous.transferredBytes, at: lastProgressTime, items: previous.doneFiles)
        }
        driveWait = nil
        lastProgressTime = time
        if progress?.phase != p.phase { speedHistory.interrupt() }
        progress = p
        if state == .running && p.phase != .transferring { rate.reset() }
        if state == .running && p.phase == .transferring {
            rate.add(bytes: p.transferredBytes, at: time, totalBytes: p.transferBytesTotal, items: p.doneFiles, totalItems: p.totalFiles)
            if notice == nil && environmentNotice == nil { speedHistory.add(bytes: p.transferredBytes, at: time) } else { speedHistory.interrupt() }
        }
    }
    /// Starts it (queued jobs wait for a free slot).
    var start: (() -> Void)?
    /// Whether a journal is kept while it runs (under its id), for resuming after a relaunch (local jobs).
    var isJournaled = false
    /// Where each completed top-level item went (for verification).
    var placed: [Int: URL] = [:]
    /// Copies and moves wait their turn; trashing, deleting and links start at once.
    public var isQueued: Bool { kind == .copy || kind == .move }

    init(
        kind: FileOperationKind, sources: [URL], destination: URL?, job: FileJob?, control: JobControl? = nil, pauseUnavailable: String? = nil,
        id: UUID = UUID()
    ) {
        self.id = id
        self.kind = kind
        self.sources = sources
        self.destination = destination
        self.job = job
        self.control = control ?? job?.control ?? JobControl()
        self.pauseUnavailable = pauseUnavailable
        progress = JobProgress(
            kind: kind, totalBytes: 0, doneBytes: 0, totalItems: sources.count, doneItems: 0, currentName: sources.first.map(Self.name) ?? "",
            destination: destination)
    }

    public var canPause: Bool {
        pauseUnavailable == nil && (state == .running || state == .paused)
    }

    /// "Copying 3 items to Backup"
    var openingName: String?
    var cloudTitle: String?
    var resumeCloudTask: (() -> Void)?

    public var title: String { ActivityPresentation.title(of: self) }

    /// Cloud items have ids in their URLs: their names come from the listing ("Q3", "My Drive").
    public static func name(_ url: URL) -> String {
        PlacesModel.isCloud(url) ? RemoteFS.displayName(for: url) : url.exactFileName
    }

    /// Local preflight results in source order, retained after the job finishes.
    public internal(set) var transferNotices: [TransferNotice] = [] {
        didSet { cachedNoticeText = nil }
    }

    // Progress views read the full review repeatedly. Sources are immutable and
    // conflict decisions and metadata prompts mutate transferNotices on main.
    private var cachedNoticeText: String?
    public var transferNoticeText: String? {
        if let cachedNoticeText { return cachedNoticeText }
        guard !transferNotices.isEmpty else { return nil }
        let text = zip(sources, transferNotices).map { source, notice in
            sources.count == 1 ? notice.message : "“\(source.path)” — \(notice.message)"
        }.joined(separator: "\n")
        cachedNoticeText = text
        return text
    }

    /// A passing condition the transfer is handling by itself ("Slowed down by Google, retrying", "Waiting for
    /// network"): shown instead of the speed until it clears.
    public internal(set) var notice: String? {
        didSet {
            if notice != oldValue { speedHistory.interrupt(); rate.reset() }
        }
    }
    var environmentNotice: String? {
        didSet { if environmentNotice != oldValue { speedHistory.interrupt() } }
    }

    /// One line: speed, amounts and time left while running; the outcome once ended.
    public var statusText: String { ActivityPresentation.status(of: self) }

    public var comparisonMethodTitle: String {
        switch job?.comparisonOptions.method ?? remoteComparisonMethod {
        case .sizeAndDate: return "by size & date"
        case .sizeOnly: return "by size"
        case .content: return "by contents"
        }
    }

    var outcomeText: String {
        switch state {
        case .completed: return errors.isEmpty ? "Completed" : "Completed with errors"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted"
        default: return state.rawValue
        }
    }
}

extension FileOperationsController {
    public static let activityChanged = Notification.Name("PorpoiseActivityChanged")
    /// Ended jobs kept in the list.
    static let endedKept = 200

    /// How many copies and moves run at once (Settings › Activity), at least one.
    public var concurrency: Int {
        get { max(1, Settings.shared.jobsConcurrency) }
        set {
            Settings.shared.jobsConcurrency = max(1, min(8, newValue))
            startQueued()
        }
    }

    func activityDidChange() { NotificationCenter.default.post(name: Self.activityChanged, object: self) }

    func monitorEnvironment(_ activity: Activity) {
        environment.register(
            activity.control,
            network: (activity.sources + [activity.destination].compactMap { $0 }).contains { !$0.isFileURL && LocationKind.of($0) != .archive }
        ) {
            [weak self, weak activity] notice in
            activity?.environmentNotice = notice
            activity?.rate.reset()
            self?.activityDidChange()
        }
    }

    /// Adds `activity` and starts it now, or queues it behind the copies and moves already running.
    func enqueue(_ activity: Activity) {
        activity.originalShares = activity.originalShares ?? shareBindings(activity.sources + [activity.destination].compactMap { $0 })
        activities.append(activity)
        monitorEnvironment(activity)
        // A path-only journal cannot replay a reviewed keeper or app ownership check.
        if let job = activity.job, !activity.reviewedTrash, activity.isQueued || activity.kind == .delete || activity.kind == .trash {
            // Automation brings its approved evidence. Ordinary jobs collect theirs on the journal queue.
            let (id, kind, sources, destination) = (activity.id, activity.kind, activity.sources, activity.destination)
            let resumePoints = job.resumePoints
            let allowsAuthorization = activity.allowsAuthorization
            let approved = activity.automationJournal
            activity.automationJournal = nil
            let bindings = activity.originalShares ?? []
            let created = Date()
            activity.isJournaled = true
            journals.begin {
                var journal = approved ?? JobJournal(id: id, kind: kind, sources: sources, destination: destination)
                journal.id = id
                journal.shares = bindings.isEmpty ? nil : bindings
                journal.created = created
                journal.allowsAuthorization = allowsAuthorization ? nil : false
                // Items resumed from an earlier journal keep their partial copies.
                for (i, item) in journal.items.enumerated() {
                    if let point = resumePoints[item.source] {
                        journal.items[i].staging = point.staging
                        journal.items[i].offset = point.offset
                    }
                }
                return journal
            }
        }
        if !isInterrupting && (!activity.isQueued || runningQueued < concurrency) {
            activity.start?()
        }
        activityDidChange()
    }

    private var runningQueued: Int { activities.filter { $0.isQueued && $0.state.isActive }.count }

    /// Starts queued jobs while there are free slots, in the order of the list.
    func startQueued() {
        guard !isInterrupting else { return }
        for a in activities where a.state == .queued && runningQueued < concurrency { a.start?() }
        activityDidChange()
    }

    /// Marks it running and keeps its numbers current; the job thread's events go to its journal.
    func began(_ activity: Activity) {
        activity.state = .running
        activity.startedAt = Date()
        guard let job = activity.job else { return }
        if activity.localTransfer { monitorDriveWait(activity) }
        job.onIncoming = { [weak activity] item, startBytes in
            DispatchQueue.main.async {
                activity?.incomingItem = item
                activity?.incomingStartBytes = startBytes
                // The following coalesced progress notification publishes this metadata too.
            }
        }
        let store = journals
        let stages = transferStages
        job.removalCheckpoint = { try stages.checkpoint($0) }
        job.publicationCheckpoint = { try stages.publicationCheckpoint($0) }
        let id = activity.id
        let journaled = activity.isJournaled
        job.onEvent = { [weak activity, control = job.control] e in
            if journaled, !store.record(e, id: id) { control.interrupt() }
            if case .placed(let i, let target) = e { DispatchQueue.main.async { activity?.placed[i] = target } }
        }
    }

    private func monitorDriveWait(_ activity: Activity) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak activity] in
            guard let self, let activity, activity.pendingTransfer else { return }
            if activity.refreshDriveWait(at: ProcessInfo.processInfo.systemUptime) { self.activityDidChange() }
            self.monitorDriveWait(activity)
        }
    }

    func progressed(_ activity: Activity, _ p: JobProgress) {
        activity.updateProgress(p, at: ProcessInfo.processInfo.systemUptime)
        activityDidChange()
    }

    /// Ends it: history, journal, verification, then the next queued job. `cause`: the first error behind `errors`,
    /// for the diagnostic event a failed copy or move records (its category only).
    func ended(_ activity: Activity, errors: [String], cause: Error? = nil, failures: [TransferFailure] = []) {
        environment.unregister(activity.control)
        activity.environmentNotice = nil
        let job = activity.job
        activity.incomingItem = nil
        activity.errors = errors
        activity.failures = activity.job?.failures ?? failures
        var pairedCounts: [String: Int] = [:]
        for failure in activity.failures {
            pairedCounts[failure.message, default: 0] += 1
        }
        let unpaired = errors.filter { message in
            guard let count = pairedCounts[message], count > 0 else { return true }
            pairedCounts[message] = count - 1; return false
        }
        activity.failures += unpaired.map { TransferFailure(source: nil, message: $0) }
        if let job { activity.failedSources = job.failedSources }
        if activity.control.isInterrupted {
            activity.state = .interrupted  // the journal stays, for next time
        } else {
            if job?.lostShare == true { activity.retryUnsafe = true }
            if activity.isJournaled && job?.lostShare != true && (activity.allowsAuthorization || errors.isEmpty) {
                journals.remove(activity.id)
            }
            if activity.control.isCancelled {
                activity.state = .cancelled
            } else if activity.reviewedTrash && !errors.isEmpty {
                activity.state = .failed
            } else if !errors.isEmpty && (job?.results.isEmpty ?? activity.remoteResults.isEmpty) && activity.kind != .delete
                && activity.kind != .trash
            {
                activity.state = .failed
            } else {
                activity.state = .completed
            }
        }
        activity.finishedAt = Date()
        if !errors.isEmpty, activity.kind == .copy || activity.kind == .move, activity.state == .failed || activity.state == .completed {
            if let cause {
                Diagnostics.shared.record(.transferFailed, error: cause)
            } else {
                Diagnostics.shared.record(.transferFailed, failure: .unknown)
            }
        }
        // The list keeps the latest ended jobs; the history keeps them all.
        let ended = activities.filter(\.state.isEnded)
        if ended.count > Self.endedKept {
            let drop = Set(ended.prefix(ended.count - Self.endedKept).map(\.id))
            activities.removeAll { drop.contains($0.id) }
        }
        if activity.state == .completed, activity.kind == .copy, Settings.shared.verifyCopies, !activity.placed.isEmpty,
            activity.sources.allSatisfy(\.isFileURL)
        {
            verify(activity)
        } else {
            record(activity)
        }
        startQueued()
    }

    /// Compares each copy with its original off the main thread, then records the result.
    private func verify(_ activity: Activity) {
        activity.state = .verifying
        activity.verificationCancelled = false
        let control = JobControl()
        activity.verificationControl = control
        let pairs = activity.placed.sorted { $0.key < $1.key }.map { (activity.sources[$0.key], $0.value) }
        DispatchQueue.global(qos: .utility).async {
            var total = CopyVerification.Result()
            for (src, copy) in pairs {
                if control.isCancelled { break }
                let r = CopyVerification.verify(src, copy, cancelled: { control.isCancelled })
                total.files += r.files
                total.bytes += r.bytes
                total.mismatches += r.mismatches.map {
                    .init(path: copy.exactFileName + ($0.path.isEmpty ? "" : "/" + $0.path), reason: $0.reason)
                }
            }
            control.finish()
            DispatchQueue.main.async {
                activity.verificationControl = nil
                activity.verificationCancelled = control.isCancelled
                activity.verification = control.isCancelled ? nil : total
                activity.state = control.isInterrupted ? .interrupted : control.isCancelled ? .cancelled : .completed
                self.record(activity)
                self.startQueued()
            }
        }
    }

    private func record(_ activity: Activity) {
        let seconds = (activity.finishedAt ?? Date()).timeIntervalSince(activity.startedAt ?? activity.queuedAt)
        let entry = HistoryEntry(
            date: activity.finishedAt ?? Date(), operation: activity.kind.verb,
            items: activity.sources.count,
            sources: activity.sources.prefix(5).map(OperationHistory.describe), destination: activity.destination.map(OperationHistory.describe),
            bytes: activity.progress?.doneBytes ?? 0, seconds: seconds, outcome: activity.outcomeText, errors: Array(activity.errors.prefix(5)),
            verification: activity.verification?.summary, transferNotes: activity.control.transferNotes)
        history.append(entry)
        activityDidChange()
    }

    // MARK: What the Activity window does

    public func pause(_ activity: Activity) {
        guard activity.canPause else { return }
        activity.control.pause()
        activity.state = .paused
        activityDidChange()
    }

    public func resume(_ activity: Activity) {
        if activity.state == .cancelled { retry(activity, window: nil); return }
        guard activity.state == .paused else { return }
        activity.control.resume()
        activity.resumeCloudTask?()
        activity.rate.reset()  // the pause isn't part of the speed
        activity.state = .running
        activityDidChange()
    }

    public func cancel(_ activity: Activity) {
        switch activity.state {
        case .queued:
            activities.removeAll { $0 === activity }
            if activity.isJournaled { journals.remove(activity.id) }
            activityDidChange()
        default:
            (activity.verificationControl ?? activity.control).cancel()
            remoteCancel[activity.id]?()
        }
    }

    /// Moves a queued job earlier (negative) or later in the queue.
    public func move(_ activity: Activity, by offset: Int) {
        guard activity.state == .queued, let i = activities.firstIndex(where: { $0 === activity }) else { return }
        let queued = activities.indices.filter { activities[$0].state == .queued }
        guard let pos = queued.firstIndex(of: i) else { return }
        let to = queued[max(0, min(queued.count - 1, pos + offset))]
        activities.remove(at: i)
        activities.insert(activity, at: to)
        activityDidChange()
    }

    /// Runs the failed items again.
    public func retry(_ activity: Activity, window: AnyObject?) {
        guard !activity.awaitingAutomationApproval, !activity.retryUnsafe else { return }
        beforeShareCheck?("retry")
        let locations = activity.sources + [activity.destination].compactMap { $0 }
        guard sharesAvailable(activity.originalShares ?? [], locations),
            sharesAvailable(shareBindings(locations), locations)
        else { return }
        if activity.verificationCancelled {
            verify(activity)
            activityDidChange()
            return
        }
        if let retry = activity.retryTransfer { retry(); return }
        let again: [URL]
        if activity.state == .cancelled || activity.state == .interrupted {
            again = activity.job?.remainingSources ?? activity.remoteRemaining
        } else {
            again = activity.failedSources.isEmpty ? activity.sources : activity.failedSources
        }
        activities.removeAll { $0 === activity }
        run(
            activity.kind, again, to: activity.destination, window: window, allowAuthorization: activity.allowsAuthorization,
            completedTransfers: activity.job?.completedTransfers ?? [:])
    }

    /// Removes the jobs that ended from the list (they stay in the history).
    public func clearEnded() {
        activities.removeAll { $0.state.isEnded }
        activityDidChange()
    }

    /// The app is quitting: running jobs stop where they are, keeping partial copies and journals so they can be
    /// resumed next time; queued ones keep their journals. Waits up to `timeout` for the jobs to stop.
    public func interruptAll(timeout: TimeInterval = 3) {
        isInterrupting = true
        let running = activities.filter { $0.state.isActive }
        for a in running {
            let control = a.verificationControl ?? a.control
            if !control.hasEnded { control.interrupt() }
            if a.awaitingAutomationApproval { control.finish() }
        }
        let end = Date().addingTimeInterval(timeout)
        while running.contains(where: {
            !($0.verificationControl ?? $0.control).hasEnded
        }) && Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        // Every queued and interrupted job's journal, and every ended job's entry, is on disk before the app goes.
        journals.flush()
        history.flush()
        TrashService.shared.flush()
    }
}

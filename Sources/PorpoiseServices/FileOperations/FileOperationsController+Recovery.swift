import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import os

/// A job that didn't finish last time (Porpoise quit, crashed or the Mac lost power), checked against the disk as it
/// is now: what can be resumed, what changed meanwhile.
public struct RecoveryPlan: Identifiable, Sendable {
    public let id: UUID
    public let kind: FileOperationKind
    public let destination: URL?
    public var allowsAuthorization = true
    /// Items to process again; large files with a good partial copy continue from it.
    public var sources: [URL] = []
    var cloudOrigin: CloudTransferJournal?
    var cloudReview: CloudJournal<CloudTransferRecord>.Snapshot?
    var cloudBatchID: UUID?
    var sourceRemovalPending = false
    var cloudOperations: [URL: UUID] = [:]
    public var resumePoints: [URL: ResumePoint] = [:]
    /// Moves whose copy was complete when the job stopped, but whose original wasn't removed yet.
    public var unfinishedMoves: [(source: URL, target: URL)] = []
    /// Partial copies this job made that can't be continued: removed when resuming or discarding.
    var partials: [URL] = []
    /// Expected generations for sources and staging, checked again before mutation.
    var identities: [URL: JobJournal.Fingerprint] = [:]
    /// The journal it was made from (local jobs).
    var journal: JobJournal?
    var fromStore = false
    /// What isn't resumed, or is started over, and why.
    public var notes: [String] = []
    /// Deleting or trashing: never resumed without asking.
    public var isDestructive: Bool { kind == .delete || kind == .trash }
    public var isEmpty: Bool { sources.isEmpty && unfinishedMoves.isEmpty }

    public internal(set) var isDeferred = false
    public var canResume: Bool { !isDeferred && !sourceRemovalPending && !isEmpty }
    // Keep the stored journal unchanged for the stale-plan check.
    var completedPlacements: Set<Int> = []
    public var completedCount: Int {
        completedPlacements.count + (journal?.items.filter { $0.state == .done || ($0.state == .placed && kind != .move) }.count ?? 0)
    }
    public var skippedCount: Int { journal?.items.filter { $0.state == .skipped }.count ?? 0 }
    public var failedCount: Int { journal?.items.filter { $0.state == .failed }.count ?? 0 }
    public var cancelledCount: Int { journal?.items.filter { $0.state == .cancelled }.count ?? 0 }
    public var remainingCount: Int {
        guard let journal else { return max(cloudOperations.count, sources.count + unfinishedMoves.count) }
        return journal.items.count - completedCount - skippedCount - failedCount - cancelledCount
    }

    var volumeUUID = JobJournal.systemVolumeUUID
    var checkShares: @Sendable () -> Bool = { true }

    var destinationAvailable: Bool {
        guard checkShares() else { return false }
        guard let journal else { return true }
        guard let destination else { return isDestructive }
        guard let expected = journal.destinationIdentity else { return false }
        return JobJournal.FolderIdentity(destination, volumeUUID: volumeUUID) == expected
    }

    var sourceParents: [URL: JobJournal.FolderIdentity] = [:]

    func parentAvailable(for source: URL) -> Bool {
        guard checkShares(), let expected = sourceParents[source] else { return false }
        return JobJournal.FolderIdentity(source.deletingLastPathComponent(), volumeUUID: volumeUUID) == expected
    }

    /// "Copying 3 items to Backup was interrupted: 2 items are left (512 MB already copied)."
    public var summary: String {
        let left = remainingCount
        let dest = destination.map { " to “\($0.exactFileName)”" } ?? ""
        let copied = resumePoints.values.reduce(Int64(0)) { total, point in
            let sum = total.addingReportingOverflow(point.offset)
            return sum.overflow ? Int64.max : sum.partialValue
        }
        let done = copied > 0 ? " (\(FileFormat.size(copied)) already copied)" : ""
        return "\(kind.verb)\(dest) was interrupted: \(left) \(left == 1 ? "item is" : "items are") left\(done)."
    }
}

extension FileOperationsController {
    /// Unfinished jobs from earlier runs (not the ones running now), checked against the disk.
    public func recoveryPlans() -> [RecoveryPlan] {
        let live = Set(activities.filter { !$0.state.isEnded }.map(\.id))
        let interrupted = journals.all().filter { !live.contains($0.id) }
        let hasPlacements = interrupted.contains { $0.operation == .move && $0.items.contains { $0.state == .placed } }
        let holdings = hasPlacements ? (try? transferStages.moveHoldings()) : [:]
        let local = interrupted.compactMap { journal -> RecoveryPlan? in
            shareRecoveryPlan(journal, holdings: holdings)
        }
        let records = recoveryTransferJournals().flatMap { origin in
            ((try? origin.reviews()) ?? []).map { (origin, $0) }
        }
        let cloud = Dictionary(records.map { ($0.1.record.operationID, $0) }, uniquingKeysWith: { a, _ in a }).values.compactMap {
            pair -> RecoveryPlan? in
            let (origin, review) = pair
            let record = review.record
            guard record.topLevel, record.phase != .done, !live.contains(record.batchID ?? record.operationID),
                !CloudTransferJournal.isActive(record)
            else { return nil }
            var plan = RecoveryPlan(id: record.operationID, kind: record.kind == "move" ? .move : .copy, destination: record.destinationFolder)
            plan.cloudOrigin = origin; plan.cloudReview = review
            plan.cloudBatchID = record.batchID; plan.sources = [record.source]; plan.cloudOperations = [record.source: record.operationID]
            if let bindings = record.shares {
                let paths = [record.source, record.destinationFolder] + [record.targetURL].compactMap { $0 }
                plan.checkShares = { [weak self] in self?.sharesAvailable(bindings, paths) == true }
                if !plan.checkShares() {
                    plan.isDeferred = true
                    plan.notes.append("Reconnect the original network share before resuming.")
                }
            }
            if record.phase == .sourceRemovalPending {
                plan.sourceRemovalPending = true
                plan.notes = ["Source removal was interrupted. Resume is unavailable. Review both copies before removing anything."]
            }
            return plan
        }
        return local + cloud
    }

    private func recoveryTransferJournals() -> [CloudTransferJournal] {
        if let cloudTransferJournals { return cloudTransferJournals }
        let all = [DriveProvider.transferJournal(driveJournals), .shared] + RemoteFS.transferJournals + CloudTransferJournal.known
        return Array(Dictionary(all.map { ($0.folder, $0) }, uniquingKeysWith: { a, _ in a }).values)
    }

    /// Counts come from the journal even when no item is currently safe to resume.
    static func plan(
        _ journal: JobJournal, volumeUUID: @escaping JobJournal.VolumeLookup = JobJournal.systemVolumeUUID,
        holdings: [String: [URL]]? = [:], fromStore: Bool = false
    ) -> RecoveryPlan? {
        guard let kind = journal.operation else { return nil }
        var plan = RecoveryPlan(id: journal.id, kind: kind, destination: journal.destination)
        plan.journal = journal
        plan.fromStore = fromStore
        plan.volumeUUID = volumeUUID
        plan.allowsAuthorization = journal.automationApproval == nil && (journal.allowsAuthorization ?? true)
        if journal.damagedEvents == true {
            plan.isDeferred = true
            plan.notes.append("The recovery log is damaged or unreadable. Review the files manually. Discard forgets only the record.")
            return plan
        }
        guard plan.remainingCount > 0 else { return plan }
        if !plan.allowsAuthorization, journal.automationApproval?.permitsRecovery(of: journal) != true {
            plan.isDeferred = true
            plan.notes.append("The approved automation paths cannot be verified. Keep this recovery record for review or request a new transfer.")
            return plan
        }
        if journal.destination == nil && !plan.isDestructive {
            plan.notes.append("This record has no destination. It cannot be resumed.")
            return plan
        }
        if journal.destinationIdentity == nil, let destination = journal.destination {
            let missing = !FileJob.itemExists(at: destination)
            if missing { plan.notes.append("The destination “\(destination.exactFileName)” is no longer there.") }
            if !missing || journal.items.contains(where: { $0.parentIdentity == nil }) {
                plan.notes.append(
                    "This record lacks the original destination identity. Resume is unavailable. Confirm Discard to forget only the record.")
            }
            return plan
        }
        guard plan.destinationAvailable else {
            guard let folder = journal.destination, let expected = journal.destinationIdentity else { return plan }
            let reason: String
            if expected.volumeUnavailable(at: folder, volumeUUID: volumeUUID) {
                plan.isDeferred = true
                reason = "The original drive for “\(folder.path)” is offline. Reconnect it to resume."
            } else if !FileJob.itemExists(at: folder) {
                plan.isDeferred = true
                reason = "The drive is mounted, but the destination folder “\(folder.path)” is missing. Return the original folder to resume."
            } else {
                reason = "The destination folder at “\(folder.path)” has changed. Review it before proceeding."
            }
            plan.notes.append("\(reason) Keep the recovery record or confirm Discard to forget only the record.")
            return plan
        }
        let protectedPaths = Set(journal.items.map { $0.source.path } + journal.items.compactMap { $0.target?.path })
        var parents: [URL: JobJournal.FolderIdentity] = [:]
        var checked: Set<URL> = []
        var offline: Set<URL> = []
        for item in journal.items where journal.unfinished(item) {
            guard let expected = item.parentIdentity else { continue }
            let folder = item.source.deletingLastPathComponent()
            guard checked.insert(folder).inserted else { continue }
            parents[folder] = JobJournal.FolderIdentity(folder, volumeUUID: volumeUUID)
            if parents[folder] != expected, expected.volumeUnavailable(at: folder, volumeUUID: volumeUUID) {
                offline.insert(folder)
                plan.notes.append("The source volume for “\(folder.path)” is unavailable. The recovery record is kept.")
            }
        }
        for (index, item) in journal.items.enumerated() where journal.unfinished(item) {
            guard !offline.contains(item.source.deletingLastPathComponent()) else { continue }
            let name = item.source.exactFileName
            guard let expectedParent = item.parentIdentity else {
                plan.notes.append("The record lacks the original folder identity for “\(name)”. It is left alone.")
                continue
            }
            guard parents[item.source.deletingLastPathComponent()] == expectedParent else {
                plan.notes.append("The original folder for “\(item.source.path)” is missing or changed. This item is left alone.")
                continue
            }
            plan.sourceParents[item.source] = expectedParent
            if kind == .move, item.state == .placed {
                guard let holdings else {
                    plan.notes.append("Move recovery records could not be read. Review “\(item.source.path)” before proceeding.")
                    continue
                }
                if let paths = holdings[item.source.path] {
                    for path in paths { plan.notes.append("Review the interrupted move at “\(path.path)”.") }
                    continue
                }
            }
            if let reason = item.reviewReason {
                if let path = item.reviewPath, !FileJob.itemExists(at: path) {
                    plan.notes.append("The claim for “\(name)” is no longer at its recorded location. Review the move before discarding this record.")
                } else {
                    plan.notes.append(reason)
                }
                continue
            }
            switch item.state {
            case .done, .skipped, .failed, .cancelled: continue
            case .pending, .started:
                let now = JobJournal.Fingerprint.root(item.source)
                // Size, inode and mtime alone cannot rule out a same-inode edit.
                // Older records with a generation and both folder identities use
                // the same checks as current jobs, including for fresh copies.
                if let saved = item.fingerprint, saved.generation == nil, saved.directoryStamp == nil {
                    plan.notes.append("This older record cannot verify “\(name)” for this operation. Review it before discarding the record.")
                    if let stage = item.staging, FileJob.itemExists(at: stage) {
                        plan.notes.append("Review the partial copy kept at “\(stage.path)”.")
                    }
                    continue
                }
                let unchanged = item.fingerprint?.matchesRoot(now) == true
                if item.fingerprint == nil || (kind != .copy && item.fingerprint?.generation == nil) {
                    // A queued directory may have been renamed or trashed without ever
                    // enumerating it. A root stamp cannot prove its children are unchanged.
                    plan.notes.append("The contents of “\(name)” cannot be verified. It is left alone.")
                    continue
                }
                if let original = item.fingerprint, unchanged {
                    plan.identities[item.source] = original
                    plan.sources.append(item.source)
                } else if plan.allowsAuthorization, kind == .copy, let now, let original = item.fingerprint, original.generation != nil,
                    now.inode == original.inode
                {
                    // A fresh copy cannot remove the original. Never continue its old prefix.
                    plan.identities[item.source] = now
                    plan.sources.append(item.source)
                    plan.notes.append("“\(name)” changed since: it's copied again from the start.")
                } else if plan.isDestructive {
                    plan.notes.append("“\(name)” was replaced by another item since: it isn't deleted.")
                } else {
                    plan.notes.append("“\(name)” changed or is unavailable. It is left alone.")
                }
                guard kind == .copy || kind == .move, let staging = item.staging,
                    let current = JobJournal.Fingerprint.root(staging)
                else { continue }
                let leaf = staging.exactFileName
                guard staging.isFileURL, staging.deletingLastPathComponent().path == journal.destination?.path,
                    leaf.hasPrefix("."), leaf.dropLast(8).hasSuffix(".porpoise-"), leaf.suffix(8).allSatisfy(\.isHexDigit),
                    !protectedPaths.contains(staging.path)
                else {
                    plan.notes.append("The staging path could not be verified. It is kept at “\(staging.path)”.")
                    continue
                }
                if item.offset == nil, item.stagingFingerprint == nil {
                    // An unused name at start cannot identify a file created later,
                    // even if its contents happen to match a prefix of the source.
                    let reason =
                        item.stagingWasAbsent == true
                        ? "The copy stopped before its first verified checkpoint."
                        : "The staging name may have already been in use."
                    plan.notes.append("\(reason) Review the item kept at “\(staging.path)”.")
                    continue
                }
                guard let saved = item.stagingFingerprint, saved.generation != nil, saved.inode == current.inode,
                    item.offset != nil || Self.createdDuringJob(staging, journal)
                else {
                    plan.notes.append("The partial copy of “\(name)” was changed meanwhile. It is kept at “\(staging.path)”.")
                    continue
                }
                // FileJob fsyncs periodically. A crash can leave another chunk or
                // more on the same file. Pin its current generation for the worker,
                // which must compare the durable prefix before FileJob truncates.
                var info = stat()
                if unchanged, let offset = item.offset, offset > 0, saved.size == offset,
                    current.size >= offset, current.size <= (now?.size ?? 0),
                    lstat(staging.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                    current.size == offset
                        || (saved.birth != nil && saved.birth == current.birth
                            && (item.stagingWasAbsent == true || Self.createdDuringJob(staging, journal)))
                {
                    plan.identities[staging] = current.size > offset ? current : saved
                    plan.resumePoints[item.source] = ResumePoint(staging: staging, offset: offset)
                } else if saved.matchesRoot(current) {
                    plan.identities[staging] = saved
                    plan.partials.append(staging)
                } else {
                    plan.notes.append("The changed partial copy is kept at “\(staging.path)”.")
                }
            case .placed:
                guard kind == .move else { continue }
                var info = stat()
                if lstat(item.source.path, &info) != 0, errno == ENOENT {
                    // Removal may have finished before .finished was appended. A
                    // directory root alone cannot establish that its contents match.
                    if let target = item.target, target.isFileURL,
                        target.deletingLastPathComponent().path == journal.destination?.path,
                        let placed = item.targetFingerprint, let current = JobJournal.Fingerprint.root(target),
                        current.directoryStamp == nil, placed.matchesRoot(current)
                    {
                        plan.completedPlacements.insert(index)
                    } else {
                        plan.notes.append("The original at “\(item.source.path)” is gone. Check the destination before discarding the move record.")
                    }
                    continue
                }
                guard let target = item.target, target.isFileURL,
                    target.deletingLastPathComponent().path == journal.destination?.path,
                    let expected = item.fingerprint, expected.generation != nil,
                    let placed = item.targetFingerprint, placed.generation != nil,
                    expected.matchesRoot(item.source), placed.matchesRoot(target)
                else {
                    plan.notes.append("“\(name)” wasn't removed: its moved copy differs or the original can no longer be verified.")
                    continue
                }
                plan.identities[item.source] = expected
                plan.unfinishedMoves.append((item.source, target))
            }
        }
        // The successor journal carries offline items forward alongside completed siblings.
        plan.isDeferred = plan.isEmpty && !offline.isEmpty
        return plan
    }

    /// Before the first byte checkpoint, even a captured stage must not predate the job.
    private static func createdDuringJob(_ stage: URL, _ journal: JobJournal) -> Bool {
        var info = stat()
        guard lstat(stage.path, &info) == 0 else { return false }
        let birth = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9
        return birth >= journal.created.timeIntervalSince1970 - 2
    }

    /// Resumes a plan: off the main thread, as an Activity that can be cancelled, finishes interrupted moves (removing
    /// an original only once its copy is verified and it didn't change meanwhile), checks that each partial copy still
    /// holds the source's bytes, removes partial copies that can't be continued, then runs the rest as a new job whose
    /// journal takes the old one's place. Until then, and if that journal can't be written, the old one stays.
    public func recover(_ plan: RecoveryPlan, window: AnyObject?, done: (([URL]) -> Void)? = nil) {
        guard plan.journal.map(validateShares) ?? true, plan.canResume, plan.destinationAvailable else {
            if !plan.notes.isEmpty { showErrors(plan.notes, window: window) }
            done?([])
            return
        }
        isInterrupting = false
        if !plan.cloudOperations.isEmpty {
            runRemote(
                plan.kind, plan.sources, to: plan.destination, window: window, done: done, cloudOperations: plan.cloudOperations,
                cloudBatchID: plan.cloudBatchID, rule: .ask, originalShares: plan.cloudReview?.record.shares)
            return
        }
        guard let original = plan.journal else { done?([]); return }
        let control = JobControl()
        let activity = Activity(
            kind: plan.kind, sources: plan.sources + plan.unfinishedMoves.map(\.source), destination: plan.destination, job: nil, control: control)
        let dest = plan.destination.map { " to “\($0.exactFileName)”" } ?? ""
        if original.allowsAuthorization == false || original.automationApproval != nil {
            activity.allowsAuthorization = false
            activity.retryUnsafe = true
        }
        activity.cloudTitle = "Checking before resuming: \(plan.kind.verb)\(dest)"
        activity.originWindow = window
        var runner = LocalRecoveryRunner(plan: plan, control: control)
        runner.stageJournal = transferStages
        let steps = runner.steps
        runner.progress = { [weak self, weak activity] name, step in
            DispatchQueue.main.async {
                guard let activity else { return }
                activity.progress?.currentName = name
                activity.progress?.doneItems = step
                activity.progress?.totalItems = steps
                self?.activityDidChange()
            }
        }
        activity.start = { [weak self, weak activity] in
            guard let self, let activity, activity.state == .queued else { return }
            activity.state = .verifying
            activity.startedAt = Date()
            let store = self.journals
            DispatchQueue.global(qos: .userInitiated).async {
                guard !plan.fromStore || store.claim(original) else {
                    control.finish()
                    DispatchQueue.main.async {
                        self.ended(activity, errors: ["This recovery record has already been handled or changed."])
                        done?([])
                    }
                    return
                }
                var out = runner.run()
                // A fresh copy may have accepted a newer source generation. Bind the
                // successor to the worker's observation, never to a later path lookup.
                if plan.kind == .copy, var journal = out.journal {
                    let verified = Set(out.sources)
                    for i in journal.items.indices {
                        let source = journal.items[i].source
                        if verified.contains(source), journal.unfinished(journal.items[i]) {
                            journal.items[i].fingerprint = out.copyGenerations[source] ?? plan.identities[source]
                        }
                    }
                    out.journal = journal
                }
                // Written whole before anything is handed on: if it can't be, nothing is resumed and the record stays.
                if !out.stopped || !out.removedOriginals.isEmpty, let journal = out.journal {
                    do { try store.persist(journal) } catch {
                        out.errors.append(
                            "Porpoise couldn't update its record of the interrupted job, so it isn't resumed now; it's offered again next time. (\(error.localizedDescription))"
                        )
                        out.stopped = true
                    }
                }
                // Persistence may have waited on disk. Check again on the worker before
                // offering a handoff, especially for jobs with large directory trees.
                if !out.stopped, !control.isCancelled {
                    let verified = out.sources.filter {
                        plan.parentAvailable(for: $0) && (out.copyGenerations[$0] ?? plan.identities[$0])?.matches($0) == true
                    }
                    if verified.count != out.sources.count {
                        out.errors.append("A source changed before recovery could resume. Its record is kept.")
                        out.sources = verified
                    }
                }
                control.finish()
                DispatchQueue.main.async { self.finishRecovery(plan, activity, out, window: window, done: done) }
            }
        }
        enqueue(activity)
        if activity.state == .queued, let done {
            observeRecoveryEnd(activity) { state in
                // Cancelling a queued check removes it without running its worker.
                if state == .queued { done([]) }
            }
        }
    }

    private func finishRecovery(
        _ plan: RecoveryPlan, _ activity: Activity, _ out: LocalRecoveryRunner.Outcome, window: AnyObject?, done: (([URL]) -> Void)?
    ) {
        defer { if plan.fromStore { journals.release(plan.id) } }
        activity.remoteResults = out.removedOriginals
        Self.notifyChanged(plan.unfinishedMoves.map(\.source) + plan.unfinishedMoves.map(\.target))
        // Cancelled, interrupted (the app quitting) or not recorded: the old journal stays, to be offered again.
        let handOn = !out.stopped && !activity.control.isCancelled && !activity.control.isInterrupted && !isInterrupting
        ended(activity, errors: out.errors)
        if !out.errors.isEmpty { showErrors(out.errors, window: window) }
        guard handOn, !activity.control.isCancelled, !isInterrupting, plan.destinationAvailable else {
            done?(out.removedOriginals)
            return
        }
        let rest = out.sources
        let resumed = Set(rest)
        let unresolved =
            out.journal.map { journal in
                journal.items.contains { journal.unfinished($0) && !resumed.contains($0.source) }
            } ?? true
        guard !rest.isEmpty else {
            if !unresolved {
                journals.remove(plan.id)
                journals.flush()
            }
            done?(out.removedOriginals)
            return
        }
        // An interrupted journal write also ends the live job with an error.
        // Its normal callback and the interruption observer must settle once.
        var completion = done
        let complete: ([URL]) -> Void = { results in
            let callback = completion
            completion = nil
            callback?(results)
        }
        var next: Activity?
        journals.handOff(from: plan.id) {
            next = runRecoveryJob(plan, sources: rest, resumePoints: out.resumePoints, window: window, done: complete) { [weak self] job in
                job.conflictRule = .ask
                Self.validateHandoff(job, plan: plan)
                if job.kind == .delete {
                    // FileJob deletes directly by name. Hold the first checkpoint until
                    // jobStarted and the replacement journal write have both returned.
                    job.pause()
                    self?.journals.validateResumption(of: job.kind) { [weak job] index, _ in
                        guard let job, job.sources.indices.contains(index) else { return true }
                        let source = job.sources[index]
                        guard plan.parentAvailable(for: source), plan.identities[source]?.matches(source) == true else {
                            job.interrupt()
                            return false
                        }
                        return true
                    }
                }
                if job.kind == .copy || job.kind == .move {
                    self?.journals.validateResumption(of: job.kind) { [weak job] index, stage in
                        guard let job, job.sources.indices.contains(index) else { return true }
                        let source = job.sources[index]
                        let expected = out.copyGenerations[source] ?? plan.identities[source]
                        let validStage =
                            job.resumePoints[source].map { point in
                                point.staging == stage && plan.identities[point.staging]?.matches(point.staging) == true
                            } ?? true
                        guard validStage, plan.destinationAvailable, plan.parentAvailable(for: source), expected?.matches(source) == true
                        else {
                            job.interrupt()
                            return false
                        }
                        return true
                    }
                }
                if job.kind == .trash {
                    let trash = job.trashItem
                    job.trashItem = { url in
                        guard plan.parentAvailable(for: url), plan.identities[url]?.matches(url) == true else {
                            throw FileOperationError.failed("The item changed before Trash.")
                        }
                        return try trash(url)
                    }
                }
            }
            if let job = next?.job, job.kind == .delete {
                let store = journals
                DispatchQueue.global(qos: .userInitiated).async {
                    store.flush()
                    // There is no .started event for deletion. Validate the first
                    // full generation here, then each successor after .finished.
                    if let first = job.sources.first,
                        !plan.parentAvailable(for: first) || plan.identities[first]?.matches(first) != true
                    {
                        job.interrupt()
                    }
                    job.resume()
                }
            }
            if let next, next.state == .queued, let job = next.job, let start = next.start {
                // Queue cancellation normally drops a new job's journal. This
                // one already owns the interrupted job's checkpoints.
                next.isJournaled = false
                next.start = { [weak next] in
                    next?.isJournaled = true
                    Self.validateHandoff(job, plan: plan)
                    start()
                }
            }
        } then: { [weak self] writeSucceeded in
            guard let self, !writeSucceeded else { return }
            // The resumed job has no record of its own: the old one stays until it ends, and is offered again if it's
            // interrupted.
            self.showErrors(
                ["Porpoise couldn't write the record of the resumed job: if it's interrupted, it's offered again from the earlier record."],
                window: window)
            if !unresolved, let next {
                self.observeRecoveryEnd(next) { [weak self] state in
                    if state != .interrupted && state != .queued && plan.journal?.automationApproval == nil {
                        self?.journals.remove(plan.id)
                    }
                }
            }
        }
        if let next, done != nil {
            // Quitting and queue removal skip the usual completion callback.
            observeRecoveryEnd(next) { [control = next.control, removed = out.removedOriginals] state in
                // A later verification has its own control and the job has already called done.
                if state == .queued || (state == .interrupted && control.isInterrupted) { complete(removed) }
            }
        }
    }

    /// Local job construction invokes prepareJob synchronously before enqueue.
    /// Scope the configuration to this one job, restoring the prior callback before
    /// any UI can start another operation. A rejected selection creates no activity.
    private func runRecoveryJob(
        _ plan: RecoveryPlan, sources: [URL], resumePoints: [URL: ResumePoint], window: AnyObject?,
        done: (([URL]) -> Void)?, configureBeforeEnqueue: @escaping (FileJob) -> Void
    ) -> Activity? {
        let previous = prepareJob
        var configured: FileJob?
        prepareJob = { [weak self] job in
            guard job.kind == plan.kind, job.destinationFolder == plan.destination,
                job.sources.allSatisfy({ plan.identities[$0] != nil })
            else {
                previous?(job)
                return
            }
            self?.prepareJob = previous
            previous?(job)
            configureBeforeEnqueue(job)
            configured = job
        }
        defer { prepareJob = previous }
        var approval: JobJournal?
        if let original = plan.journal, original.allowsAuthorization == false || original.automationApproval != nil {
            guard let successor = original.automationSuccessor(for: sources) else { done?([]); return nil }
            approval = successor
        }
        runWithMoveReceipts(
            plan.kind, sources, to: plan.destination, window: window, allowAuthorization: plan.allowsAuthorization,
            resumePoints: resumePoints, automationJournal: approval, moved: nil, done: done)
        guard let configured else { return nil }
        return activities.last { $0.job === configured }
    }

    private static func validateHandoff(_ job: FileJob, plan: RecoveryPlan) {
        guard plan.destinationAvailable, job.sources.allSatisfy({ plan.parentAvailable(for: $0) && plan.identities[$0]?.matchesRoot($0) == true })
        else {
            job.interrupt()
            return
        }
        job.resumePoints = job.resumePoints.filter { plan.identities[$0.value.staging]?.matchesRoot($0.value.staging) == true }
    }

    /// Queue cancellation removes the activity without changing its state.
    private func observeRecoveryEnd(_ activity: Activity, completion: @escaping (Activity.State) -> Void) {
        guard !activity.state.isEnded, activities.contains(where: { $0 === activity }) else {
            completion(activity.state)
            return
        }
        let observation = OSAllocatedUnfairLock<NSObjectProtocol?>(initialState: nil)
        observation.withLock { token in
            token = NotificationCenter.default.addObserver(forName: Self.activityChanged, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard activity.state.isEnded || self?.activities.contains(where: { $0 === activity }) != true else { return }
                    let token = observation.withLock { token in
                        let previous = token
                        token = nil
                        return previous
                    }
                    if let token {
                        NotificationCenter.default.removeObserver(token)
                        completion(activity.state)
                    }
                }
            }
        }
    }

    /// Forgets a plan, removing the partial copies it made: only those that are still exactly what the plan saw (the
    /// items it finished stay, and so does anything that took a partial copy's place, whose location is reported).
    public func discard(_ plan: RecoveryPlan, confirmDeferred: Bool = false) {
        // The launch dialog also calls discard for an informational OK. Only an explicit
        // Discard may forget an offline or unverifiable job, without touching its files.
        let reviewOnly = plan.fromStore && plan.isEmpty && plan.remainingCount > 0
        if !confirmDeferred {
            guard !plan.isDeferred else { return }
            if reviewOnly {
                let question = Confirmation(
                    message: "Discard this interrupted job’s recovery record?",
                    detail: "All files will stay where they are. Keep the record to review the job again next time.",
                    confirmTitle: "Discard", warning: true, destructive: true)
                guard confirm(question, window: nil) else { return }
            }
        }
        if plan.fromStore {
            guard let journal = plan.journal, journals.claim(journal) else { return }
        }
        let store = journals
        var checkingPrefixes = false
        defer { if plan.fromStore && !checkingPrefixes { store.release(plan.id) } }
        if !plan.cloudOperations.isEmpty {
            guard let origin = plan.cloudOrigin, let review = plan.cloudReview,
                recoveryTransferJournals().contains(where: { $0 === origin }),
                review.record.topLevel, review.record.batchID == plan.cloudBatchID,
                review.record.operationID == plan.id, review.record.kind == plan.kind.rawValue,
                plan.sources == [review.record.source], plan.destination == review.record.destinationFolder,
                plan.cloudOperations == [review.record.source: plan.id]
            else { return }
            do { try origin.retire(review) } catch { showErrors(["The transfer record is unavailable or changed. Review it again."], window: nil) }
            return
        }
        if plan.remainingCount == 0 || reviewOnly || plan.isDeferred || (!plan.isDestructive && plan.journal?.destinationIdentity == nil) {
            if plan.fromStore { journals.remove(plan.id) }
            return
        }
        guard plan.destinationAvailable else { return }
        if plan.resumePoints.values.contains(where: { (plan.identities[$0.staging]?.size ?? 0) > $0.offset }) {
            checkingPrefixes = true
            DispatchQueue.global(qos: .userInitiated).async {
                defer { if plan.fromStore { store.release(plan.id) } }
                let kept = LocalRecoveryRunner.discardPartials(plan)
                if plan.destinationAvailable { store.remove(plan.id) }
                if !kept.isEmpty { DispatchQueue.main.async { self.showErrors(kept, window: nil) } }
            }
            return
        }
        let kept = LocalRecoveryRunner.discardPartials(plan)
        if plan.destinationAvailable { journals.remove(plan.id) }
        if !kept.isEmpty { showErrors(kept, window: nil) }
    }
}

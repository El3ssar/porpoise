import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// The checks and clean-up that come before an interrupted local job runs again, done off the main thread: finishing
/// moves whose copy is complete (an original goes only once its copy is verified and it didn't change meanwhile),
/// proving that each partial copy's good bytes are still the source's, and removing only the partial copies that are
/// still exactly the ones the plan saw. Anything uncertain is kept, and where it is reported.
struct LocalRecoveryRunner {
    let plan: RecoveryPlan
    let control: JobControl
    /// Called on the worker as it goes: what it looks at now, how many steps are done.
    var progress: (String, Int) -> Void = { _, _ in }
    /// The same durable claimed-source checkpoints as ordinary moves.
    var stageJournal: TransferStageJournal?
    var removalCheckpoint: (LocalMoveRemovalReceipt.Checkpoint) throws -> Void = { _ in }
    var removalRead: (Int64) -> Void = { _ in }

    struct Outcome {
        /// The journal as it is now (moves finished, partials removed); written before the rest is handed on.
        var journal: JobJournal?
        var resumePoints: [URL: ResumePoint] = [:]
        /// Sources that still match the generation reviewed in the plan.
        var sources: [URL] = []
        /// Fresh copies may start with only a directory identity. Capture the tree on this worker.
        var copyGenerations: [URL: JobJournal.Fingerprint] = [:]
        var removedOriginals: [URL] = []
        var errors: [String] = []
        /// Cancelled or interrupted before the end: nothing is handed on, the journal stays.
        var stopped = false
    }

    var steps: Int { plan.unfinishedMoves.count + plan.resumePoints.count + plan.partials.count }

    private var stopped: Bool { control.isCancelled || control.isInterrupted || !plan.checkShares() }

    func run() -> Outcome {
        var out = Outcome(journal: plan.journal)
        if let journal = plan.journal, journal.allowsAuthorization == false || journal.automationApproval != nil {
            guard journal.automationApproval?.permitsRecovery(of: journal) == true else {
                out.stopped = true
                out.errors.append("The approved automation paths changed. The recovery record is kept.")
                return out
            }
        }
        guard !plan.isDeferred, plan.destinationAvailable, !stopped else { out.stopped = true; return out }
        for index in plan.completedPlacements { out.journal?.items[index].state = .done }
        var placedIndices: [URL: Int] = [:]
        if let journal = plan.journal {
            for (index, item) in journal.items.enumerated() where item.state == .placed {
                placedIndices[item.source] = index
            }
        }
        var done = 0
        for (source, target) in plan.unfinishedMoves {
            if stopped { out.stopped = true; return out }
            progress(source.lastPathComponent, done)
            guard !stopped, plan.destinationAvailable else { out.stopped = true; return out }
            guard let index = placedIndices.removeValue(forKey: source) else {
                out.errors.append("No matching placement record for “\(source.path)”.")
                continue
            }
            finishMove(source, target, index: index, into: &out)
            // A verification failure leaves this original alone. Other items can
            // still proceed unless the job stopped or its volume went away.
            if stopped || !plan.destinationAvailable { out.stopped = true; return out }
            done += 1
        }
        for (source, point) in plan.resumePoints.sorted(by: { $0.key.path < $1.key.path }) {
            if stopped { out.stopped = true; return out }
            progress(source.lastPathComponent, done)
            guard plan.parentAvailable(for: source), plan.identities[source]?.matches(source) == true else { continue }
            switch Self.prefixMatches(point, of: source, expected: plan.identities[point.staging], cancelled: { stopped }) {
            case nil:
                out.stopped = true
                return out
            case true?:
                out.resumePoints[source] = point
            case false?:
                // Its bytes aren't the source's any more: copied again from the start; the changed file stays.
                out.errors.append(
                    "The partial copy of “\(source.lastPathComponent)” was changed meanwhile: it's copied again from the start, and the changed file is kept at “\(point.staging.path)”."
                )
                forget(staging: point.staging, in: &out.journal)
            }
            done += 1
        }
        for p in plan.partials {
            if stopped { out.stopped = true; return out }
            progress(p.lastPathComponent, done)
            guard !stopped, plan.destinationAvailable else { out.stopped = true; return out }
            if let kept = Self.removePartial(p, plan: plan, cancelled: { stopped }) {
                out.errors.append(kept)
            } else {
                forget(staging: p, in: &out.journal)
            }
            done += 1
        }
        // Right before a deletion resumes, its items must still be the ones the plan saw.
        for source in plan.sources {
            if stopped { out.stopped = true; return out }
            guard plan.parentAvailable(for: source) else {
                out.resumePoints[source] = nil
                out.errors.append("The original folder for “\(source.path)” is unavailable. The record is kept.")
                continue
            }
            if plan.kind == .copy, let original = plan.identities[source], original.generation == nil {
                guard let tree = JobJournal.Fingerprint.snapshot(source), let stamp = original.directoryStamp,
                    tree.directoryStamp == stamp
                else {
                    out.errors.append("“\(source.lastPathComponent)” could not be verified. The recovery record is kept.")
                    continue
                }
                out.copyGenerations[source] = tree
                out.sources.append(source)
            } else if plan.identities[source]?.matches(source) == true {
                out.sources.append(source)
            } else {
                out.resumePoints[source] = nil
                let reason = plan.isDestructive ? "it isn't deleted" : "it won't be transferred"
                out.errors.append("“\(source.lastPathComponent)” was replaced or removed since: \(reason).")
            }
        }
        if stopped || !plan.destinationAvailable { out.stopped = true }
        return out
    }

    /// Removes `source` once `target` is verified to be its complete copy and `source` hasn't changed while it was
    /// compared.
    private func finishMove(_ source: URL, _ target: URL, index: Int, into out: inout Outcome) {
        guard let item = plan.journal?.items[index], item.target == target,
            let parent = item.parentIdentity, JobJournal.FolderIdentity(source.deletingLastPathComponent(), volumeUUID: plan.volumeUUID) == parent,
            let expected = plan.identities[source], expected.matches(source),
            item.fingerprint == expected, let placed = item.targetFingerprint, placed.matches(target)
        else {
            let reason = "“\(source.lastPathComponent)” wasn't removed: the original or moved copy changed or could not be verified."
            out.errors.append(reason)
            if plan.destinationAvailable, let parent = plan.journal?.items[index].parentIdentity,
                JobJournal.FolderIdentity(source.deletingLastPathComponent(), volumeUUID: plan.volumeUUID) == parent,
                FileJob.itemExists(at: source), FileJob.itemExists(at: target)
            {
                out.journal?.items[index].reviewReason = reason
            }
            return
        }
        var holdings: Set<URL> = []
        defer { for holding in holdings { stageJournal?.release(holding) } }
        do {
            let receipt = try LocalMoveRemovalReceipt(
                source: source, replaying: true, cancellation: control.asDiskCancellation(), onRead: removalRead,
                onCheckpoint: { checkpoint in
                    guard plan.checkShares() else { throw FileOperationError.failed("Network share changed during recovery.") }
                    if case .claimed(let holding, _, _, _) = checkpoint { holdings.insert(holding) }
                    try stageJournal?.checkpoint(checkpoint, replaying: true)
                    if case .claimed(_, _, _, true) = checkpoint, !placed.matches(target) {
                        throw FileOperationError.failed("The published copy changed during verification.")
                    }
                    try removalCheckpoint(checkpoint)
                })
            // Do not grant deletion authority to a replacement that arrived between the first check and capture.
            guard expected.matches(source), placed.matches(target), plan.destinationAvailable,
                JobJournal.FolderIdentity(source.deletingLastPathComponent(), volumeUUID: plan.volumeUUID) == parent
            else {
                throw FileOperationError.failed("The source changed while its recovery identity was captured.")
            }
            try receipt.removeSource(afterVerifying: target)
        } catch {
            if stopped {
                out.stopped = true
                // A successful rollback rethrows the stop. Only a retained claim
                // needs a manual recovery warning in that case.
                switch error {
                case is CancellationError, FileOperationError.cancelled, FileOperationError.interrupted: return
                default: break
                }
            }
            // A retained receipt reports the actual holding location; never retry deletion by the old path.
            let reason =
                "“\(source.lastPathComponent)” wasn't removed: its moved copy differs or changed while checked. \(error.localizedDescription)"
            out.errors.append(reason)
            if let retained = error as? LocalMoveRemovalReceipt.Retained {
                out.journal?.items[index].reviewReason = reason
                out.journal?.items[index].reviewPath = retained.location
            }
            return
        }
        out.removedOriginals.append(source)
        out.journal?.items[index].state = .done
    }

    private func forget(staging: URL, in journal: inout JobJournal?) {
        guard let i = journal?.items.firstIndex(where: { $0.staging == staging }) else { return }
        journal?.items[i].staging = nil
        journal?.items[i].offset = nil
        journal?.items[i].stagingFingerprint = nil
    }

    /// A growing file differs from its last checkpoint. Discard requires the
    /// same proof of ownership as Resume before removing that generation.
    static func discardPartials(_ plan: RecoveryPlan) -> [String] {
        var kept = plan.partials.compactMap { removePartial($0, plan: plan) }
        for (source, point) in plan.resumePoints {
            let stage = point.staging
            if let expected = plan.identities[stage], expected.size > point.offset {
                guard plan.destinationAvailable, plan.parentAvailable(for: source),
                    plan.identities[source]?.matches(source) == true,
                    prefixMatches(point, of: source, expected: expected, cancelled: { false }) == true,
                    plan.identities[source]?.matches(source) == true
                else {
                    kept.append("The partial copy could not be verified and is kept at “\(stage.path)”.")
                    continue
                }
            }
            if let warning = removePartial(stage, plan: plan) { kept.append(warning) }
        }
        return kept
    }

    /// Removes a partial copy only if it is still exactly the item the plan saw; otherwise keeps it and says where.
    static func removePartial(_ url: URL, plan: RecoveryPlan, cancelled: () -> Bool = { false }) -> String? {
        guard FileJob.itemExists(at: url) else { return nil }  // already gone
        // Never walk or remove an unchecked directory on the launch dialog's thread.
        // A root stamp alone cannot prove ownership of any descendant.
        guard let expected = plan.identities[url], expected.generation != nil,
            !Thread.isMainThread || JobJournal.Fingerprint.root(url)?.directoryStamp == nil
        else { return "The partial copy could not be verified and is kept at “\(url.path)”." }
        guard expected.matches(url), plan.destinationAvailable, !cancelled() else {
            return "A partial copy was replaced or changed since it was checked, so it's kept: “\(url.path)”."
        }
        do {
            try FileManager.default.removeItem(at: url)
            return nil
        } catch {
            return "A partial copy couldn't be removed: “\(url.path)” (\(error.localizedDescription))."
        }
    }

    /// Verify the entire staged prefix, including any bytes beyond the last durable offset.
    /// Resume truncates that tail, so an unrelated append must prevent reuse and discard.
    static func prefixMatches(_ point: ResumePoint, of source: URL, expected: JobJournal.Fingerprint?, cancelled: () -> Bool) -> Bool? {
        var info = stat()
        guard let expected, expected.matches(point.staging), expected.size >= point.offset, point.offset > 0,
            lstat(point.staging.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG
        else { return false }
        guard let a = FileHandle(forReadingAtPath: source.path), let b = FileHandle(forReadingAtPath: point.staging.path) else { return false }
        defer {
            try? a.close()
            try? b.close()
        }
        var left = expected.size
        while left > 0 {
            if cancelled() { return nil }
            let same: Bool? = autoreleasepool {
                let n = Int(min(left, 1 << 20))
                guard let x = try? a.read(upToCount: n), let y = try? b.read(upToCount: n), x.count == n, y.count == n else { return nil }
                return x == y
            }
            guard same == true else { return false }
            left -= Int64(min(left, 1 << 20))
        }
        return expected.matches(point.staging)
    }
}

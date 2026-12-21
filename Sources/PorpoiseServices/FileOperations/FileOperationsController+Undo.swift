import Foundation
import PorpoiseCore
import PorpoiseFileSystem

// MARK: Undo

extension FileOperationsController {
    public func pushUndo(_ r: UndoRecord) {
        undoStack.append(r)
        redoStack.removeAll()
        actionsRecorded += 1
        NotificationCenter.default.post(name: Self.undoChanged, object: nil)
    }

    public static func urls(of r: UndoRecord) -> [URL] {
        switch r {
        case .created(let u): return u
        case .moved(let p): return p.flatMap { [$0.from, $0.to] }
        case .trashed(let p): return p.flatMap { [$0.original, $0.inTrash] }
        case .renamed(let a, let b): return [a, b]
        case .batchRenamed(let steps): return steps.flatMap { [$0.from, $0.to] }
        case .cloud(let change): return change.urls
        case .remote(let change): return change.urls
        }
    }

    public var undoTitle: String? { undoStack.last.map { "Undo: \($0.label)" } }
    public var redoTitle: String? { redoStack.last.map { "Redo: \($0.label)" } }
    public var canUndo: Bool { !undoStack.isEmpty && undosRunning == 0 }
    public var canRedo: Bool { !redoStack.isEmpty && undosRunning == 0 }

    // A later review may reuse exactly the same Trash and original names.
    // Bind evidence to a stack entry, never to a global path lookup.
    private func insertUndo(_ record: UndoRecord, at slot: Int, receipts: ReviewedTrash.Receipts? = nil) {
        let index = min(slot, undoStack.count)
        for key in reviewedReceipts.keys.filter({ $0 >= index }).sorted(by: >) {
            let evidence = reviewedReceipts.removeValue(forKey: key)
            reviewedReceipts[key + 1] = evidence
        }
        reviewedReceipts[index] = receipts
        undoStack.insert(record, at: index)
    }

    /// One at a time. An action recorded while it runs stays on top: the record goes back below it if the undo
    /// fails, and its inverse isn't offered as Redo (the action cleared Redo).
    public func undo(window: AnyObject?) {
        guard undosRunning == 0, let r = undoStack.popLast() else { return }
        let slot = undoStack.count, recorded = actionsRecorded
        var receipts = reviewedReceipts.removeValue(forKey: slot)
        let back = { self.insertUndo($0, at: slot, receipts: receipts) }
        let inverse: (UndoRecord) -> Void = { action in
            if receipts?.consumed(by: action) == true { return }
            if self.actionsRecorded == recorded { self.redoStack.append(action) }
        }
        if case .cloud(let change) = r {
            revertCloud(change, window: window, back: back, inverse: inverse)
            return
        }
        if case .remote(let change) = r {
            revertRemote(change, window: window, back: back, inverse: inverse)
            return
        }
        if let receipts {
            do {
                if let action = try receipts.restore(r, move: FilePublication.renameExclusively) {
                    inverse(action)
                    Self.notifyChanged(Self.urls(of: action))
                }
                stacksChanged()
            } catch {
                reconcileLocalFailure(error, record: r, back: back, inverse: inverse)
                stacksChanged()
                showErrors([error.localizedDescription], window: window)
            }
            return
        }
        revertLocal(r, window: window, back: back, inverse: inverse)
    }

    /// As `undo`: an action recorded meanwhile drops a failed redo, and the redone record goes below that action.
    public func redo(window: AnyObject?) {
        guard undosRunning == 0, let r = redoStack.popLast() else { return }
        let slot = undoStack.count, recorded = actionsRecorded
        let back = { if self.actionsRecorded == recorded { self.redoStack.append($0) } }
        let inverse = { self.insertUndo($0, at: slot) }
        if case .cloud(let change) = r {
            revertCloud(change, window: window, back: back, inverse: inverse)
            return
        }
        if case .remote(let change) = r {
            revertRemote(change, window: window, back: back, inverse: inverse)
            return
        }
        revertLocal(r, window: window, back: back, inverse: inverse)
    }

    /// Undoes or redoes a record on this Mac. Renames and moves within a volume are instant and happen at once; a
    /// move between volumes copies the data back, so it runs off the main thread as an Activity (the window stays
    /// usable, and Activity shows it), its record off the stacks meanwhile.
    private func revertLocal(
        _ r: UndoRecord, window: AnyObject?, back: @escaping (UndoRecord) -> Void, inverse: @escaping (UndoRecord) -> Void
    ) {
        guard Self.copiesData(r) else {
            switch revert(r) {
            case .success(let i): if let i { inverse(i) }; stacksChanged()
            case .failure(let error):
                reconcileLocalFailure(error, record: r, back: back, inverse: inverse)
                stacksChanged()
                showErrors([error.localizedDescription], window: window)
            }
            return
        }
        stacksChanged()
        let activity = Activity(
            kind: .move, sources: Self.moves(of: r).map(\.from), destination: Self.moves(of: r).first?.to.deletingLastPathComponent(), job: nil,
            pauseUnavailable: "Undo can't be paused.")
        activity.cloudTitle = "Undoing: \(r.label)"
        activity.originWindow = window
        activities.append(activity)
        began(activity)
        ui?.jobStarted(activity)
        activityDidChange()
        undosRunning += 1
        // Items it puts in the Trash (undoing a creation queued behind) can go back where they were.
        TrashService.shared.record([])
        let trash = TrashService.shared.trash
        let probe = transferProbe
        let execute: LocalUndo =
            localUndo ?? { record, trash in
                try FileActions.checkedUndo(record, trash: trash) { source, target in
                    try self.undoMove(source, to: target, activity: activity, probe: probe, window: window)
                }
            }
        undoQueue.async {
            let result = Result { try execute(r, trash) }
            DispatchQueue.main.async { [self] in
                undosRunning -= 1
                TrashService.shared.flush()
                switch result {
                case .success(let i):
                    if let i {
                        inverse(i)
                        Self.notifyChanged(Self.urls(of: i))
                    }
                    ended(activity, errors: [])
                case .failure(let error):
                    reconcileLocalFailure(error, record: r, back: back, inverse: inverse)
                    ended(activity, errors: [error.localizedDescription], cause: error)
                    showErrors([error.localizedDescription], window: window)
                }
                ui?.jobFinished(activity)
                stacksChanged()
            }
        }
    }

    private func undoMove(_ source: URL, to target: URL, activity: Activity, probe: TransferProbe, window: AnyObject?) throws {
        guard !FileJob.itemExists(at: target) else { throw CocoaError(.fileWriteFileExists) }
        let control = activity.control
        let notice = probe.inspect(.move, source, target, scan: control.asDiskCancellation())
        let approved = reviewTransfer(activity, sources: [source], window: window) { activity in
            activity.notice = notice.message
            return notice.needsConfirmation ? notice : nil
        }
        guard approved else { throw FileOperationError.cancelled }
        guard notice.canProceed else { throw FileOperationError.failed(notice.message) }
        let job = FileJob(kind: .move, sources: [source], destinationFolder: target.deletingLastPathComponent(), control: control)
        job.transferPlan = [(notice.crossVolume, notice.needsConfirmation, notice.canUndo)]
        job.validateTransfer = { _, source, target, _ in
            let current = probe.inspect(.move, source, target, scan: control.asDiskCancellation(), revalidating: true)
            guard current.canProceed, current.crossVolume == notice.crossVolume,
                !current.metadataAtRisk || notice.needsConfirmation
            else { throw FileOperationError.failed("Transfer conditions changed during Undo. Review both locations.") }
            return current.crossVolume
        }
        try job.placeForUndo(at: target)
    }

    /// A partial rollback changes both stacks. Reuse the callers' ordering/generation guards,
    /// and notify views even though the overall operation reports an error.
    private func reconcileLocalFailure(
        _ error: any Error, record: UndoRecord, back: (UndoRecord) -> Void, inverse: (UndoRecord) -> Void
    ) {
        guard let partial = error as? FileActions.PartialUndoError else { back(record); return }
        if let remaining = partial.remaining { back(remaining) }
        if let applied = partial.inverse { inverse(applied) }
        Self.notifyChanged(Self.urls(of: record) + partial.paths)
    }

    /// The moves undoing `r` makes (where each item is now, and where it goes back to).
    static func moves(of r: UndoRecord) -> [(from: URL, to: URL)] {
        switch r {
        case .moved(let pairs): return pairs.map { (from: $0.to, to: $0.from) }
        case .trashed(let pairs): return pairs.map { (from: $0.inTrash, to: $0.original) }
        case .batchRenamed(let steps): return steps.map { (from: $0.to, to: $0.from) }
        default: return []
        }
    }

    /// Whether undoing `r` moves an item to another volume (a copy of its data, then a delete). Tests set it.
    nonisolated(unsafe) static var copiesData: (UndoRecord) -> Bool = { movesBetweenVolumes($0) }

    /// Decided on the main thread from the mount table alone (`MountTable.mountPoint`): a stat per item there
    /// (a big batch, or a share whose server went away) held the window. A destination folder that's gone (it's
    /// recreated) is covered by the same mount as its path.
    static func movesBetweenVolumes(_ r: UndoRecord) -> Bool {
        moves(of: r).contains { m in
            guard m.from.isFileURL, m.to.isFileURL else { return false }
            let a = MountTable.mountPoint(of: m.from.standardizedFileURL.path)
            let b = MountTable.mountPoint(of: m.to.deletingLastPathComponent().standardizedFileURL.path)
            return a != b
        }
    }

    /// Ordinary failures restore the record; partial rollback errors carry reconciled subsets.
    /// The caller updates both stacks before presenting any error.
    private func revert(_ r: UndoRecord) -> Result<UndoRecord?, Error> {
        defer { TrashService.shared.flush() }
        do {
            TrashService.shared.record([])
            // The mount table is a scheduling hint. A stale entry must fail with EXDEV
            // instead of letting FileManager silently copy and delete on the main thread.
            let execute: LocalUndo =
                localUndo ?? { record, trash in
                    try FileActions.checkedUndo(record, trash: trash) { source, target in
                        if source.deletingLastPathComponent().path == target.deletingLastPathComponent().path {
                            // FileManager handles case-only renames within one directory.
                            try FileManager.default.moveItem(at: source, to: target)
                        } else {
                            try FilePublication.renameExclusively(source, to: target)
                        }
                    }
                }
            let inverse = try execute(r, TrashService.shared.trash)
            if let inverse {
                // Items Undo put in the Trash can go back where they were (Restore to Former Location).
                Self.notifyChanged(Self.urls(of: inverse))
            }
            return .success(inverse)
        } catch {
            return .failure(error)
        }
    }

    /// The service takes a moment: the record is off its stack meanwhile, and goes back there if the service fails.
    private func revertCloud(
        _ change: CloudChange, window: AnyObject?, back: @escaping (UndoRecord) -> Void, inverse: @escaping (UndoRecord) -> Void
    ) {
        undosRunning += 1
        stacksChanged()
        (cloud ?? CloudAccounts.shared).revert(change) { [weak self] error in
            self?.undosRunning -= 1
            if let error {
                back(.cloud(change))
                self?.showErrors([error.localizedDescription], window: window)
            } else {
                inverse(.cloud(change.inverse))
                Self.notifyChanged(change.urls)
                NotificationCenter.default.post(name: CloudAccounts.changeReverted, object: change.urls, userInfo: ["kind": "\(change.kind)"])
            }
            self?.stacksChanged()
        }
    }

    /// A server takes a moment too: the record is off its stack meanwhile, and goes back there if the server refuses.
    private func revertRemote(
        _ change: RemoteChange, window: AnyObject?, back: @escaping (UndoRecord) -> Void, inverse: @escaping (UndoRecord) -> Void
    ) {
        undosRunning += 1
        stacksChanged()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try LocationOperations.revert(change) }
            DispatchQueue.main.async { [weak self] in
                self?.undosRunning -= 1
                switch result {
                case .success:
                    inverse(.remote(change.inverse))
                    Self.notifyChanged(change.urls)
                case .failure(let error):
                    back(.remote(change))
                    self?.showErrors([error.localizedDescription], window: window)
                }
                self?.stacksChanged()
            }
        }
    }

    private func stacksChanged() { NotificationCenter.default.post(name: Self.undoChanged, object: nil) }
}

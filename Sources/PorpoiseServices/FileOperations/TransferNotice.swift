import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import os

/// Guarantees for one source. Source writability refers to removing the directory entry.
/// Ordinary copies do not request removal or receipt verification, so neither is promised.
public struct TransferNotice: Sendable, Equatable {
    public let kind: FileOperationKind
    public let crossVolume: Bool
    public let sourceReadable: Bool
    public let sourceWritable: Bool
    public let destinationWritable: Bool
    public internal(set) var hasConflict: Bool
    public internal(set) var replacing: Bool
    public internal(set) var metadataAtRisk: Bool
    public let verificationAvailable: Bool
    private let undoAvailable: Bool
    public var canUndo: Bool { undoAvailable && canProceed && !replacing && !(requiresCopyThenRemoval && metadataAtRisk) }

    public init(
        kind: FileOperationKind, crossVolume: Bool, sourceWritable: Bool, destinationWritable: Bool,
        metadataAtRisk: Bool, verificationAvailable: Bool, canUndo: Bool, sourceReadable: Bool = true,
        hasConflict: Bool = false, replacing: Bool = false
    ) {
        self.hasConflict = hasConflict
        self.replacing = replacing
        self.kind = kind
        self.crossVolume = crossVolume
        self.sourceReadable = sourceReadable
        self.sourceWritable = sourceWritable
        self.destinationWritable = destinationWritable
        self.metadataAtRisk = metadataAtRisk
        self.verificationAvailable = verificationAvailable
        self.undoAvailable = canUndo
    }

    public fileprivate(set) var alreadyCompleted = false

    public var requiresCopyThenRemoval: Bool { !alreadyCompleted && kind == .move && crossVolume }
    public var canRemoveOriginal: Bool {
        !alreadyCompleted && kind == .move && destinationWritable && sourceWritable && (!crossVolume || (verificationAvailable && sourceReadable))
    }
    public var canProceed: Bool { !alreadyCompleted && (kind == .copy ? sourceReadable && destinationWritable : canRemoveOriginal) }
    public var needsConfirmation: Bool { canProceed && metadataAtRisk }

    public var message: String {
        if alreadyCompleted { return kind == .move ? "Already moved." : "Already copied." }
        if !destinationWritable { return "Cannot write to the destination. The original will stay in place." }
        if kind == .move && !sourceWritable { return "Cannot remove the original from its folder. Move blocked." }
        if kind == .copy && !sourceReadable { return "Cannot read the source. Copy blocked." }
        if !canProceed { return "Cannot verify the copy. The original will stay in place." }
        var result =
            requiresCopyThenRemoval
            ? "Copy to the other volume, verify the copy, then remove the original only if verification succeeds."
            : kind == .copy ? "Copy and keep the original." : "Move on the same volume."
        if replacing {
            result += " Replace the existing item."
        } else if hasConflict {
            result += " An item already exists. Replacing it will prevent Undo for that item."
        }
        if metadataAtRisk { result += " The destination may lose metadata such as tags, permissions or resource forks." }
        if !canUndo { result += " Undo will be unavailable for this item." }
        return result
    }
}

/// Worker-only probes. Use the entry's device (including symlinks), but follow the destination folder.
struct TransferProbe {
    // Overrides may close over mutable state. Only the original system checks are
    // safe to run on independent workers, even when an override wraps a default.
    fileprivate private(set) var systemChecks = true
    init() {}

    var crossVolume: (URL, URL) -> Bool? = { source, folder in
        var entry = stat(), directory = stat()
        guard lstat(source.path, &entry) == 0, stat(folder.path, &directory) == 0 else { return nil }
        return entry.st_dev != directory.st_dev
    }
    {
        didSet { systemChecks = false }
    }
    var writable: (URL) -> Bool = { folder in
        let path = folder.path
        var info = stat()
        return stat(path, &info) == 0 && TransferProbe.writableDirectory(path, info)
    }
    {
        didSet { systemChecks = false }
    }
    var supportsMetadata: (URL) -> Bool = { folder in
        TransferProbe.preservesMetadata(folder.path)
    }
    {
        didSet { systemChecks = false }
    }

    private static func writableDirectory(_ path: String, _ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR
            && info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0
            && access(path, W_OK | X_OK) == 0
    }

    private static func preservesMetadata(_ path: String) -> Bool {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else { return false }
        return withUnsafeBytes(of: volume.f_fstypename) { bytes in
            let type = bytes.prefix { $0 != 0 }
            return type.elementsEqual("apfs".utf8) || type.elementsEqual("hfs".utf8)
        }
    }

    private func removable(_ url: URL, _ info: stat) -> Bool {
        let parent = url.deletingLastPathComponent()
        var directory = stat()
        guard writable(parent), stat(parent.path, &directory) == 0, directory.st_dev == info.st_dev,
            info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
            directory.st_mode & mode_t(S_ISVTX) == 0 || directory.st_uid == getuid() || info.st_uid == getuid()
        else { return false }
        return FileManager.default.isDeletableFile(atPath: url.path)
    }

    /// The receipt moves every child out of its parent before unlinking it. Check
    /// even empty directories and hidden entries, without descending through links.
    private func removableTree(_ root: URL, cancellation: DiskCancellation) -> Bool {
        var pending = [root]
        do {
            while let folder = pending.popLast() {
                try cancellation.check()
                guard writable(folder) else { return false }
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                    try cancellation.check()
                    let child = folder.appendingPathComponent(name, isDirectory: false)
                    var info = stat()
                    guard lstat(child.path, &info) == 0, removable(child, info) else { return false }
                    if info.st_mode & S_IFMT == S_IFDIR { pending.append(child) }
                }
            }
            return true
        } catch { return false }
    }

    /// Confirm the verifier can open the input and read back entries on the destination.
    /// The initial tree scan uses the receipt's own supported types and link handling.
    /// Placement takes a fresh receipt. Later checks only rescan removal permissions.
    private func canVerify(_ source: URL, type: mode_t, folder: URL, scan: DiskCancellation?) -> Bool {
        guard access(folder.path, R_OK | X_OK) == 0 else { return false }
        switch type {
        case S_IFREG:
            let fd = open(source.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        case S_IFLNK:
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: source.path)) != nil
        case S_IFDIR:
            guard let scan else { return true }
            return (try? LocalMoveRemovalReceipt(source: source, cancellation: scan)) != nil
        default: return false
        }
    }

    func inspect(
        _ kind: FileOperationKind, _ source: URL, _ target: URL, replacing: Bool = false,
        scan: DiskCancellation? = nil, revalidating: Bool = false, forFileJob: Bool = false
    ) -> TransferNotice {
        let folder = target.deletingLastPathComponent()
        var entry = stat(), existing = stat()
        let sourcePath = source.path
        let found = lstat(sourcePath, &entry) == 0
        let conflict = lstat(target.path, &existing) == 0
        let knownTarget = conflict || errno == ENOENT
        // Share the two fresh stat records within this one inspection only. Never
        // reuse permissions, volume or metadata support across publication gates.
        let crossing: Bool?
        let folderPath = folder.path
        let nativeCopy = kind == .copy && forFileJob && systemChecks
        var directory = stat()
        var present = false
        if nativeCopy {
            present = stat(folderPath, &directory) == 0
            crossing = found && present ? entry.st_dev != directory.st_dev : nil
        } else {
            crossing = crossVolume(source, folder)
        }
        let copies = kind == .copy || crossing != false
        let type = entry.st_mode & S_IFMT
        let readable =
            type == S_IFLNK
            || ((type == S_IFREG || type == S_IFDIR)
                && access(sourcePath, type == S_IFDIR ? R_OK | X_OK : R_OK) == 0)
        let destination =
            knownTarget && (nativeCopy ? present && Self.writableDirectory(folderPath, directory) : writable(folder))
            && (!replacing || (conflict && removable(target, existing)))
        // A regular FileJob copy never removes its source. Don't walk the tree ahead of
        // inventory or reopen files on each recheck for a move receipt it cannot use.
        // Administrator batches require a verifier even for copies and keep the full probe.
        let needsReceipt = kind == .move || !forFileJob
        let removesTree = kind == .move && copies && type == S_IFDIR
        let sourceWritable =
            needsReceipt && found && removable(source, entry)
            && (!removesTree || removableTree(source, cancellation: scan ?? DiskCancellation()))
        return TransferNotice(
            kind: kind, crossVolume: crossing ?? true, sourceWritable: sourceWritable,
            destinationWritable: destination,
            metadataAtRisk: copies && (crossing == nil || !(nativeCopy ? Self.preservesMetadata(folderPath) : supportsMetadata(folder))),
            verificationAvailable: needsReceipt && found && readable && crossing != nil
                && canVerify(source, type: type, folder: folder, scan: copies && !revalidating ? scan : nil),
            canUndo: found && destination && (kind == .copy || crossing != nil), sourceReadable: found && readable,
            hasConflict: conflict && !FilePath.sameItem(source, target), replacing: replacing)
    }
}

extension FileOperationsController {
    /// Wait only on the worker. Stop and interruption also release a copyfile callback
    /// when the presentation has not replied or the main queue is busy.
    func reviewTransfer(
        _ activity: Activity, sources: [URL], window: AnyObject?,
        publish: @escaping (Activity) -> TransferNotice?
    ) -> Bool {
        let reply = WorkerReply<Bool>()
        let control = activity.control
        DispatchQueue.main.async { [weak self, weak activity] in
            guard let self, let activity, !control.isCancelled, !control.isInterrupted else {
                reply.finish(false)
                return
            }
            let risk = publish(activity)
            self.activityDidChange()
            guard let risk else { reply.finish(true); return }
            guard activity.allowsAuthorization, let ui = self.ui, !control.isCancelled, !control.isInterrupted else {
                reply.finish(false)
                return
            }
            activity.state = .waiting
            self.activityDidChange()
            ui.confirmTransferRisk(risk, sources: sources, window: window, job: control) { accepted in
                reply.finish(accepted)
            }
        }
        while !control.isCancelled && !control.isInterrupted {
            if let accepted = reply.wait() {
                DispatchQueue.main.async { [weak self, weak activity] in
                    guard let activity, activity.state == .waiting else { return }
                    activity.rate.reset()
                    activity.state = control.isPaused ? .paused : .running
                    self?.activityDidChange()
                }
                return accepted && !control.isCancelled && !control.isInterrupted
            }
        }
        DispatchQueue.main.async { [weak self] in self?.ui?.cancelTransferRisk(for: control) }
        return false
    }

    /// Parallelize only independent system probes. Keep review, consent and
    /// subsequent publication checks in their original order and at their original gates.
    func initialNotices(
        _ job: FileJob, folder: URL, probe: TransferProbe, cancellation: DiskCancellation
    ) -> [TransferNotice]? {
        let kind = job.kind, urls = job.sources
        if kind == .copy, probe.systemChecks, urls.count >= 64, let first = urls.first,
            job.shareCheck == nil, job.completedTransfers.isEmpty, job.resumePoints.isEmpty,
            !job.isCancelled, !job.isInterrupted
        {
            let target = folder.appendingPathComponent(first.exactFileName, isDirectory: false)
            let workers = FileJob.copyWorkerLimit(source: first, destination: target)
            let parent = first.deletingLastPathComponent()
            if workers > 1, urls.allSatisfy({ $0.deletingLastPathComponent() == parent }) {
                let control = job.control
                let slices = OSAllocatedUnfairLock(initialState: Array(repeating: [TransferNotice](), count: workers))
                DispatchQueue.concurrentPerform(iterations: workers) { lane in
                    let range = (lane * urls.count / workers)..<((lane + 1) * urls.count / workers)
                    var notices = [TransferNotice]()
                    notices.reserveCapacity(range.count)
                    let native = TransferProbe()
                    for source in urls[range] {
                        guard !control.isCancelled, !control.isInterrupted else { return }
                        let target = folder.appendingPathComponent(source.exactFileName, isDirectory: false)
                        notices.append(native.inspect(.copy, source, target, scan: cancellation, forFileJob: true))
                    }
                    slices.withLock { [notices] in $0[lane] = notices }
                }
                let notices = slices.withLock { $0.flatMap { $0 } }
                return notices.count == urls.count ? notices : nil
            }
        }
        var inspected: [TransferNotice] = []
        inspected.reserveCapacity(urls.count)
        for source in urls {
            guard !job.isCancelled, !job.isInterrupted else { return nil }
            let target = folder.appendingPathComponent(source.exactFileName, isDirectory: false)
            if let completed = job.completedTransfers[source], FileJob.itemExists(at: completed) {
                // Preserve the source index used by FileJob, without requesting a second transfer.
                var notice = TransferNotice(
                    kind: kind, crossVolume: false, sourceWritable: false, destinationWritable: false,
                    metadataAtRisk: false, verificationAvailable: false, canUndo: false, sourceReadable: false)
                notice.alreadyCompleted = true
                inspected.append(notice)
            } else {
                inspected.append(probe.inspect(kind, source, target, scan: cancellation, forFileJob: true))
            }
        }
        return inspected
    }

    /// Called by the queue worker. Finish the batch review before FileJob can stage the first item.
    func preflight(_ job: FileJob, activity: Activity, folder: URL, probe: TransferProbe, window: AnyObject?) {
        let kind = job.kind, urls = job.sources
        let cancellation = job.control.asDiskCancellation()
        guard let notices = initialNotices(job, folder: folder, probe: probe, cancellation: cancellation) else { return }
        let risks = notices.indices.filter { notices[$0].needsConfirmation }
        let affected = risks.map { urls[$0] }
        let allowed = reviewTransfer(activity, sources: affected, window: window) { activity in
            activity.transferNotices = notices
            activity.notice = activity.transferNoticeText
            return risks.first.map { notices[$0] }
        }
        if !allowed && !job.isInterrupted && !job.isCancelled {
            job.cancel()
            DispatchQueue.main.async {
                activity.notice = "Transfer cancelled before any changes. Metadata loss was not approved for this batch."
                self.activityDidChange()
            }
        }
        job.transferPlan = notices.map { ($0.crossVolume, allowed && $0.needsConfirmation, $0.canUndo) }
        job.onResolvedTarget = { [weak activity, weak self] index, target, replacing in
            guard replacing || notices[index].hasConflict || (urls.count > 1 && notices[index].requiresCopyThenRemoval) else { return }
            guard let self, let activity else { return }
            _ = self.reviewTransfer(activity, sources: [], window: window) { activity in
                activity.transferNotices[index].replacing = replacing
                let originalName = target.exactFileName == urls[index].exactFileName
                activity.transferNotices[index].hasConflict = replacing || (notices[index].hasConflict && originalName)
                activity.notice = activity.transferNotices[index].message
                return nil
            }
        }
        job.confirmMetadataLoss = { [weak activity, weak self] index in
            guard let self, let activity else { return false }
            return self.reviewTransfer(activity, sources: [urls[index]], window: window) { activity in
                activity.transferNotices[index].metadataAtRisk = true
                activity.notice = activity.transferNotices[index].message
                return activity.transferNotices[index]
            }
        }
        job.validateTransfer = { index, source, target, replacing in
            let initial = notices[index]
            guard !initial.alreadyCompleted else {
                throw FileOperationError.failed("The completed destination disappeared. Review the transfer before retrying.")
            }
            let current = probe.inspect(kind, source, target, replacing: replacing, scan: cancellation, revalidating: true, forFileJob: true)
            for notice in [initial, current] {
                guard notice.destinationWritable, kind != .move || notice.sourceWritable else {
                    throw POSIXError(.EACCES)
                }
                guard notice.canProceed else {
                    let message = notice.sourceReadable ? notice.message : "\(source.exactFileName) — \(notice.message)"
                    throw FileOperationError.failed(message)
                }
            }
            guard current.crossVolume == initial.crossVolume,
                !current.metadataAtRisk || (allowed && initial.needsConfirmation)
            else { throw FileOperationError.failed("Transfer conditions changed. Review the destination and retry.") }
            return current.crossVolume
        }
        job.parallelValidationSafe = kind == .copy && probe.systemChecks
    }
}

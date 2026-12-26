import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// App-wide file operations: clipboard (cut/copy/paste), jobs and their progress, undo/redo, the Trash.
/// Mirrors KIO's job tracker + FileUndoManager. Main thread only; questions and progress go through `ui`.
public final class FileOperationsController {
    public static let shared = FileOperationsController()
    public static let cutChanged = Notification.Name("PorpoiseCutChanged")
    static let undoChanged = Notification.Name("PorpoiseUndoChanged")
    /// Posted after an operation with the folders it touched (KDirNotify equivalent); views reload at once.
    public static let foldersChanged = Notification.Name("PorpoiseFoldersChanged")

    /// Posts `foldersChanged` for each URL and its parent folder: "paths" has their paths, and "remote" the servers'
    /// folders with their server (`remoteKey`), since a path alone ("/") names a folder on every server.
    public static func notifyChanged(_ urls: [URL]) {
        // Completion runs on the main thread. Resolve shared parents in batches, preserving
        // each entry's leaf even if it is a symlink or has just been removed.
        let local = urls.filter(\.isFileURL)
        var dirs = Set(FilePath.keys(local))
        let parents = Set(local.lazy.map { $0.deletingLastPathComponent().path })
        dirs.formUnion(parents.lazy.map(FilePath.canonical))
        var remote = Set<String>()
        for url in urls where !url.isFileURL {
            let parent = url.deletingLastPathComponent()
            dirs.insert(url.path)
            dirs.insert(parent.path)
            remote.insert(remoteKey(url))
            remote.insert(remoteKey(parent))
        }
        NotificationCenter.default.post(name: foldersChanged, object: nil, userInfo: ["paths": dirs, "remote": remote])
    }

    /// A server's folder as `foldersChanged` names it: scheme, server and path, without a trailing slash or a query.
    public static func remoteKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) ?? URLComponents()
        parts.query = nil; parts.fragment = nil; parts.user = nil; parts.password = nil
        parts.scheme = parts.scheme?.lowercased(); parts.host = parts.host?.lowercased()
        while parts.percentEncodedPath.count > 1 && parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.string ?? url.absoluteString
    }

    /// Dialogs and progress (set by the app; without it nothing is confirmed and conflicts cancel).
    public var ui: FileOperationsUI?
    public var clipboard: FileClipboard = LocalClipboard()
    /// Undoes cloud changes (tests pair a controller with their own accounts model).
    public weak var cloud: CloudAccounts?

    var undoStack: [UndoRecord] = []
    var reviewedReceipts: [Int: ReviewedTrash.Receipts] = [:]
    /// Undo and redo that copy data between volumes run here, one at a time and in order.
    /// Per-controller execution seam; jobs capture it before leaving the main thread.
    typealias LocalUndo = (UndoRecord, ([URL]) throws -> [(original: URL, inTrash: URL)]) throws -> UndoRecord?
    var localUndo: LocalUndo?
    let undoQueue = DispatchQueue(label: "porpoise.undo", qos: .userInitiated)
    /// Undos and redos still running (off the main thread, or at a service): until they're done there's no other.
    var undosRunning = 0
    /// Counts the actions recorded: one recorded while an undo runs means its result can't be redone.
    var actionsRecorded = 0
    var redoStack: [UndoRecord] = []
    private var cutChangeCount = -1
    public private(set) var cutURLs: Set<URL> = []
    /// Every job of this session, queued, running or ended (the Activity window), oldest first.
    public internal(set) var activities: [Activity] = []
    /// Where unfinished jobs are written down, to be resumed after a relaunch.
    public var journals = JournalStore(folder: JournalStore.defaultFolder)
    public var transferStages = TransferStageJournal.shared
    public var driveJournals = DriveMutationJournal.shared
    /// An explicit recovery store set; nil discovers the registered provider journals.
    var cloudTransferJournals: [CloudTransferJournal]?
    public var history = OperationHistory.shared
    /// Cancelling a remote transfer (by activity).
    var remoteCancel: [UUID: () -> Void] = [:]
    /// Once shutdown starts, finishing a worker must not start another queued operation.
    var isInterrupting = false
    var transferProbe = TransferProbe()
    /// Tests: adjusts each local job before it's queued (no clones, slower chunks…).
    var prepareJob: ((FileJob) -> Void)?
    #if PORPOISE_TEST_HOOKS
    var authorizationAttempted: (() -> Void)?
    #endif
    var environment = JobEnvironmentMonitor.shared

    public init() {}

    // MARK: Clipboard

    public func copy(_ urls: [URL], cut: Bool) {
        guard !urls.isEmpty else { return }
        clipboard.write(urls)
        cutChangeCount = cut ? clipboard.changeCount : -1
        cutURLs = cut ? Set(urls) : []
        NotificationCenter.default.post(name: Self.cutChanged, object: nil)
    }

    /// Files on the clipboard (from Porpoise, Finder or any other app), and items of remote locations
    /// Porpoise copied (sftp://, ftp://, adb://). Web links and other URLs are not files to paste.
    public var clipboardURLs: [URL] {
        clipboard.readURLs().filter { $0.isFileURL || RemoteFS.isRemote($0) }
    }

    var clipboardIsCut: Bool { clipboard.changeCount == cutChangeCount }

    /// "Paste", "Paste 3 Files", "Paste One Folder" — Dolphin's dynamic label.
    public var pasteTitle: String {
        let urls = clipboardURLs
        if urls.isEmpty { return "Paste" }
        let dirs = urls.filter {
            $0.isFileURL ? (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true : $0.hasDirectoryPath
        }.count
        if urls.count == 1 { return dirs == 1 ? "Paste One Folder" : "Paste One File" }
        if dirs == urls.count { return "Paste \(urls.count) Folders" }
        if dirs == 0 { return "Paste \(urls.count) Files" }
        return "Paste \(urls.count) Items"
    }

    public func paste(into folder: URL, window: AnyObject?, done: (([URL]) -> Void)? = nil) {
        let urls = clipboardURLs
        guard !urls.isEmpty else { return }
        let cut = clipboardIsCut
        let changeCount = clipboard.changeCount
        runWithMoveReceipts(
            cut ? .move : .copy, urls, to: folder, window: window,
            moved: { [weak self] moved in
                if cut, let self, self.clipboard.changeCount == changeCount, self.cutChangeCount == changeCount, !moved.isEmpty {
                    let remaining = urls.filter { moved[$0] == nil }
                    self.cutURLs = Set(remaining)
                    if remaining.isEmpty {
                        self.cutChangeCount = -1
                        self.clipboard.clear()
                    } else {
                        self.clipboard.write(remaining)
                        self.cutChangeCount = self.clipboard.changeCount
                    }
                    NotificationCenter.default.post(name: Self.cutChanged, object: nil)
                }
            }, done: done)
    }

    // MARK: Jobs

    /// Where disks are mounted, for the guard above every move, trash and delete. Tests give a scratch folder instead,
    /// so a broken guard can never reach a real disk.
    public var mountIdentity: (URL) -> String? = ShareBinding.mountedIdentity
    public var observeShareRead: ((String, URL) -> Void)?
    var observeShareEffect: ((String, URL, URL) -> Void)?
    var beforeShareCheck: ((String) -> Void)?
    public var volumeRoots: () -> Set<String> = DesktopVolumes.mountPoints

    /// `sound` plays once the job has done something (Finder's trash sounds).
    public func run(
        _ kind: FileOperationKind, _ urls: [URL], to folder: URL? = nil, window: AnyObject?, sound: FinderSound? = nil,
        allowDeleteFallback: Bool = true, allowAuthorization: Bool = true, resumePoints: [URL: ResumePoint] = [:],
        completedTransfers: [URL: URL] = [:], done: (([URL]) -> Void)? = nil
    ) {
        runWithMoveReceipts(
            kind, urls, to: folder, window: window, sound: sound, allowDeleteFallback: allowDeleteFallback,
            allowAuthorization: allowAuthorization, resumePoints: resumePoints, completedTransfers: completedTransfers, moved: nil, done: done)
    }

    /// Receipts identify actual moves. A separate entry point preserves existing trailing completion closures.
    public func runWithMoveReceipts(
        _ kind: FileOperationKind, _ urls: [URL], to folder: URL? = nil, window: AnyObject?, sound: FinderSound? = nil,
        allowDeleteFallback: Bool = true, allowAuthorization: Bool = true, resumePoints: [URL: ResumePoint] = [:],
        automationJournal: JobJournal? = nil, completedTransfers: [URL: URL] = [:],
        reviewedTrash: ReviewedTrash? = nil, moved: (([URL: URL]) -> Void)?, done: (([URL]) -> Void)? = nil
    ) {
        if let automationJournal {
            guard automationJournal.allowsAuthorization == false, automationJournal.automationApproval != nil,
                automationJournal.operation == kind, kind == .copy || kind == .move,
                automationJournal.destination == folder, folder?.isFileURL == true,
                automationJournal.items.map(\.source) == urls, urls.allSatisfy(\.isFileURL)
            else { done?([]); return }
        }
        if let reviewedTrash {
            guard kind == .trash, !urls.isEmpty, reviewedTrash.urls == urls,
                urls.allSatisfy({ $0.isFileURL && !AppLibrary.isBuiltIn($0) })
            else {
                done?([]); return
            }
        }
        guard !urls.isEmpty else { return }
        let locations = urls + [folder].compactMap { $0 }
        guard sharesAvailable(shareBindings(locations), locations) else {
            showErrors(["The network share is unavailable or its path has changed."], window: window)
            moved?([:]); done?([]); return
        }
        // A disk is ejected, never moved, trashed or deleted, to a server or anywhere (its contents would go). The rest
        // still runs. Checked before anything, remote destinations included.
        if kind == .move || kind == .trash || kind == .delete, urls.contains(where: \.isFileURL) {
            let mounts = volumeRoots()
            let disks = urls.filter { DesktopVolumes.isVolume($0, mounts: mounts) }
            if !disks.isEmpty {
                showErrors(["Disks can’t be moved, moved to the Trash or deleted. Eject them instead."], window: window)
                let rest = urls.filter { !disks.contains($0) }
                guard reviewedTrash == nil, !rest.isEmpty else {
                    moved?([:])
                    done?([])
                    return
                }
                runWithMoveReceipts(
                    kind, rest, to: folder, window: window, sound: sound, allowDeleteFallback: allowDeleteFallback,
                    allowAuthorization: allowAuthorization, resumePoints: resumePoints, automationJournal: automationJournal,
                    completedTransfers: completedTransfers,
                    moved: moved, done: done)
                return
            }
        }
        if urls.contains(where: { !$0.isFileURL }) || (folder.map { !$0.isFileURL } ?? false) {
            runRemote(kind, urls, to: folder, window: window, done: done, moved: moved)
            return
        }
        let job = FileJob(kind: kind, sources: urls, destinationFolder: folder, control: JobControl(policy: Settings.shared.transferPolicy))
        job.shareCheck = transferGuard(urls, folder)
        job.resumePoints = resumePoints
        job.completedTransfers = completedTransfers
        job.conflictRule = Settings.shared.transferConflictRule
        job.comparisonOptions = TransferCompareOptions(method: Settings.shared.transferCompareMethod)
        job.disposeReplacedItem = replacementDisposal
        job.trashItem = { try TrashService.shared.trash([$0]).first?.inTrash }
        prepareJob?(job)
        let activity = Activity(kind: kind, sources: urls, destination: folder, job: job)
        activity.originWindow = window
        activity.allowsAuthorization = allowAuthorization && automationJournal == nil && reviewedTrash == nil
        if let automationJournal, let approval = automationJournal.automationApproval {
            approval.bind(to: job, resumed: automationJournal.replaces != nil)
            activity.automationJournal = automationJournal
            activity.retryUnsafe = true
        }
        if let reviewedTrash {
            activity.reviewedTrash = true
            activity.retryUnsafe = true
            reviewedTrash.bind(to: job)
        }
        activity.start = { [weak self, weak activity] in
            guard let self, let activity, activity.state == .queued else { return }
            self.start(
                activity, job: job, window: window, sound: sound, allowDeleteFallback: allowDeleteFallback && !activity.reviewedTrash,
                reviewedTrash: reviewedTrash, moved: moved, done: done)
        }
        enqueue(activity)
    }

    /// Runs a queued job.
    private func start(
        _ activity: Activity, job: FileJob, window: AnyObject?, sound: FinderSound?, allowDeleteFallback: Bool,
        reviewedTrash: ReviewedTrash?, moved: (([URL: URL]) -> Void)?, done: (([URL]) -> Void)?
    ) {
        let kind = activity.kind, urls = activity.sources, folder = activity.destination
        began(activity)
        TrashService.shared.record([])
        ui?.jobStarted(activity)
        job.onNoSpace = { [weak self, weak activity, weak job] bytes in
            guard let job else { return false }
            return self?.awaitDiskSpace(bytes, activity: activity, job: job.control, window: window) ?? false
        }
        job.onProgress = { [weak self, weak activity] p in
            DispatchQueue.main.async {
                // Keep the full review on Activity, freeing the inline status for speed and progress.
                if let activity, !activity.transferNotices.isEmpty, p.phase == .transferring,
                    p.doneBytes > 0 || p.doneItems > 0
                {
                    activity.notice = nil
                }
                if let activity { self?.ui?.jobProgressed(activity, p) }
                if let activity { self?.progressed(activity, p) }
            }
        }
        job.resolveConflict = { [weak self, weak activity, weak job] info in
            guard let job else { return .init(.cancel) }
            return self?.awaitConflict(info, kind: kind, activity: activity, job: job.control, window: window) ?? .init(.cancel)
        }
        let probe = transferProbe
        let store = activity.isJournaled ? journals : nil
        let id = activity.id
        DispatchQueue.global(qos: .userInitiated).async {
            var record: UndoRecord?
            var fatal: Error?
            do {
                try job.checkAutomationApproval?()
                for url in urls { try job.shareCheck?("queued", url, folder ?? url) }
                if (kind == .copy || kind == .move), let folder {
                    self.preflight(job, activity: activity, folder: folder, probe: probe, window: window)
                }
                if let store, !store.readyForMutation(id) {
                    job.interrupt()
                    job.control.finish()
                } else {
                    record = try job.run()
                }
            } catch {
                job.control.finish()
                fatal = error
            }
            let checkpointFailed = job.isInterrupted && store?.checkpointFailed(id) == true
            TrashService.shared.flush()
            DispatchQueue.main.async {
                Self.notifyChanged(urls + (folder.map { [$0] } ?? []) + job.results)
                let backgroundRetry =
                    !activity.reviewedTrash && (kind == .trash || kind == .delete) && !job.denied.isEmpty && !job.isCancelled
                    && !job.isInterrupted
                if !activity.transferNotices.isEmpty && !job.isCancelled { activity.notice = nil }
                if !backgroundRetry { self.ui?.jobFinished(activity) }
                if let r = record {
                    if let reviewedTrash { self.reviewedReceipts[self.undoStack.count] = reviewedTrash.receipts(for: r) }
                    self.pushUndo(r)
                }
                let transfer = kind == .copy || kind == .move
                let automationErrors =
                    !transfer && !activity.allowsAuthorization && !job.denied.isEmpty
                    ? [
                        activity.reviewedTrash
                            ? "Reviewed items cannot be moved with administrator access." : "Automation transfers never use administrator access."
                    ] : []
                var errs =
                    automationErrors + job.errors + (fatal.map { [($0 as? LocalizedError)?.errorDescription ?? $0.localizedDescription] } ?? [])
                if checkpointFailed {
                    activity.retryUnsafe = true
                    errs.append(
                        "Porpoise stopped because it couldn't save recovery information. Check available space and review the files before retrying.")
                }
                self.ended(activity, errors: errs, cause: job.firstError ?? fatal)
                if activity.reviewedTrash {
                    if case .trashed(let pairs) = record { done?(pairs.map(\.original)) } else { done?([]) }
                }
                if job.isInterrupted {
                    // A live checkpoint failure must settle the caller. Quitting
                    // and identity-check interruptions keep the usual recovery path.
                    if checkpointFailed && !self.isInterrupting {
                        self.ui?.showTransferErrors(activity, window: window)
                        moved?(job.movedItems)
                        if !activity.reviewedTrash { done?(job.results) }
                    }
                    return
                }
                // One sound per action: now, or once the items needing authentication are done too.
                let deniedLeft = !activity.reviewedTrash && !transfer && !job.denied.isEmpty && !job.isCancelled
                if record != nil && !deniedLeft { sound?.play() }
                if !errs.isEmpty && !job.isCancelled { self.ui?.showTransferErrors(activity, window: window) }
                if !job.untrashable.isEmpty && !job.isCancelled {
                    if allowDeleteFallback {
                        self.offerDelete(job.untrashable, window: window)
                    } else {
                        self.showErrors(
                            ["These items could not be moved to Trash: " + job.untrashable.map(\.path).joined(separator: ", ")], window: window)
                    }
                }
                if deniedLeft {
                    self.retryDenied(
                        kind, job.denied, targets: job.deniedTargets, to: folder, window: window, allowAuthorization: activity.allowsAuthorization
                    ) { more in
                        if backgroundRetry { self.ui?.jobFinished(activity) }
                        if record != nil || !more.isEmpty { sound?.play() }
                        moved?(job.movedItems)
                        done?(job.results + more)
                    }
                } else {
                    moved?(job.movedItems)
                    if !activity.reviewedTrash { done?(job.results) }
                }
            }
        }
    }

    /// Moves items to the Trash; `sound` is Finder's: "move to trash", or "drag to trash" for the Dock's Trash.
    /// Apps go to the Trash like any other item, as in Finder: their support files stay unless the user asks for
    /// `reviewingLeftovers` (Remove App and Leftovers…) or turned on `Settings.reviewAppLeftovers`; either first
    /// reviews related Library files.
    public func trash(_ urls: [URL], window: AnyObject?, sound: FinderSound = .moveToTrash, reviewingLeftovers: Bool = false) {
        guard !urls.isEmpty else { return }
        let reviewsApps = reviewingLeftovers || (Settings.shared.reviewAppLeftovers && urls.contains(where: Self.isApplication))
        if reviewsApps, !urls.allSatisfy(\.isFileURL) || !urls.contains(where: Self.isApplication) {
            showErrors(["Select local applications and files for Application Cleanup."], window: window)
            return
        }
        let cloud = urls.filter(PlacesModel.isCloud)
        if !cloud.isEmpty { ui?.trashCloud(cloud, window: window) }
        let remote = urls.filter { !$0.isFileURL && !PlacesModel.isCloud($0) }
        if !remote.isEmpty {
            // Remote locations have no Trash (Dolphin deletes permanently there, after asking). Local items
            // in the same selection still go to the Trash.
            let q = Confirmation(
                message: remote.count == 1
                    ? "Permanently delete “\(remote[0].exactFileName)”?" : "Permanently delete these \(remote.count) items?",
                detail: "Remote locations don't have a Trash. This action cannot be undone.",
                confirmTitle: "Delete", warning: true, destructive: true)
            if confirm(q, window: window) { runRemote(.delete, remote, to: nil, window: window, done: nil) }
        }
        // Apple's own apps live on the read-only system volume: macOS doesn't allow removing them.
        let builtIn = urls.filter { $0.isFileURL && AppLibrary.isBuiltIn($0) }
        if !builtIn.isEmpty {
            _ = confirm(
                Confirmation(
                    message: builtIn.count == 1
                        ? "“\(AppLibrary.displayName(builtIn[0]))” is part of macOS and can't be moved to the Trash."
                        : "\(builtIn.count) of these items are part of macOS and can't be moved to the Trash.",
                    detail: "macOS keeps its built-in apps on a protected system volume."), window: window)
        }
        let local = urls.filter { $0.isFileURL && !AppLibrary.isBuiltIn($0) }
        guard !local.isEmpty else { return }
        if reviewsApps {
            guard let ui, ui.reviewsAppCleanup else {
                showErrors(["Application cleanup needs a review window."], window: window)
                return
            }
            let initial = local.map(JobJournal.Fingerprint.root)
            ui.reviewAppCleanup(local, window: window) { review in
                guard let review else { return }
                guard Set(local).isSubset(of: review.urls),
                    zip(initial, local).allSatisfy({ $0.0?.matchesRoot($0.1) == true })
                else {
                    self.showErrors(["The selected items changed. Review them again."], window: window)
                    return
                }
                self.runWithMoveReceipts(
                    .trash, review.urls, window: window, sound: sound,
                    allowDeleteFallback: false, allowAuthorization: false, reviewedTrash: review, moved: nil)
            }
            return
        }
        trashLocal(local, window: window, sound: sound, allowDeleteFallback: true)
    }

    public func trashDuplicates(_ review: ReviewedTrash, window: AnyObject?, done: @escaping ([URL]) -> Void) {
        let question = Confirmation(
            message: "Move \(review.urls.count) marked copies to Trash?",
            detail: "Porpoise will check each copy and its keeper again. If anything changes, the operation stops.",
            confirmTitle: "Move to Trash")
        guard confirm(question, window: window) else { done([]); return }
        runWithMoveReceipts(
            .trash, review.urls, window: window, sound: .moveToTrash,
            allowDeleteFallback: false, allowAuthorization: false, reviewedTrash: review, moved: nil, done: done)
    }

    /// A local app whose leftovers Remove App and Leftovers… can review (not one of macOS's own).
    public static func isApplication(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "app" && !AppLibrary.isBuiltIn(url)
    }

    private func trashLocal(_ local: [URL], window: AnyObject?, sound: FinderSound, allowDeleteFallback: Bool, confirmed: Bool = false) {
        if !confirmed && Settings.shared.confirmTrash {
            let q = Confirmation(
                message: local.count == 1
                    ? "Do you really want to move “\(local[0].exactFileName)” to the Trash?"
                    : "Do you really want to move these \(local.count) items to the Trash?",
                confirmTitle: "Move to Trash", suppressible: true)
            guard confirm(q, window: window, dontAskAgain: { Settings.shared.confirmTrash = false }) else { return }
        }
        run(.trash, local, window: window, sound: sound, allowDeleteFallback: allowDeleteFallback)
    }

    /// Finder: items on a volume without a Trash can only be deleted right away, after asking.
    func offerDelete(_ urls: [URL], window: AnyObject?) {
        let q = Confirmation(
            message: urls.count == 1
                ? "“\(urls[0].exactFileName)” can't be moved to the Trash. Do you want to delete it immediately?"
                : "These \(urls.count) items can't be moved to the Trash. Do you want to delete them immediately?",
            detail: "Their volume has no Trash. This action cannot be undone.",
            confirmTitle: "Delete", warning: true, destructive: true)
        guard confirm(q, window: window) else { return }
        run(.delete, urls, window: window)
    }

    public func delete(_ urls: [URL], window: AnyObject?) {
        // Cloud items are never deleted from here: they go to the service's Trash, where they can be restored.
        let cloud = urls.filter(PlacesModel.isCloud)
        if !cloud.isEmpty { ui?.trashCloud(cloud, window: window) }
        let urls = urls.filter { !PlacesModel.isCloud($0) }
        guard !urls.isEmpty else { return }
        if Settings.shared.confirmDelete {
            let q = Confirmation(
                message: urls.count == 1
                    ? "Do you really want to delete “\(urls[0].exactFileName)”?"
                    : "Do you really want to delete these \(urls.count) items?",
                detail: "This action cannot be undone.",
                confirmTitle: "Delete", warning: true, destructive: true, suppressible: true)
            guard confirm(q, window: window, dontAskAgain: { Settings.shared.confirmDelete = false }) else { return }
        }
        run(.delete, urls, window: window)
    }

    /// Empties the Trash of the home folder and of every mounted volume, as Finder does.
    public func emptyTrash(window: AnyObject?) { emptyTrash(Self.allTrashFolders(), window: window) }

    /// Empties these Trash folders (tests pass their own, never the user's Trash).
    func emptyTrash(_ folders: [URL], window: AnyObject?) {
        let fm = FileManager.default
        let items = folders.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        if items.isEmpty { return }
        if Settings.shared.confirmEmptyTrash {
            let q = Confirmation(
                message: "Do you really want to empty the Trash? All items will be deleted.",
                detail: "This action cannot be undone.",
                confirmTitle: "Empty Trash", warning: true, destructive: true, suppressible: true)
            guard confirm(q, window: window, dontAskAgain: { Settings.shared.confirmEmptyTrash = false }) else { return }
        }
        FinderSound.emptyTrash.play()  // Finder plays it as emptying starts
        run(.delete, items, window: window)
    }

    /// ~/.Trash plus the per-user Trash folders of other mounted volumes (/Volumes/X/.Trashes/<uid>).
    private static func allTrashFolders() -> [URL] {
        let fm = FileManager.default
        var folders = [TrashInfo.folder]
        for v in fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [] where v.path != "/" {
            let t = v.appendingPathComponent(".Trashes/\(getuid())")
            if FileJob.itemExists(at: t), !folders.contains(t) { folders.append(t) }
        }
        return folders
    }

    // MARK: Talking to the user

    /// Asks through `ui`; `dontAskAgain` runs when the user confirmed with "Do not ask again" ticked.
    func confirm(_ q: Confirmation, window: AnyObject?, dontAskAgain: (() -> Void)? = nil) -> Bool {
        guard let answer = ui?.confirm(q, window: window), answer.confirmed else { return false }
        if answer.dontAskAgain { dontAskAgain?() }
        return true
    }

    func showErrors(_ errs: [String], window: AnyObject?) { ui?.showErrors(errs, window: window) }
}

extension FileOperationsController {
    func awaitDiskSpace(_ bytes: Int64, activity: Activity?, job: JobControl, window: AnyObject?) -> Bool {
        let reply = WorkerReply<ConflictAnswer>()
        job.pause()
        DispatchQueue.main.async { [weak self, weak activity] in
            guard let self, let ui = self.ui, !job.isCancelled, !job.isInterrupted else { reply.finish(.init(.cancel)); return }
            activity?.state = .paused
            self.activityDidChange()
            ui.resolveDiskFull(destination: activity?.destination, source: activity?.sources.first, neededBytes: bytes, window: window, job: job) {
                retry in
                job.resume()
                if !retry { job.cancel() }
                activity?.rate.reset()
                activity?.state = .running
                self.activityDidChange()
                reply.finish(.init(retry ? .overwrite : .cancel))
            }
        }
        while true {
            if let answer = reply.wait() { return answer.resolution == .overwrite }
            if job.isCancelled || job.isInterrupted {
                DispatchQueue.main.async { [weak self] in self?.ui?.cancelConflict(for: job) }
                return false
            }
        }
    }

    /// Only the worker waits. Sheets and unrelated jobs keep servicing the main run loop.
    func awaitConflict(_ info: ConflictInfo, kind: FileOperationKind, activity: Activity?, job: JobControl, window: AnyObject?) -> ConflictAnswer {
        let reply = WorkerReply<ConflictAnswer>()
        DispatchQueue.main.async { [weak self, weak activity] in
            guard let self, let ui = self.ui, !job.isCancelled, !job.isInterrupted else { reply.finish(.init(.cancel)); return }
            activity?.state = .waiting
            self.activityDidChange()
            ui.resolveConflict(info, kind: kind, window: window, job: job) { [weak self, weak activity] answer in
                activity?.rate.reset()
                if activity?.state == .waiting { activity?.state = job.isPaused ? .paused : .running }
                self?.activityDidChange()
                reply.finish(answer)
            }
        }
        while true {
            if let answer = reply.wait() { return answer }
            if job.isCancelled || job.isInterrupted {
                DispatchQueue.main.async { [weak self] in self?.ui?.cancelConflict(for: job) }
                return .init(.cancel)
            }
        }
    }
}

final class WorkerReply<Answer>: @unchecked Sendable {
    private let condition = NSCondition()
    private var answer: Answer?
    func finish(_ answer: Answer) {
        condition.lock(); defer { condition.unlock() }
        guard self.answer == nil else { return }
        self.answer = answer
        condition.signal()
    }
    func wait() -> Answer? {
        condition.lock(); defer { condition.unlock() }
        if answer == nil { _ = condition.wait(until: Date().addingTimeInterval(0.1)) }
        return answer
    }
}

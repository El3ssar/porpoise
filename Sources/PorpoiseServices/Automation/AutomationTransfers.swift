import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// Render only one bounded page of the approved list. Keep the destination
/// visible at the start of every page, even for requests with long paths.
public struct AutomationTransferReview {
    private static let pageSize = 100
    private let sources: [URL]
    private let destination: URL

    public init(sources: [URL], destination: URL) {
        self.sources = sources
        self.destination = destination
    }

    public var pageCount: Int { (sources.count + Self.pageSize - 1) / Self.pageSize }

    public func text(page: Int) -> String? {
        guard page >= 0, page < pageCount else { return nil }
        let start = page * Self.pageSize, end = min(start + Self.pageSize, sources.count)
        let paths = sources[start..<end].map { AutomationDisplay.quotedPath($0.path) }
        return "Destination\n" + AutomationDisplay.quotedPath(destination.path)
            + "\n\nSources \(start + 1)–\(end) of \(sources.count)\n" + paths.joined(separator: "\n")
    }
}

/// Bind consent to the local entries displayed by the sheet. No directory enumeration or file reads.
public struct AutomationTransferSnapshot: Codable, Sendable, Equatable {
    public static let sourceLimit = 100_000
    public static let limitMessage = "To review every source before approval, request at most \(sourceLimit) items at a time."

    private static func localVolume(_ url: URL) -> Bool {
        var info = statfs()
        return statfs(url.path, &info) == 0 && (info.f_flags & UInt32(MNT_LOCAL)) != 0
    }

    private struct Identity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: time_t
        let birthNanos: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            birthSeconds = value.st_birthtimespec.tv_sec
            birthNanos = value.st_birthtimespec.tv_nsec
        }
    }

    private struct Entry: Codable, Equatable, Sendable {
        let url: URL
        let mountGeneration: UInt64
        let parent: Identity
        let identity: Identity
        let mode: mode_t
        let size: off_t
        let changedSeconds: time_t
        let changedNanos: Int
        let folder: Identity?

        /// Previous items in this batch can legitimately change a folder's
        /// size and timestamps. Its directory entry and resolved target must stay put.
        func sameDirectory(as other: Entry) -> Bool {
            mode & S_IFMT == S_IFDIR && parent == other.parent && identity == other.identity && url == other.url && mode == other.mode
                && mountGeneration == other.mountGeneration
        }

        func sameDestination(as other: Entry) -> Bool {
            url == other.url && mountGeneration == other.mountGeneration && parent == other.parent && identity == other.identity && mode == other.mode
                && folder != nil && folder == other.folder
        }

        init?(_ url: URL, destination: Bool, isLocal: (URL) -> Bool) {
            guard url.isFileURL, url.host?.isEmpty != false || url.host == "localhost",
                url.path.hasPrefix("/"), !url.path.contains("\0"),
                let mountGeneration = FileOperationsController.shareReadGeneration(url)
            else { return nil }
            var parent = stat(), entry = stat()
            let directory = url.deletingLastPathComponent()
            guard isLocal(directory), stat(directory.path, &parent) == 0,
                lstat(url.path, &entry) == 0
            else { return nil }
            // statfs follows the final link. Preserve local symlink sources as
            // entries, but always check the volume reached by a destination.
            if destination || entry.st_mode & S_IFMT != S_IFLNK {
                guard isLocal(url) else { return nil }
            }
            self.url = url
            self.mountGeneration = mountGeneration
            self.parent = Identity(parent)
            identity = Identity(entry)
            mode = entry.st_mode
            size = entry.st_size
            changedSeconds = entry.st_ctimespec.tv_sec
            changedNanos = entry.st_ctimespec.tv_nsec
            // A source symlink is the item being transferred. A destination symlink
            // is traversed, so its target directory must still be the same object.
            if destination {
                var target = stat()
                guard stat(url.path, &target) == 0, target.st_mode & S_IFMT == S_IFDIR else { return nil }
                folder = Identity(target)
            } else {
                folder = nil
            }
        }
    }

    private let sources: [Entry]
    private let destination: Entry

    public static func capture(sources: [URL], destination: URL) async -> Self? {
        await Task.detached(priority: .userInitiated) {
            captureNow(sources: sources, destination: destination)
        }.value
    }

    static func captureNow(sources: [URL], destination: URL, isLocal: (URL) -> Bool = localVolume) -> Self? {
        guard (1...sourceLimit).contains(sources.count) else { return nil }
        var entries = [Entry]()
        for url in sources {
            guard let entry = Entry(url, destination: false, isLocal: isLocal) else { return nil }
            entries.append(entry)
        }
        guard let folder = Entry(destination, destination: true, isLocal: isLocal) else { return nil }
        return Self(sources: entries, destination: folder)
    }

    /// Construct M4 recovery evidence on the approval worker, never by
    /// re-reading paths later as the asynchronous journal queue drains.
    func approvedJournal(kind: FileOperationKind, sources urls: [URL], destination folder: URL) -> JobJournal? {
        guard kind == .copy || kind == .move, urls == sources.map(\.url), folder == destination.url else { return nil }
        var journal = JobJournal(id: UUID(), kind: kind, sources: urls, destination: folder)
        journal.allowsAuthorization = false
        journal.automationApproval = self
        guard journal.destinationIdentity != nil,
            journal.items.allSatisfy({ $0.parentIdentity != nil && $0.fingerprint != nil }),
            Self.captureNow(sources: urls, destination: folder) == self
        else { return nil }
        return journal
    }

    /// Resuming a subset must not reapprove the current occupants of those paths.
    /// Completed siblings can already have moved, changing the destination's timestamps.
    func permitsRecovery(of journal: JobJournal) -> Bool {
        guard journal.allowsAuthorization == false, journal.operation == .copy || journal.operation == .move,
            journal.destination == destination.url,
            let current = Entry(destination.url, destination: true, isLocal: Self.localVolume),
            destination.sameDestination(as: current)
        else { return false }
        let approved = Dictionary(sources.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        for item in journal.items where journal.unfinished(item) {
            guard let source = approved[item.source] else { return false }
            // M4 separately checks the published copy when the original has gone.
            if item.state == .placed && !FileJob.itemExists(at: item.source) { continue }
            guard Entry(item.source, destination: false, isLocal: Self.localVolume) == source else { return false }
        }
        return true
    }

    func subset(_ urls: [URL]) -> Self? {
        let approved = Dictionary(sources.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let selected = urls.compactMap { approved[$0] }
        guard !selected.isEmpty, selected.count == urls.count else { return nil }
        return Self(sources: selected, destination: destination)
    }

    func bind(to job: FileJob, resumed: Bool = false) {
        let sources = job.sources, destination = job.destinationFolder
        let changed = FileOperationError.failed("The approved items or destination changed. Review the paths and request the transfer again.")
        job.checkAutomationApproval = {
            guard let destination, let current = Self.captureNow(sources: sources, destination: destination),
                self.sources == current.sources,
                resumed ? self.destination.sameDestination(as: current.destination) : self.destination == current.destination
            else {
                throw changed
            }
        }
        job.checkAutomationItem = { index, nested in
            guard self.sources.indices.contains(index), sources.indices.contains(index), let destination,
                let source = Entry(sources[index], destination: false, isLocal: Self.localVolume),
                nested ? self.sources[index].sameDirectory(as: source) : self.sources[index] == source,
                let current = Entry(destination, destination: true, isLocal: Self.localVolume),
                self.destination.sameDestination(as: current)
            else {
                throw changed
            }
        }
    }
}

extension JobJournal {
    /// Preserve original identities when M4 moves unfinished siblings to the
    /// front of a successor journal. The store appends the remaining evidence.
    func automationSuccessor(for sources: [URL]) -> JobJournal? {
        guard allowsAuthorization == false, let approval = automationApproval?.subset(sources) else { return nil }
        let bySource = Dictionary(items.filter(unfinished).map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
        var successor = self
        successor.replaces = id
        successor.automationApproval = approval
        successor.items = sources.compactMap { source in
            guard let prior = bySource[source] else { return nil }
            return Item(source: source, fingerprint: prior.fingerprint, parentIdentity: prior.parentIdentity)
        }
        return successor.items.count == sources.count ? successor : nil
    }
}

extension FileOperationsController {
    /// Visible immediately, but owns no filesystem job until the app's native confirmation succeeds.
    public func queueAutomation(_ kind: FileOperationKind, sources: [URL], destination: URL, window: AnyObject?) -> Activity {
        let pending = Activity(kind: kind, sources: sources, destination: destination, job: nil)
        pending.originWindow = window
        pending.allowsAuthorization = false
        pending.retryUnsafe = true  // A retained approval placeholder must never become a retryable transfer.
        pending.awaitingAutomationApproval = true
        pending.state = .waiting
        pending.notice = "Awaiting approval in Porpoise"
        activities.append(pending)
        activityDidChange()
        return pending
    }

    /// Neither the wire protocol nor the CLI can call this; the app supplies the native approval result.
    @MainActor public func finishAutomationApproval(
        _ pending: Activity, approved: Bool, snapshot: AutomationTransferSnapshot, stillAllowed: () -> Bool
    ) async {
        guard pending.awaitingAutomationApproval, activities.contains(where: { $0 === pending }) else { return }
        var evidence: JobJournal?
        if approved, !pending.control.isCancelled, !pending.control.isInterrupted, !isInterrupting,
            !Task.isCancelled, stillAllowed(), let destination = pending.destination
        {
            let sources = pending.sources, kind = pending.kind
            evidence = await Task.detached(priority: .userInitiated) {
                snapshot.approvedJournal(kind: kind, sources: sources, destination: destination)
            }.value
        }
        guard pending.awaitingAutomationApproval, activities.contains(where: { $0 === pending }) else { return }
        pending.awaitingAutomationApproval = false
        activities.removeAll { $0 === pending }
        startQueued()
        guard approved, !pending.control.isCancelled, !pending.control.isInterrupted, !isInterrupting, !Task.isCancelled else { return }
        guard stillAllowed(), let evidence else {
            showErrors(
                ["The approval expired, access was disabled, or an item or destination changed. Review the paths and request the transfer again."],
                window: pending.originWindow)
            return
        }
        runWithMoveReceipts(
            pending.kind, pending.sources, to: pending.destination, window: pending.originWindow,
            allowAuthorization: false, automationJournal: evidence, moved: nil)
    }
}

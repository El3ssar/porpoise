import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// The review window returns evidence, not just paths. A worker rechecks
/// that evidence after confirmation, immediately before each Trash call.
public struct ReviewedTrash {
    /// Never offer path-only Redo after restoring a reviewed removal. Partial
    /// Undo consumes only its restored pairs and leaves the rest guarded.
    struct Receipts {
        private var destinations: [URL: URL] = [:]
        fileprivate var originals: [URL: Items.Item] = [:]

        init() {}

        /// Path reuse in Trash must not let an old Undo restore a replacement.
        /// Preflight the complete record before creating folders and recheck
        /// immediately before each exclusive move, including rollback.
        func restore(_ record: UndoRecord, move: (URL, URL) throws -> Void) throws -> UndoRecord? {
            guard case .trashed(let pairs) = record else { throw FileOperationError.failed("Expected a Trash receipt.") }
            func validate(_ from: URL, _ to: URL) throws {
                let original = destinations[from] == to ? to : from
                guard (destinations[from] == to || destinations[to] == from),
                    let item = originals[original], item.identity == TrashIdentity(from)
                else { throw ReviewedTrash.changed(from) }
            }
            for pair in pairs { try validate(pair.inTrash, pair.original) }
            return try FileActions.checkedUndo(record, trash: { _ in throw CocoaError(.featureUnsupported) }) { from, to in
                try validate(from, to)
                try move(from, to)
            }
        }

        mutating func record(_ receipt: UndoRecord) {
            guard case .trashed(let pairs) = receipt else { return }
            for pair in pairs { destinations[pair.inTrash] = pair.original }
        }

        mutating func consumed(by inverse: UndoRecord) -> Bool {
            guard case .moved(let restored) = inverse else { return false }
            var consumed = false
            for pair in restored where destinations[pair.from] == pair.to {
                destinations.removeValue(forKey: pair.from)
                consumed = true
            }
            return consumed
        }
    }

    func receipts(for record: UndoRecord) -> Receipts {
        var receipts = Receipts()
        receipts.originals = items
        receipts.record(record)
        return receipts
    }

    /// Moving to Trash changes the name and ctime. The underlying object must
    /// retain its volume, inode, birth timestamp and type across that rename.
    fileprivate struct TrashIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let seconds: time_t
        let nanos: Int
        let type: mode_t

        init?(_ url: URL) {
            var info = stat()
            guard url.isFileURL, lstat(url.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
            type = info.st_mode & S_IFMT
        }
    }

    public struct Items {
        fileprivate struct Item {
            let identity: TrashIdentity
            let entry: DiskEntry
            let snapshot: JobJournal.Fingerprint
            init(_ url: URL) throws {
                guard let identity = TrashIdentity(url), let entry = try? PhysicalTreeScanner.entry(url), !entry.symlink,
                    let snapshot = JobJournal.Fingerprint.snapshot(url),
                    identity == TrashIdentity(url), try PhysicalTreeScanner.entry(url) == entry
                else { throw ReviewedTrash.changed(url) }
                self.identity = identity
                self.entry = entry
                self.snapshot = snapshot
            }

            func check() throws {
                guard snapshot.matches(entry.url), try PhysicalTreeScanner.entry(entry.url) == entry else {
                    throw ReviewedTrash.changed(entry.url)
                }
            }
        }
        fileprivate let items: [URL: Item]
        fileprivate let urls: [URL]
        public init(_ urls: [URL], cancellation: DiskCancellation = DiskCancellation()) throws {
            var items: [URL: Item] = [:]
            for url in urls {
                try cancellation.check()
                guard items[url] == nil else { throw ReviewedTrash.changed(url) }
                items[url] = try Item(url)
            }
            self.items = items
            self.urls = urls
        }
    }

    private static func changed(_ url: URL) -> FileOperationError {
        .failed("“\(url.lastPathComponent)” changed or could not be verified. Review the selection again.")
    }

    public let urls: [URL]
    private let items: [URL: Items.Item]
    private let recheck: (URL, DiskCancellation) throws -> Void

    init(_ selection: Items, recheck: @escaping (URL, DiskCancellation) throws -> Void = { _, _ in }) {
        self.urls = selection.urls
        self.items = selection.items
        self.recheck = recheck
    }

    public static func duplicates(
        _ groups: [DuplicateGroup], marked: Set<URL>, cancellation: DiskCancellation
    ) throws -> Self {
        let urls = try DuplicateFinder.validate(groups, marked: marked, cancellation: cancellation)
        let selected = Set(urls)
        let items = try Items(urls, cancellation: cancellation)
        var keepers: [URL: (DuplicateFile, String)] = [:]
        for group in groups {
            let chosen = group.files.filter { selected.contains($0.entry.url) }
            guard !chosen.isEmpty else { continue }
            guard let keeper = group.files.first(where: { !selected.contains($0.entry.url) }) else {
                throw FileChecksumError.noKeeper
            }
            for file in chosen {
                let url = file.entry.url
                guard file.entry.identity == items.items[url]?.entry.identity,
                    file.entry.identity != keeper.entry.identity
                else { throw FileChecksumError.unsafeReview }
                keepers[url] = (keeper, group.digest)
            }
        }
        return Self(items) { url, token in
            guard let (keeper, digest) = keepers[url], let item = items.items[url],
                try FileChecksums.digest(url, expected: item.entry, cancellation: token) == digest,
                try FileChecksums.digest(keeper.entry.url, expected: keeper.entry, cancellation: token) == digest,
                try PhysicalTreeScanner.entry(keeper.entry.url).identity == keeper.entry.identity
            else { throw FileChecksumError.unsafeReview }
        }
    }

    public static func cleanup(
        originals: Items, candidates: Items, review: CleanupReview, selected: Set<URL>,
        running: @escaping () -> [URL], catalog: @escaping (DiskCancellation, [URL]) -> CleanupCatalog
    ) throws -> Self {
        let apps = review.applications
        let paths = Set(originals.urls.filter(FileOperationsController.isApplication).map { $0.standardizedFileURL.path })
        guard !paths.isEmpty, Set(apps.map { $0.url.standardizedFileURL.path }) == paths else {
            throw FileOperationError.failed("The selected apps could not be verified. Please scan again.")
        }
        let related = review.candidates.filter { selected.contains($0.url) }
        guard related.count == selected.count, related.allSatisfy({ $0.canRemove }) else {
            throw FileOperationError.failed("Shared or uncertain data must be kept.")
        }
        // Keep the installed applications in place while checking their
        // ownership of each support file. Abort the rest on any refusal.
        var entries = originals.items
        for item in related {
            guard let captured = candidates.items[item.url], captured.entry == item.entry,
                entries[item.url] == nil
            else { throw changed(item.url) }
            entries[item.url] = captured
        }
        let urls = related.map(\.url) + originals.urls
        let selection = Items(items: entries, urls: urls)
        return Self(selection) { url, token in
            guard let item = related.first(where: { $0.url == url }) else { return }
            let installed = catalog(token, running())
            try token.check()
            for app in apps {
                guard installed.applications.contains(app),
                    let original = originals.urls.first(where: { $0.standardizedFileURL.path == app.url.standardizedFileURL.path }),
                    let evidence = originals.items[original]
                else { throw changed(app.url) }
                try evidence.check()
            }
            _ = try AppCleanupScanner.validate([item], applications: apps, installed: installed)
        }
    }

    /// The sequential FileJob records Undo pairs only for actual Trash receipts.
    /// No generic permission or permanent-delete retry may consume this review.
    func bind(to job: FileJob) {
        let move = job.trashItem
        let control = job.control
        // Never suspend a validated move and dispatch it later against stale paths.
        // FileJob handles pauses between items. A mid-check pause needs a fresh review.
        let token = DiskCancellation(isCancelled: { control.isCancelled || control.isPaused })
        var index = 0
        job.trashItem = { url in
            guard index < urls.count, url == urls[index], let item = items[url] else { throw Self.changed(url) }
            do {
                if index == 0 {
                    for source in urls {
                        try token.check()
                        try items[source]?.check()
                    }
                }
                try recheck(url, token)
                try token.check()
                try item.check()
                try token.check()
                guard let target = try move(url) else {
                    throw FileOperationError.failed("Trash did not return a location for “\(url.lastPathComponent)”.")
                }
                index += 1
                return target
            } catch {
                index = urls.count
                if FileErrorKind.classify(error) == .permission {
                    throw FileOperationError.failed("Access was denied. Review the selected items again before moving them to Trash.")
                }
                throw FileOperationError.failed("Trash stopped at “\(url.lastPathComponent)”. \(error.localizedDescription)")
            }
        }
    }
}

extension ReviewedTrash.Items {
    fileprivate init(items: [URL: Item], urls: [URL]) { self.items = items; self.urls = urls }
}

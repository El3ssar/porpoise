import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// Crash records for private local staging and claimed move sources. Writes finish before destructive work.
public final class TransferStageJournal: @unchecked Sendable {
    public static let shared = TransferStageJournal(
        folder: JournalStore.defaultFolder.deletingLastPathComponent().appendingPathComponent("TransferStages"))
    struct Identity: Codable, Equatable, Sendable {
        let volume: String
        let inode: UInt64
        init(_ url: URL, volumeUUID: (URL) -> String?) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let volumeURL = info.st_mode & S_IFMT == S_IFLNK ? url.deletingLastPathComponent() : url
            if let uuid = volumeUUID(volumeURL) {
                volume = "uuid:" + uuid
            } else {
                volume = Self.mountIdentity(volumeURL) ?? "device:\(info.st_dev)"
            }
            inode = info.st_ino
        }

        static func mountIdentity(_ volumeURL: URL) -> String? {
            var filesystem = statfs()
            if statfs(volumeURL.path, &filesystem) == 0 {
                let from = withUnsafeBytes(of: filesystem.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                let type = withUnsafeBytes(of: filesystem.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                let mount = URL(string: from.hasPrefix("//") ? "mount:" + from : from)
                let safe = mount.map(RemoteFS.withoutPassword)?.absoluteString ?? from
                var hash = ChecksumHasher(.sha256)
                hash.update(Data(safe.utf8))
                return "mount:" + type + ":" + hash.finalize()
            }
            return nil
        }
    }
    struct Record: CloudJournalRecord {
        var version = 1
        let operationID: UUID
        let holding: URL
        let identity: Identity
        let parentIdentity: Identity
        var source: URL?
        var sourceIdentity: Identity?
        var target: URL?
        var targetIdentity: Identity?
        var stageFolder: JobJournal.FolderIdentity?
        var stageGeneration: JobJournal.Fingerprint?
        var claimedGeneration: JobJournal.Fingerprint?
        var targetGeneration: JobJournal.Fingerprint?
        var verified = false
        var deleting = false
        var preserved = false
    }
    public struct Retained: Sendable {
        public let url: URL
        public let message: String
    }
    let store: CloudJournal<Record>
    private let lock = NSLock()
    let volumeUUID: JobJournal.VolumeLookup
    private var active: Set<UUID> = []
    private static let recoveryQueue = DispatchQueue(label: "porpoise.transfer-stage-recovery", qos: .utility)

    public convenience init(folder: URL) {
        self.init(folder: folder, volumeUUID: JobJournal.systemVolumeUUID)
    }
    init(folder: URL, volumeUUID: @escaping @Sendable (URL) -> String?) {
        store = CloudJournal(folder: folder)
        self.volumeUUID = volumeUUID
    }
    private func identity(_ url: URL) throws -> Identity { try Identity(url, volumeUUID: volumeUUID) }

    private func id(_ holding: URL) throws -> UUID {
        guard let id = UUID(uuidString: String(holding.lastPathComponent.suffix(36))) else { throw CloudJournalError.invalidRecord }
        return id
    }
    public func checkpoint(_ checkpoint: LocalMoveRemovalReceipt.Checkpoint) throws {
        try self.checkpoint(checkpoint, replaying: false)
    }

    func checkpoint(_ checkpoint: LocalMoveRemovalReceipt.Checkpoint, replaying: Bool) throws {
        switch checkpoint {
        case .claimed(let holding, let source, let target, let verified):
            let id = try id(holding)
            var record =
                try store.load(id)
                ?? Record(
                    operationID: id, holding: holding, identity: identity(holding), parentIdentity: identity(holding.deletingLastPathComponent()))
            guard try identity(holding) == record.identity else { throw CloudJournalError.invalidRecord }
            record.source = source; record.target = target.map(RemoteFS.withoutPassword); record.verified = verified
            if record.sourceIdentity == nil { record.sourceIdentity = try identity(source) }
            // A second interruption must never turn a disputed replay into automatic cleanup.
            // A successful removal or cancellation clears this record through .finished.
            if replaying && verified { record.preserved = true }
            if verified, !replaying, let target, target.isFileURL {
                record.targetIdentity = try identity(target)
                record.targetGeneration = JobJournal.Fingerprint.snapshot(target)
                record.claimedGeneration = JobJournal.Fingerprint.snapshot(holding.appendingPathComponent(source.lastPathComponent))
            }
            try saveActive(record)
        case .finished(let holding): try finish(holding)
        case .deleting(let holding):
            guard var record = try store.load(id(holding)) else { throw CloudJournalError.invalidRecord }
            record.deleting = true
            try saveActive(record)
        case .deletingEntry: break
        }
    }

    func stage(_ holding: URL) throws {
        let id = try id(holding)
        var record = try Record(
            operationID: id, holding: holding, identity: identity(holding), parentIdentity: identity(holding.deletingLastPathComponent()))
        // Only contents supplied at registration are covered by this checkpoint.
        // RemoteTransferJob registers an empty folder. It never checkpoints the
        // download bytes, so every nonempty interrupted download needs review.
        guard let folder = JobJournal.FolderIdentity(holding, volumeUUID: volumeUUID) else { throw CloudJournalError.invalidRecord }
        record.stageFolder = folder
        if !(try FileManager.default.contentsOfDirectory(atPath: holding.path)).isEmpty {
            guard let snapshot = JobJournal.Fingerprint.snapshot(holding) else { throw CloudJournalError.invalidRecord }
            record.stageGeneration = snapshot
        }
        try saveActive(record)
    }
    public func publicationCheckpoint(_ checkpoint: FilePublication.Checkpoint) throws {
        switch checkpoint {
        case .protecting(let holding, let original, let incoming):
            let id = try id(holding)
            var record =
                try store.load(id)
                ?? Record(
                    operationID: id, holding: holding, identity: identity(holding), parentIdentity: identity(holding.deletingLastPathComponent()))
            guard try identity(holding) == record.identity else { throw CloudJournalError.invalidRecord }
            record.source = original; record.sourceIdentity = try identity(original)
            record.target = incoming; record.targetIdentity = try identity(incoming)
            record.preserved = true
            try saveActive(record)
        case .previousClaimed: break
        case .finished(let holding): try finish(holding)
        }
    }
    private func saveActive(_ record: Record) throws {
        let inserted = lock.withLock { active.insert(record.operationID).inserted }
        do { try store.save(record) } catch {
            if inserted { _ = lock.withLock { active.remove(record.operationID) } }
            throw error
        }
    }
    func preserve(_ holding: URL) throws {
        let id = try id(holding)
        guard var record = try store.load(id) else { return }
        record.preserved = true
        try store.save(record)
    }
    func finish(_ holding: URL) throws {
        let id = try id(holding)
        try store.remove(id)
        _ = lock.withLock { active.remove(id) }
    }
    /// An ended job may have retained a holding tree; make it eligible for the next recovery pass.
    func release(_ holding: URL) {
        if let id = try? id(holding) { _ = lock.withLock { active.remove(id) } }
    }
    /// Index claims once per planning pass, including partially deleted trees.
    func moveHoldings() throws -> [String: [URL]] {
        var result: [String: [URL]] = [:]
        for record in try store.all() {
            // Replacement publication also records a source, but it is the old
            // destination. It cannot be a claim on an interrupted move's source.
            guard let source = record.source,
                !(record.preserved && !record.verified && record.holding.lastPathComponent == ".porpoise-replaced-" + record.operationID.uuidString)
            else { continue }
            var info = stat()
            if lstat(record.holding.path, &info) != 0, errno == ENOENT { continue }
            let claimed = record.holding.appendingPathComponent(source.lastPathComponent)
            result[source.path, default: []].append(FileJob.itemExists(at: claimed) ? claimed : record.holding)
        }
        return result
    }

    public func recover(completion: @escaping @MainActor @Sendable ([Retained]) -> Void) {
        Self.recoveryQueue.async {
            let retained = self.recover()
            Task { @MainActor in completion(retained) }
        }
    }
    /// Must run off the main thread. A changed/missing target or uncertain ownership always retains data.
    func recover() -> [Retained] {
        var retained: [Retained] = []
        do {
            for var record in try store.all() {
                guard lock.withLock({ active.insert(record.operationID).inserted }) else { continue }
                defer { _ = lock.withLock { active.remove(record.operationID) } }
                do {
                    // An unmounted source volume must not look like an already removed holding folder.
                    guard let parent = try? identity(record.holding.deletingLastPathComponent()), parent.volume == record.parentIdentity.volume else {
                        continue
                    }
                    guard parent == record.parentIdentity else {
                        throw CloudJournalError.invalidRecord
                    }
                    var info = stat()
                    if lstat(record.holding.path, &info) != 0 {
                        guard errno == ENOENT else { throw CloudJournalError.invalidRecord }
                        try finish(record.holding)
                        continue
                    }
                    guard record.source != nil || record.holding.lastPathComponent == ".porpoise-transfer-" + record.operationID.uuidString,
                        try identity(record.holding) == record.identity, info.st_mode & S_IFMT == S_IFDIR,
                        record.stageFolder == nil || JobJournal.FolderIdentity(record.holding, volumeUUID: volumeUUID) == record.stageFolder
                    else { throw CloudJournalError.invalidRecord }
                    // Manual review may have moved the last item out, or the process
                    // may have died just before .finished. Never recurse here.
                    if rmdir(record.holding.path) == 0 {
                        try finish(record.holding)
                        continue
                    }
                    guard !record.preserved else { throw CloudJournalError.invalidRecord }
                    if let source = record.source {
                        let claimed = record.holding.appendingPathComponent(source.lastPathComponent)
                        if FileJob.itemExists(at: claimed) {
                            guard !record.deleting, try identity(claimed) == record.sourceIdentity else { throw CloudJournalError.invalidRecord }
                            if !record.verified {
                                try restore(claimed, to: source)
                            } else {
                                // Only an intact claim can be restored when a live move's
                                // target changed. Unknown claims stay at their recorded path.
                                guard record.claimedGeneration?.matches(claimed) == true else { throw CloudJournalError.invalidRecord }
                                do {
                                    guard let target = record.target, let expectedTarget = record.targetIdentity,
                                        try identity(target) == expectedTarget,
                                        record.targetGeneration?.matches(target) == true
                                    else {
                                        throw CloudJournalError.invalidRecord
                                    }
                                    let receipt = try LocalMoveRemovalReceipt(
                                        source: claimed,
                                        onCheckpoint: { checkpoint in
                                            if case .claimed(_, _, _, true) = checkpoint,
                                                record.targetGeneration?.matches(target) != true
                                            {
                                                throw CloudJournalError.invalidRecord
                                            }
                                            if case .deleting = checkpoint {
                                                var committing = record
                                                committing.deleting = true
                                                try self.store.save(committing)
                                                record = committing
                                            }
                                        })
                                    guard record.claimedGeneration?.matches(claimed) == true else { throw CloudJournalError.invalidRecord }
                                    try receipt.removeSource(afterVerifying: target)
                                } catch {
                                    guard !record.deleting, record.claimedGeneration?.matches(claimed) == true else { throw error }
                                    try restore(claimed, to: source)
                                }
                            }
                        }
                        // Never remove a partially deleted tree or an independently claimed leftover.
                        guard rmdir(record.holding.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    } else {
                        try cleanRegisteredStage(record)
                    }
                    try finish(record.holding)
                } catch {
                    var location = record.holding
                    if record.preserved, record.verified, let source = record.source {
                        let claimed = record.holding.appendingPathComponent(source.lastPathComponent)
                        if FileJob.itemExists(at: claimed) { location = claimed }
                    }
                    retained.append(
                        Retained(
                            url: location,
                            message: "An interrupted transfer kept files at “\(location.path)”. Review them before removing anything."))
                }
            }
        } catch {
            retained.append(Retained(url: store.folder, message: "Transfer recovery records could not be read. They have been kept for review."))
        }
        return retained
    }
    private func cleanRegisteredStage(_ record: Record) throws {
        let folder = record.holding
        // A UUID-shaped attempt name does not prove which bytes the provider wrote.
        guard let expected = record.stageFolder, let generation = record.stageGeneration, generation.matches(folder),
            try identity(folder) == record.identity, JobJournal.FolderIdentity(folder, volumeUUID: volumeUUID) == expected
        else { throw CloudJournalError.invalidRecord }
        try FileManager.default.removeItem(at: folder)
    }

    private func restore(_ claimed: URL, to source: URL) throws {
        try FilePublication.renameExclusively(claimed, to: source)
    }
}

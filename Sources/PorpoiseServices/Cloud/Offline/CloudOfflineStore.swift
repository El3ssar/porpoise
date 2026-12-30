import Darwin
import Foundation
import PorpoiseCore

/// One account's verified bytes. Durable edit sessions live elsewhere and hold entries against eviction.
public actor CloudOfflineStore {
    public nonisolated let directory: URL
    public nonisolated let source: CloudContentSource
    private let directoryIdentity: (dev_t, ino_t, Int, Int)
    private var index: CloudOfflineIndex
    private var progress: [String: Double] = [:]
    private var errors: [String: String] = [:]
    private struct Flight { let id: UUID; let task: Task<URL, Error> }
    private var inFlight: [String: Flight] = [:]
    private var active = 0
    private var reserved: Int64 = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var generation = 0
    private var invalidated = false
    private var removing: Set<String> = []
    private var limit: Int64?
    /// A snapshot is sent at most once per `publishPacing` (150 ms), and the index written at most every `writeDelay`:
    /// downloads report progress per chunk and walks remember per folder, and each used to post and rewrite everything.
    private var publishScheduled = false
    private var writeScheduled = false
    private let publishPacing: @Sendable () async -> Void
    private let writeDelay: UInt64 = 1_000_000_000
    /// The production coalescing window for snapshots. Tests pass a gate instead, to close the window when they choose.
    public static let defaultPublishPacing: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 150_000_000) }
    private let freeSpace: @Sendable () -> (available: Int64, total: Int64)
    private let held: @Sendable (CloudItemRef) async -> Bool
    private let changed: @Sendable (CloudOfflineSnapshot) -> Void
    private let metadataOwnerName: String
    private var metadataDurableOwner = CloudMetadataRetention.Owner()
    private var metadataOwnerComplete = true

    public init(
        source: CloudContentSource, directory: URL, recentLimit: Int64? = 5_000_000_000,
        freeSpace: (@Sendable () -> (available: Int64, total: Int64))? = nil,
        held: @escaping @Sendable (CloudItemRef) async -> Bool = { _ in false },
        changed: @escaping @Sendable (CloudOfflineSnapshot) -> Void = { _ in },
        publishPacing: @escaping @Sendable () async -> Void = CloudOfflineStore.defaultPublishPacing
    ) throws {
        self.source = source; self.directory = directory; self.limit = recentLimit
        metadataOwnerName = CloudMetadataOwnership.key("offline", directory: directory)
        self.held = held; self.changed = changed; self.publishPacing = publishPacing
        self.freeSpace =
            freeSpace ?? {
                let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
                return (values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeTotalCapacity ?? 0))
            }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let identity = try Self.identity(of: directory) else { throw CloudContentError.changed }
        directoryIdentity = identity
        var root = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        let file = directory.appendingPathComponent("index.json")
        var loaded = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(CloudOfflineIndex.self, from: $0) }
        if loaded?.version != 1 { loaded = nil }
        var recovered = loaded ?? CloudOfflineIndex()
        recovered.entries = recovered.entries.filter { _, entry in
            let url = directory.appendingPathComponent(entry.path).standardizedFileURL
            guard url.path.hasPrefix(directory.standardizedFileURL.path + "/objects/"),
                let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else { return false }
            return Int64(size) == entry.size
        }
        // A corrupt index has no trusted ownership records. All disposable objects can be rebuilt.
        if loaded == nil { try? fm.removeItem(at: directory.appendingPathComponent("objects")) }
        self.index = recovered
        metadataDurableOwner = CloudMetadataOwnership.offline(recovered)
        metadataOwnerComplete =
            (loaded != nil || !fm.fileExists(atPath: file.path)) && CloudMetadataOwnership.valid(recovered, account: source.accountID)
        (source as? CloudMetadataOwningContentSource)?.setMetadataOwner(
            metadataOwnerName, owner: metadataDurableOwner, complete: metadataOwnerComplete)
    }

    public func snapshot() -> CloudOfflineSnapshot {
        CloudOfflineSnapshot(entries: index.entries, items: index.items, pins: index.pins, progress: progress, errors: errors)
    }
    public func publish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        Task {
            await publishPacing()
            publishNow()
        }
    }
    private func publishNow() {
        publishScheduled = false
        changed(snapshot())
    }
    public func state(_ ref: CloudItemRef) -> CloudOfflineState {
        if let reason = errors[ref.item] { return .error(reason) }
        if let fraction = progress[ref.item] { return .downloading(fraction) }
        if snapshot().isKept(ref.item) { return .kept }
        return index.entries[ref.item] == nil ? .cloudOnly : .downloaded
    }
    public func usage() -> CloudOfflineUsage { snapshot().usage }
    public func remember(_ items: [CloudRemoteItem]) throws {
        guard !invalidated else { throw CancellationError() }
        var pending = items, seen: Set<String> = []
        while let item = pending.popLast() {
            guard item.ref.account == source.accountID else { throw CloudContentError.unsupported }
            guard seen.insert(item.ref.item).inserted else { continue }
            index.items[item.ref.item] = item
            for parent in item.parents where !seen.contains(parent) {
                if let cached = source.cachedItem(CloudItemRef(account: source.accountID, item: parent)) { pending.append(cached) }
            }
        }
        try persist()
    }
    /// Provider changes: only items the index knows, or that a pin keeps (with their folders). The rest of the
    /// account would grow the index, and every walk over it, with what nobody keeps.
    public func update(_ items: [CloudRemoteItem]) throws {
        let relevant = items.filter { index.items[$0.ref.item] != nil || isKeptThroughParents($0) }
        guard !relevant.isEmpty else { return }
        try remember(relevant)
    }
    private func isKeptThroughParents(_ item: CloudRemoteItem) -> Bool {
        var seen: Set<String> = []
        var pending = [item.ref.item]
        while let id = pending.popLast() {
            guard seen.insert(id).inserted else { continue }
            if index.pins.contains(id) { return true }
            let known = id == item.ref.item ? item : index.items[id] ?? source.cachedItem(CloudItemRef(account: source.accountID, item: id))
            pending += known?.parents ?? []
        }
        return false
    }
    public func localCopy(_ ref: CloudItemRef, revision: String?) throws -> URL? {
        guard !invalidated, ref.account == source.accountID, var entry = index.entries[ref.item], entry.item.revision == revision else { return nil }
        let url = directory.appendingPathComponent(entry.path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            index.entries[ref.item] = nil; try persist(); return nil
        }
        entry.lastUsed = Date(); index.entries[ref.item] = entry; try persist()
        return url
    }
    public func fetch(
        _ item: CloudRemoteItem, keep: Bool = false,
        checkpoint: @escaping @Sendable () async throws -> Void = { try Task.checkCancellation() },
        progress report: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) async throws -> URL {
        guard !invalidated, !removing.contains(item.ref.item) else { throw CancellationError() }
        guard item.ref.account == source.accountID, !item.isFolder, item.canDownload else { throw CloudContentError.unsupported }
        index.items[item.ref.item] = item
        if keep { index.pins.insert(item.ref.item) }
        try persist(now: keep)
        if let copy = try cachedRendition(item) { return copy }
        while let running = inFlight[item.ref.item] {
            _ = try await running.task.value
            // A completed flight may represent another revision or export format of this same item.
            if let copy = try cachedRendition(item) { return copy }
            if inFlight[item.ref.item]?.id == running.id { inFlight[item.ref.item] = nil }
        }
        guard !invalidated, !removing.contains(item.ref.item) else { throw CancellationError() }
        let epoch = generation, flightID = UUID()
        let task = Task { try await self.performFetch(item, epoch: epoch, flightID: flightID, checkpoint: checkpoint, report: report) }
        inFlight[item.ref.item] = Flight(id: flightID, task: task)
        defer { if inFlight[item.ref.item]?.id == flightID { inFlight[item.ref.item] = nil } }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private func cachedRendition(_ item: CloudRemoteItem) throws -> URL? {
        guard index.entries[item.ref.item]?.item.export == item.export else { return nil }
        return try localCopy(item.ref, revision: item.revision)
    }
    private func acquire() async {
        if active < 2 { active += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { active -= 1 } else { waiters.removeFirst().resume() }
    }
    private func performFetch(
        _ item: CloudRemoteItem, epoch: Int, flightID: UUID,
        checkpoint: @escaping @Sendable () async throws -> Void,
        report: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> URL {
        await acquire()
        defer { release(); progress[item.ref.item] = nil; publish() }
        try Task.checkCancellation()
        guard !invalidated, epoch == generation else { throw CancellationError() }
        guard !source.isOffline else { throw CloudContentError.offline }
        do { try await makeSpace(max(0, item.size ?? 0)) } catch { errors[item.ref.item] = error.localizedDescription; publish(); throw error }
        defer { reserved -= max(0, item.size ?? 0) }
        let object = directory.appendingPathComponent("objects").appendingPathComponent(cloudObjectKey(item.ref.item))
        let rendition = cloudObjectKey((item.revision ?? "") + ":" + (item.export ?? ""))
        var folder = object.appendingPathComponent(rendition)
        if item.export != nil || item.size == nil || item.checksum == nil {
            // After a crash between publication and adoption we cannot authenticate these bytes.
            // Leave them untouched. A deterministic sibling keeps subsequent interrupted retries resumable.
            var retry = 0
            while JobJournal.Fingerprint(folder.appendingPathComponent(".partial")) != nil {
                retry += 1
                folder = object.appendingPathComponent(rendition + "-retry-" + String(retry))
            }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let partial = folder.appendingPathComponent(".partial")
        progress[item.ref.item] = 0; errors[item.ref.item] = nil; publish()
        do {
            try await source.download(item, to: partial, checkpoint: checkpoint) { [weak self] bytes, total in
                report(bytes, total)
                Task { await self?.setProgress(item.ref.item, flightID: flightID, bytes: bytes, total: total) }
            }
            // Only a successful handoff transfers ownership. An error may mean an unrelated file occupies this path.
            guard CloudStagedDownload.isPrivateFile(partial), let fingerprint = JobJournal.Fingerprint(partial) else {
                throw CloudContentError.changed
            }
            defer { try? CloudStagedDownload.removeOwned(partial, fingerprint: fingerprint) }
            try Task.checkCancellation()
            guard generation == epoch else { throw CancellationError() }
            return try await adopt(file: partial, as: item)
        } catch {
            errors[item.ref.item] = error.localizedDescription; publish(); throw error
        }
    }
    private func setProgress(_ id: String, flightID: UUID, bytes: Int64, total: Int64?) {
        guard inFlight[id]?.id == flightID, progress[id] != nil else { return }
        progress[id] = total.flatMap { $0 > 0 ? min(1, Double(bytes) / Double($0)) : nil } ?? 0
        publish()
    }
    public func adopt(file: URL, as item: CloudRemoteItem) async throws -> URL {
        try Task.checkCancellation()
        guard !invalidated, !removing.contains(item.ref.item) else { throw CancellationError() }
        guard item.ref.account == source.accountID, !item.isFolder, let name = RemoteParsing.localName(forRemote: item.name) else {
            throw CloudContentError.unsupported
        }
        // A remote filename can itself be ".partial" or a sidecar name. A fresh payload directory
        // also keeps the last indexed copy intact until the new index has been committed.
        let relative =
            "objects/" + cloudObjectKey(item.ref.item) + "/" + cloudObjectKey((item.revision ?? "") + ":" + (item.export ?? ""))
            + "/" + UUID().uuidString + "/" + name
        let target = directory.appendingPathComponent(relative)
        let fm = FileManager.default
        let folder = target.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = folder.appendingPathComponent(UUID().uuidString)
        defer { _ = rmdir(folder.path) }
        try cloudClone(file, to: staged)
        let fingerprint = JobJournal.Fingerprint(staged)
        defer { try? CloudStagedDownload.removeOwned(staged, fingerprint: fingerprint) }
        guard CloudStagedDownload.isPrivateFile(staged) else { throw CloudContentError.changed }
        let size = (try FileManager.default.attributesOfItem(atPath: staged.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard (item.size == nil || item.export != nil || item.size == size), try item.checksum?.verify(staged) != false else {
            throw CloudContentError.checksum
        }
        try Task.checkCancellation()
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        let handle = try FileHandle(forWritingTo: staged); try handle.synchronize(); try handle.close()
        guard renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let previous = index.entries[item.ref.item]
        index.items[item.ref.item] = item
        index.entries[item.ref.item] = CloudOfflineEntry(item: item, path: relative, size: size, lastUsed: Date())
        errors[item.ref.item] = nil
        // Bytes the index doesn't name are never removed: write before anything else can happen.
        try persist(now: true)
        if let previous, previous.path != relative {
            let previousURL = directory.appendingPathComponent(previous.path)
            _ = unlink(previousURL.path)
            _ = rmdir(previousURL.deletingLastPathComponent().path)
        }
        try await trim(excluding: item.ref.item)
        return target
    }
    public func pin(_ refs: [CloudItemRef]) throws {
        guard !invalidated else { throw CancellationError() }
        for ref in refs where ref.account == source.accountID { index.pins.insert(ref.item) }
        try persist(now: true)
    }
    public func unpin(_ refs: [CloudItemRef]) async throws {
        for ref in refs where ref.account == source.accountID { index.pins.remove(ref.item) }
        try persist(now: true); try await trim()
    }
    public func remove(_ refs: [CloudItemRef], unpin: Bool = true) async throws {
        // Removed bytes heal on relaunch (entries without bytes are dropped); a removed pin is intent.
        let intent = unpin && refs.contains { index.pins.contains($0.item) }
        for ref in refs where ref.account == source.accountID {
            guard removing.insert(ref.item).inserted else { throw CancellationError() }
            defer { removing.remove(ref.item) }
            guard !(await held(ref)) else { throw CloudContentError.heldForEditing }
            if unpin, snapshot().inheritedPin(ref.item) != nil {
                throw CloudContentError.unavailable("Kept because a parent folder is kept downloaded.")
            }
            if let flight = inFlight[ref.item] { flight.task.cancel(); _ = try? await flight.task.value }
            try await discardPartials(ref.item)
            if unpin { index.pins.remove(ref.item) }
            if let entry = index.entries.removeValue(forKey: ref.item) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(entry.path).deletingLastPathComponent())
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("objects").appendingPathComponent(cloudObjectKey(ref.item)))
            errors[ref.item] = nil
        }
        try persist(now: intent)
    }
    private func discardPartials(_ id: String) async throws {
        let object = directory.appendingPathComponent("objects").appendingPathComponent(cloudObjectKey(id))
        for folder in (try? FileManager.default.contentsOfDirectory(at: object, includingPropertiesForKeys: nil)) ?? [] {
            try await source.discardPartial(at: folder.appendingPathComponent(".partial"))
        }
    }
    /// Provider removals drop metadata and pin intent as well as bytes. Held edits remain available for conflict UI.
    public func forget(_ refs: [CloudItemRef]) async throws {
        var intent = false
        for ref in refs where ref.account == source.accountID {
            if await held(ref) { continue }
            try await remove([ref], unpin: false)
            index.items[ref.item] = nil
            if index.pins.remove(ref.item) != nil { intent = true }
        }
        try persist(now: intent)
    }
    public func setRecentLimit(_ bytes: Int64?) async throws { limit = bytes; try await trim() }
    public func removeRecent() async throws {
        let refs = index.entries.values.filter { !snapshot().isKept($0.item.ref.item) }.map(\.item.ref)
        for ref in refs where !(await held(ref)) { try await remove([ref]) }
    }
    public func space() -> (available: Int64, reserve: Int64) {
        let values = freeSpace(); return (max(0, values.available - reserved), max(2_000_000_000, values.total / 20))
    }
    private func makeSpace(_ bytes: Int64) async throws {
        var values = space()
        if bytes > max(0, values.available - values.reserve) { try await removeRecent(); values = space() }
        guard bytes <= max(0, values.available - values.reserve) else { throw CloudContentError.lowSpace }
        reserved += bytes
    }
    private func trim(excluding: String? = nil) async throws {
        guard let limit else { return }
        for entry in index.entries.values.sorted(by: { $0.lastUsed < $1.lastUsed }) {
            guard snapshot().usage.recent > limit else { break }
            guard entry.item.ref.item != excluding, !snapshot().isKept(entry.item.ref.item), !(await held(entry.item.ref)) else { continue }
            try await remove([entry.item.ref])
        }
    }
    private static func identity(of directory: URL) throws -> (dev_t, ino_t, Int, Int)? {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CloudContentError.changed }
        return (info.st_dev, info.st_ino, info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec)
    }

    private func ownsDirectory() throws -> Bool {
        guard let current = try Self.identity(of: directory) else { return false }
        guard current == directoryIdentity else { throw CloudContentError.changed }
        return true
    }

    public func wipe() async throws {
        invalidated = true; generation += 1
        let flights = Array(inFlight.values)
        for flight in flights { flight.task.cancel() }
        for flight in flights { _ = try? await flight.task.value }
        // The cache can be cleared externally. Treat absence as success, but never wipe a replacement.
        if try ownsDirectory() {
            for id in Array(index.items.keys) { try await discardPartials(id) }
            if try ownsDirectory() { try FileManager.default.removeItem(at: directory) }
        }
        index = CloudOfflineIndex(); progress = [:]; errors = [:]
        (source as? CloudMetadataOwningContentSource)?.setMetadataOwner(metadataOwnerName, owner: nil, complete: true)
        publish()
    }
    /// `now`: what the user asked for (pins) and bytes just committed are written before returning; the rest (what
    /// was remembered, last use, evictions) a moment later, once for everything that changes meanwhile.
    private func persist(now: Bool = false) throws {
        guard !invalidated else { throw CancellationError() }
        // Until a write commits, both the last durable state and the current intent can own offline bytes.
        (source as? CloudMetadataOwningContentSource)?.setMetadataOwner(
            metadataOwnerName, owner: CloudMetadataOwnership.union(metadataDurableOwner, CloudMetadataOwnership.offline(index)),
            complete: metadataOwnerComplete)
        if now {
            try write()
        } else if !writeScheduled {
            writeScheduled = true
            Task {
                try? await Task.sleep(nanoseconds: writeDelay)
                writeIfScheduled()
            }
        }
        publish()
    }
    private func write() throws {
        writeScheduled = false
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("index.json")
        try JSONEncoder().encode(index).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        metadataDurableOwner = CloudMetadataOwnership.offline(index)
        metadataOwnerComplete = CloudMetadataOwnership.valid(index, account: source.accountID)
        (source as? CloudMetadataOwningContentSource)?.setMetadataOwner(
            metadataOwnerName, owner: metadataDurableOwner, complete: metadataOwnerComplete)
    }
    /// A store wiped, or a folder removed meanwhile (an account, a test's scratch folder), is not written again.
    private func writeIfScheduled() {
        guard writeScheduled, !invalidated, FileManager.default.fileExists(atPath: directory.path) else { return }
        try? write()
    }
}

/// APFS clones retain independent inodes and copy-on-write bytes. Other filesystems get an ordinary copy.
func cloudClone(_ source: URL, to target: URL) throws {
    let cloned = source.withUnsafeFileSystemRepresentation { from in
        target.withUnsafeFileSystemRepresentation { to in
            guard let from, let to else { return false }
            return clonefile(from, to, 0) == 0
        }
    }
    if !cloned { try FileManager.default.copyItem(at: source, to: target) }
}

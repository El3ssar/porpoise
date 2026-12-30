import CoreServices
import Foundation
import ImageIO
import PorpoiseCore
import UniformTypeIdentifiers

public struct BatchRenameSnapshot: Sendable {
    public let entries: [BatchRenameEntry]
    public let existing: [String: [String]]
    public let caseSensitive: [String: Bool]
    let identities: [String: BatchRenameIdentity]
}

struct BatchRenameIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    init(_ url: URL) throws {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        device = UInt64(truncatingIfNeeded: value.st_dev); inode = UInt64(value.st_ino)
    }
}

public struct BatchRenameResult: Sendable {
    public let urls: [URL]
    public let undo: UndoRecord?
}

/// Directory snapshots and media metadata belong to Services; rules and collision planning stay pure in Core.
public enum BatchRenameService {
    public static func snapshot(_ urls: [URL], mediaMetadata: Bool = true) throws -> BatchRenameSnapshot {
        let fm = FileManager.default
        var entries: [BatchRenameEntry] = [], identities: [String: BatchRenameIdentity] = [:]
        var existing: [String: [String]] = [:], sensitive: [String: Bool] = [:]
        for source in urls {
            guard source.isFileURL else { throw BatchRenameError.invalid("Batch rename currently supports local files and folders.") }
            let parent = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            let url = parent.appendingPathComponent(source.exactFileName)
            identities[url.path] = try BatchRenameIdentity(url)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
            let isDirectory = info.st_mode & S_IFMT == S_IFDIR
            let resources = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            var entry = BatchRenameEntry(
                url: url, isDirectory: isDirectory, created: resources.creationDate, modified: resources.contentModificationDate)
            if mediaMetadata, info.st_mode & S_IFMT == S_IFREG {
                let type = UTType(filenameExtension: url.pathExtension)
                if type?.conforms(to: .image) == true { readImageMetadata(url, into: &entry) }
                if type?.conforms(to: .audio) == true, let item = MDItemCreate(kCFAllocatorDefault, url.path as CFString) {
                    if let authors = MDItemCopyAttribute(item, "kMDItemAuthors" as CFString) as? [String], !authors.isEmpty {
                        entry.metadata["artist"] = authors.joined(separator: ", ")
                    }
                    for (token, key) in [("album", "kMDItemAlbum"), ("title", "kMDItemTitle")] {
                        if let value = MDItemCopyAttribute(item, key as CFString) as? String { entry.metadata[token] = value }
                    }
                }
            }
            entries.append(entry)
            if existing[parent.path] == nil {
                existing[parent.path] = try fm.contentsOfDirectory(atPath: parent.path)
                sensitive[parent.path] =
                    (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
            }
        }
        return BatchRenameSnapshot(entries: entries, existing: existing, caseSensitive: sensitive, identities: identities)
    }

    public static func preview(_ snapshot: BatchRenameSnapshot, preset: BatchRenamePreset) -> BatchRenamePlan {
        BatchRename.plan(
            snapshot.entries, names: BatchRename.names(snapshot.entries, preset: preset), existing: snapshot.existing,
            caseSensitive: snapshot.caseSensitive)
    }

    /// Latest-only preview jobs can stop between names and collision-planning rows.
    public static func preview(_ snapshot: BatchRenameSnapshot, preset: BatchRenamePreset, cancellation: DiskCancellation) throws -> BatchRenamePlan {
        var names: [Result<String, Error>] = []
        names.reserveCapacity(snapshot.entries.count)
        for (index, entry) in snapshot.entries.enumerated() {
            try cancellation.check()
            names.append(Result { try BatchRename.name(entry, index: index, preset: preset) })
        }
        return try BatchRename.plan(
            snapshot.entries, names: names, existing: snapshot.existing, caseSensitive: snapshot.caseSensitive, checkCancellation: cancellation.check)
    }

    public static func execute(_ plan: BatchRenamePlan, snapshot: BatchRenameSnapshot) throws -> BatchRenameResult {
        try execute(plan, snapshot: snapshot, move: moveExclusively)
    }

    /// Revalidates names and source identity immediately before moving. RENAME_EXCL closes target-creation races.
    static func execute(_ plan: BatchRenamePlan, snapshot: BatchRenameSnapshot, move: (URL, URL) throws -> Void) throws -> BatchRenameResult {
        guard plan.canApply, plan.rows.map(\.source) == snapshot.entries.map(\.url) else {
            throw BatchRenameError.invalid("Resolve every preview error before renaming.")
        }
        let current = try self.snapshot(snapshot.entries.map(\.url), mediaMetadata: false)
        guard current.identities == snapshot.identities else {
            throw BatchRenameError.invalid("A source item changed since the preview. Refresh the preview and try again.")
        }
        let checked = BatchRename.plan(
            current.entries, names: plan.rows.map { .success($0.proposedName) }, existing: current.existing, caseSensitive: current.caseSensitive)
        guard checked.canApply else { throw BatchRenameError.invalid(checked.rows.compactMap(\.problem).joined(separator: "\n")) }
        // Follow each original through its temporary name. Rollback must not move an
        // unrelated replacement into the original path, even if that path is empty.
        var identities = snapshot.identities
        var completed: [(step: RenameMove, identity: BatchRenameIdentity)] = []
        do {
            for step in checked.steps {
                guard let expected = identities.removeValue(forKey: step.from.path), try BatchRenameIdentity(step.from) == expected else {
                    throw BatchRenameError.invalid("A source item changed during the batch: \(step.from.path)")
                }
                try move(step.from, step.to)
                completed.append((step, expected))
                identities[step.to.path] = expected
            }
        } catch {
            var recovery: [String] = []
            for (step, expected) in completed.reversed() {
                do {
                    guard try BatchRenameIdentity(step.to) == expected else {
                        throw BatchRenameError.invalid("The item at this path was replaced.")
                    }
                    try moveExclusively(step.to, step.from)
                } catch {
                    recovery.append("\(step.to.path) → \(step.from.path): \(error.localizedDescription)")
                }
            }
            if !recovery.isEmpty {
                throw BatchRenameError.invalid(
                    "The batch stopped and some items could not be restored. No existing item was overwritten. Recovery paths:\n"
                        + recovery.joined(separator: "\n"))
            }
            throw error
        }
        return BatchRenameResult(urls: checked.rows.map(\.target), undo: completed.isEmpty ? nil : .batchRenamed(checked.steps))
    }

    private static func moveExclusively(_ from: URL, _ to: URL) throws {
        let result = from.withUnsafeFileSystemRepresentation { source in
            to.withUnsafeFileSystemRepresentation { target in renameatx_np(AT_FDCWD, source!, AT_FDCWD, target!, UInt32(RENAME_EXCL)) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func readImageMetadata(_ url: URL, into entry: inout BatchRenameEntry) {
        guard let image = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any]
        else { return }
        if let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber { entry.metadata["width"] = width.stringValue }
        if let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber { entry.metadata["height"] = height.stringValue }
        if let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any], let date = exif["DateTimeOriginal"] as? String {
            let offset = exif["OffsetTimeOriginal"] as? String
            entry.exifDate = FileFormat.posixDate(date + (offset ?? ""), format: offset == nil ? "yyyy:MM:dd HH:mm:ss" : "yyyy:MM:dd HH:mm:ssXXXXX")
        }
    }
}

extension FileOperationsController {
    /// Records a batch that BatchRenameService.execute applied (off the main thread) as one undo item, and announces all
    /// touched folders through the normal file-operation path. On the main thread.
    @discardableResult
    public func finishBatchRename(_ result: BatchRenameResult, snapshot: BatchRenameSnapshot) -> [URL] {
        if let record = result.undo { pushUndo(record) }
        Self.notifyChanged(snapshot.entries.map(\.url) + result.urls)
        return result.urls
    }
}

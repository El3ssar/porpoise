import Darwin
import Foundation
import PorpoiseCore

public struct DiskProgress: Sendable {
    public var files: Int
    public var bytes: Int64
    public var path: String
    public init(files: Int = 0, bytes: Int64 = 0, path: String = "") { self.files = files; self.bytes = bytes; self.path = path }
}

/// Physical inventory, parallel by top-level subtree. Bulk metadata avoids one stat per ordinary entry.
public enum PhysicalTreeScanner {
    public static func entry(_ url: URL) throws -> DiskEntry {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR || kind == S_IFLNK else { throw CocoaError(.fileReadUnsupportedScheme) }
        return DiskEntry(
            url: url, identity: DiskIdentity(device: st.st_dev, inode: UInt64(st.st_ino)), directory: kind == S_IFDIR,
            symlink: kind == S_IFLNK, size: Int64(st.st_size), allocated: Int64(st.st_blocks) * 512,
            modified: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9))
    }
    public static func scan(
        _ urls: [URL], crossVolumes: Bool = false, maxDepth: Int = .max,
        cancellation: DiskCancellation = DiskCancellation(), parallelism: Int = 4, retainEntries: Bool = true,
        onEntry: @escaping (DiskEntry) -> Void = { _ in }, progress: ((DiskProgress) -> Void)? = nil
    ) -> DiskScan {
        let lock = NSLock()
        var entryCount = 0
        var result = DiskScan(), seen: Set<DiskIdentity> = [], last = Date.distantPast, bytes: Int64 = 0
        let roots = Array(Set(urls.filter(\.isFileURL).map { URL(fileURLWithPath: FilePath.entry($0.path)) })).sorted { $0.path < $1.path }
        func error(_ path: String, _ message: String) { lock.withLock { result.errors.append("\(path): \(message)") } }
        func add(_ entry: DiskEntry) {
            // Aggregate consumers already track their own counters and throttled updates.
            if !retainEntries && progress == nil { onEntry(entry); return }
            let update: DiskProgress? = lock.withLock {
                if retainEntries { result.entries.append(entry) }
                entryCount += 1
                if !entry.directory && !entry.symlink { bytes += entry.size }
                if Date().timeIntervalSince(last) < 0.1 { return nil }
                last = Date(); return DiskProgress(files: entryCount, bytes: bytes, path: entry.url.path)
            }
            onEntry(entry)
            if let update { progress?(update) }
        }
        func walk(_ item: DiskEntry, device: Int32, depth: Int) {
            if retainEntries {
                // Inventory consumers retain traversal order; aggregate-only measurements can stream
                // files first without retaining the whole directory's metadata.
                if cancellation.isCancelled || (!crossVolumes && item.identity.device != device) { return }
                add(item)
                guard item.directory, depth < maxDepth, lock.withLock({ seen.insert(item.identity).inserted }) else { return }
                do {
                    for child in try children(item.url, cancellation: cancellation) {
                        if cancellation.isCancelled { return }
                        walk(child, device: device, depth: depth + 1)
                    }
                } catch let err { error(item.url.path, err.localizedDescription) }
                return
            }
            // Close each directory before visiting its subfolders: streaming must not hold one open
            // descriptor per depth, or a deep tree would exhaust the process's descriptor limit.
            var pending = [(item, depth)]
            while let (item, depth) = pending.popLast() {
                if cancellation.isCancelled { return }
                if !crossVolumes && item.identity.device != device { continue }
                add(item)
                guard item.directory, depth < maxDepth, lock.withLock({ seen.insert(item.identity).inserted }) else { continue }
                do {
                    var subfolders: [DiskEntry] = []
                    try visitChildren(item.url, cancellation: cancellation) { child in
                        if cancellation.isCancelled || (!crossVolumes && child.identity.device != device) { return }
                        if child.directory {
                            subfolders.append(child)
                        } else {
                            add(child)
                        }
                    }
                    pending.append(contentsOf: subfolders.reversed().map { ($0, depth + 1) })
                } catch let err { error(item.url.path, err.localizedDescription) }
            }
        }
        // Drop roots already traversed by a selected ancestor on the same device.
        let entries = roots.compactMap { url -> DiskEntry? in
            do { return try entry(url) } catch let err { error(url.path, err.localizedDescription); return nil }
        }
        // The same folder named twice (another case, a firmlinked path): once, or its files would count as hard links.
        var identities = Set<DiskIdentity>()
        let distinct = entries.filter { identities.insert($0.identity).inserted }
        let unique = distinct.filter { child in
            !distinct.contains { ancestor in
                ancestor.directory && ancestor.url != child.url && (crossVolumes || ancestor.identity.device == child.identity.device)
                    && FilePath.contains(path: child.url.path, in: ancestor.url.path)
            }
        }
        for root in unique {
            if cancellation.isCancelled { break }
            if root.directory && maxDepth > 0 && (parallelism > 1 || retainEntries) {
                add(root)
                lock.withLock { _ = seen.insert(root.identity) }
                do {
                    let children = try children(root.url, cancellation: cancellation)
                    let partitions = min(max(1, parallelism), children.count)
                    // The calling thread reads a share itself: a scan finishes even when no other thread is free
                    // (waiting on a queue for helpers that never came hung CI's 3-core runner).
                    DispatchQueue.concurrentPerform(iterations: partitions) { partition in
                        for i in stride(from: partition, to: children.count, by: partitions) {
                            if cancellation.isCancelled { return }
                            walk(children[i], device: root.identity.device, depth: 1)
                        }
                    }
                } catch let err { error(root.url.path, err.localizedDescription) }
            } else {
                walk(root, device: root.identity.device, depth: 0)
            }
        }
        result.cancelled = cancellation.isCancelled
        progress?(DiskProgress(files: entryCount, bytes: bytes, path: ""))
        return result
    }

    static func children(_ folder: URL, cancellation: DiskCancellation, strict: Bool = false) throws -> [DiskEntry] {
        var items: [DiskEntry] = []
        try visitChildren(folder, cancellation: cancellation, strict: strict) { items.append($0) }
        return items
    }

    struct InventoryItem {
        let name: String
        let directory: URL?
        let bytes: Int64
    }

    /// Avoid building a URL and timestamp for each regular leaf. Keep the same strict
    /// parser and POSIX recovery path, including suppression of already delivered names.
    static func inventory(_ folder: URL, cancellation: DiskCancellation) throws -> [InventoryItem] {
        var items: [InventoryItem] = []
        try visitChildren(
            folder, cancellation: cancellation, strict: true,
            leaf: { name, bytes in
                items.append(InventoryItem(name: name, directory: nil, bytes: bytes))
            }
        ) { child in
            items.append(
                InventoryItem(name: child.url.exactFileName, directory: child.directory ? child.url : nil, bytes: child.symlink ? 0 : child.size))
        }
        return items
    }

    /// Deliver each bulk metadata batch before reading the next one. Only names are retained to
    /// suppress already delivered entries if a filesystem requires the POSIX fallback mid-scan.
    static func visitChildren(
        _ folder: URL, cancellation: DiskCancellation, strict: Bool = false, leaf: ((String, Int64) -> Void)? = nil, visit: (DiskEntry) -> Void
    ) throws {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FILEID)
        attrs.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var deliveredNames = Set<String>()
        func fallback() throws {
            try visitPOSIXChildren(folder, cancellation: cancellation, strict: strict) { entry in
                if !deliveredNames.contains(entry.url.exactFileName) { visit(entry) }
            }
        }
        while true {
            try cancellation.check()
            let count = buffer.withUnsafeMutableBytes { getattrlistbulk(fd, &attrs, $0.baseAddress!, $0.count, 0) }
            if count == 0 { return }
            if count < 0 { return try fallback() }
            var items: [(String, DiskEntry?, Int64)] = []
            do {
                try buffer.withUnsafeBytes { raw in
                    var offset = 0
                    for _ in 0..<count {
                        guard offset + 24 <= raw.count else { throw CocoaError(.fileReadCorruptFile) }
                        let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                        guard length >= 24, length <= raw.count - offset else { throw CocoaError(.fileReadCorruptFile) }
                        let entry = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + length)])
                        let returned = entry.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
                        var cursor = 24
                        func read<T>(_ type: T.Type) throws -> T {
                            guard cursor + MemoryLayout<T>.size <= entry.count else { throw CocoaError(.fileReadCorruptFile) }
                            defer { cursor += MemoryLayout<T>.size }
                            return entry.loadUnaligned(fromByteOffset: cursor, as: T.self)
                        }
                        guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { throw CocoaError(.fileReadCorruptFile) }
                        let referenceOffset = cursor
                        let ref = try read(attrreference_t.self)
                        let nameOffset = referenceOffset + Int(ref.attr_dataoffset), nameLength = Int(ref.attr_length)
                        guard nameOffset >= 0, nameLength > 0, nameOffset <= entry.count, nameLength <= entry.count - nameOffset else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let name = String(decoding: entry[nameOffset..<(nameOffset + nameLength - 1)], as: UTF8.self)
                        var device: Int32 = 0, kind: UInt32 = 0, modified = timespec(), inode: UInt64 = 0, allocated: Int64 = 0, size: Int64 = 0
                        if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 { device = try read(Int32.self) }
                        if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 { kind = try read(UInt32.self) }
                        if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 { modified = try read(timespec.self) }
                        if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 { inode = try read(UInt64.self) }
                        if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 { allocated = try read(Int64.self) }
                        if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 { size = try read(Int64.self) }
                        let missingLength = kind == 1 && returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) == 0
                        if leaf != nil, kind == 1, inode != 0, device != 0, !missingLength {
                            items.append((name, nil, max(0, size)))
                            offset += length
                            continue
                        }
                        let url = folder.appendingPathComponent(name, isDirectory: kind == 2)
                        if inode == 0 || device == 0 || kind == 0 || (strict && missingLength) {
                            if strict {
                                items.append((name, try self.entry(url), 0))
                            } else if let fallback = try? self.entry(url) {
                                items.append((name, fallback, 0))
                            }
                        } else if kind == 1 || kind == 2 || kind == 5 {
                            items.append(
                                (
                                    name,
                                    DiskEntry(
                                        url: url, identity: DiskIdentity(device: device, inode: inode), directory: kind == 2, symlink: kind == 5,
                                        size: max(0, size), allocated: max(0, allocated),
                                        modified: Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)), 0
                                ))
                        } else if strict {
                            throw CocoaError(.fileReadUnsupportedScheme)
                        }
                        offset += length
                    }
                }
            } catch { return try fallback() }
            for (index, item) in items.enumerated() {
                // The visitor checks cancellation before counting each entry. Check the owning
                // pause/cancel gate in small chunks too, without taking its lock for every name.
                if index.isMultiple(of: 64) { try cancellation.check() }
                deliveredNames.insert(item.0)
                if let entry = item.1 { visit(entry) } else { leaf?(item.0, item.2) }
            }
        }
    }
    private static func visitPOSIXChildren(
        _ folder: URL, cancellation: DiskCancellation, strict: Bool, visit: (DiskEntry) -> Void
    ) throws {
        guard let dir = opendir(folder.path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let ent = readdir(dir) else {
                if strict && errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
            try cancellation.check()
            let name = withUnsafePointer(to: &ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let url = folder.appendingPathComponent(name)
            do { visit(try entry(url)) } catch let err {
                if strict || (err as? CocoaError)?.code != .fileReadUnsupportedScheme { throw err }
            }
        }
    }
}

import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

enum ContentSearch {
    // Include the inode so repeated names and sizes across a broad tree
    // don't push indexed hits into the direct read budget. Only a full stamp
    // (including device, inode and change time) can establish identity.
    // Two UInt32 arrays cost 8 bytes per body, independent of path length.
    struct Buckets {
        private var heads: [UInt32]
        private var next: [UInt32]

        init?(_ table: NameIndex, cancelled: () -> Bool) {
            guard !table.bodies.isEmpty else { return nil }
            heads = Array(repeating: .max, count: table.bodies.count)
            next = []
            next.reserveCapacity(heads.count)
            for (offset, record) in table.bodies.enumerated() {
                if offset.isMultiple(of: 256), cancelled() { return nil }
                let bucket = self.bucket(table.name(record.id), record.stamp.inode)
                next.append(heads[bucket])
                heads[bucket] = UInt32(offset)
            }
        }

        private func bucket(_ name: String, _ inode: UInt64) -> Int {
            Int(UInt(bitPattern: name.hashValue ^ inode.hashValue) % UInt(heads.count))
        }

        func record(in table: NameIndex, name: String, info: stat) -> Int? {
            var offset = heads[bucket(name, info.st_ino)]
            let version = ContentVersion(info)
            // Bound work even for pathological hash collisions.
            // An inconclusive lookup falls back to reading the file.
            for _ in 0..<256 {
                if offset == .max { break }
                let record = table.bodies[Int(offset)]
                if record.stamp == version && table.name(record.id) == name { return record.id }
                offset = next[Int(offset)]
            }
            return nil
        }
    }

    struct Coverage {
        let path, scope: String
        let table: NameIndex
        let hits: Set<UInt32>?
        let buckets: Buckets?
    }

    struct Plan {
        let configuration: IndexConfiguration
        let storage: String
        let placeholders: Set<String>
        var pending = false
        var unavailable = [String]()
        var tables = [String: Coverage]()

        // Resolve once per directory, independent of the number of roots
        // and patches. Even an empty patch shadows its base.
        func coverage(_ path: String) -> Coverage? {
            guard !tables.isEmpty else { return nil }
            var parent = path
            while !parent.isEmpty {
                if let entry = tables[parent] { return entry }
                if parent == "/" { break }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return nil
        }

        func candidate(_ path: String, name: String, info: stat, parent: Coverage?) -> Bool? {
            guard !tables.isEmpty, info.st_ctimespec.tv_nsec != 0,
                let entry = tables[path] ?? parent, configuration.indexesContent(path),
                let id = entry.buckets?.record(in: entry.table, name: name, info: info)
            else { return nil }
            return entry.hits?.contains(UInt32(id)) ?? true
        }

        // Materialize paths only for callers inspecting the posting list.
        var candidates: Set<String> {
            var result = Set<String>()
            for entry in tables.values {
                for record in entry.table.bodies where entry.hits?.contains(UInt32(record.id)) != false {
                    let path = entry.table.path(record.id)
                    if FilePath.contains(path: path, in: entry.scope), configuration.indexesContent(path),
                        coverage(path)?.path == entry.path
                    {
                        result.insert(path)
                    }
                }
            }
            return result
        }
    }

    // Only use a mandatory prefix of a simple concatenation. Alternation,
    // escapes and inline options fall back to verifying all indexed bodies.
    static func requiredLiteral(_ pattern: String) -> String {
        guard pattern.utf8.allSatisfy({ $0 < 128 }),
            !pattern.contains(where: { "|()\\".contains($0) })
        else { return "" }
        var prefix = pattern.prefix { $0.isLetter || $0.isNumber || $0 == " " }
        if let next = pattern.dropFirst(prefix.count).first, "*?{".contains(next) {
            prefix = prefix.dropLast()
        }
        return String(prefix)
    }

    struct Filter {
        let root: String
        let boundaries: Set<String>
        let exclusions: [String]
        let placeholders: Set<String>

        private let excludeSystem: Bool
        private let generated: GeneratedPathExclusions?

        init(root: String, plan: Plan, everywhere: Bool) {
            self.root = root
            let config = plan.configuration
            // The chosen scope overrides ancestor exclusions, just as in Filename.
            // Everywhere starts at home. Prune before opening system directories
            // and before accepting any events, including loss notifications.
            excludeSystem = everywhere && config.excludeSystemFolders
            generated =
                everywhere
                ? GeneratedPathExclusions(
                    gitObjects: config.excludeGitObjects,
                    nodeModules: config.excludeNodeModules, buildOutput: config.excludeBuildOutput) : nil
            let user = config.exclusions.map(ContentScanner.physicalPath).filter {
                $0 != root && FilePath.contains(path: $0, in: root)
            }
            let mounts =
                config.policy?.volumes.map(\.path).filter {
                    $0 != root && FilePath.contains(path: $0, in: root)
                } ?? []
            boundaries = Set(mounts + plan.unavailable)
            // Disjoint storage and unavailable roots cannot exclude any child.
            exclusions = ([plan.storage] + user + Array(boundaries)).filter {
                FilePath.contains(path: $0, in: root) || FilePath.contains(path: root, in: $0)
            }
            placeholders = plan.placeholders
        }

        // FSEvents cannot re-include descendants of an excluded directory.
        // Keep noisy Library traffic off the home stream altogether.
        func watch(_ callback: @escaping ([String], UInt64, Bool) -> Void) -> [IndexEvents] {
            let library = root + "/Library"
            let quiet = excludeSystem ? [library, root + "/.Trash"] : []
            var streams = [
                IndexEvents(
                    roots: [root], since: 0, excluding: quiet + exclusions,
                    bodySearch: true, callback: callback)
            ]
            if excludeSystem, !excluded(library), !placeholders.contains(library) {
                let clouds = IndexConfiguration.libraryKept.map { library + "/" + $0 }.filter { path in
                    var info = stat()
                    return !excluded(path) && !placeholders.contains(path)
                        && fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
                        && info.st_mode & S_IFMT == S_IFDIR && info.st_flags & LocalIndexPolicy.dataless == 0
                }
                if !clouds.isEmpty {
                    streams.append(
                        IndexEvents(
                            roots: clouds, since: 0, excluding: exclusions,
                            bodySearch: true, callback: callback))
                }
            }
            return streams
        }

        var needsEntryPath: Bool { generated != nil || !exclusions.isEmpty || !placeholders.isEmpty }

        func excluded(_ path: String) -> Bool {
            if excludeSystem && IndexConfiguration.inSystemFolder(path, home: root, roots: []) { return true }
            return exclusions.contains { FilePath.contains(path: path, in: $0) } || generated?.matches(path) == true
        }

        func directoryInfo() -> stat? {
            var info = stat()
            guard !excluded(root), !placeholders.contains(root),
                fstatat(AT_FDCWD, root, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                info.st_mode & S_IFMT == S_IFDIR, info.st_flags & LocalIndexPolicy.dataless == 0
            else { return nil }
            return info
        }

        func acceptsEvent(_ path: String) -> Bool {
            guard FilePath.contains(path: path, in: root), !excluded(path),
                !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            else { return false }
            var parent = root
            for part in path.dropFirst(root.count).split(separator: "/") {
                let name = String(part)
                parent = (parent == "/" ? "" : parent) + "/" + name
                var info = stat()
                // Deletions and replacements must retire any prior hit.
                if fstatat(AT_FDCWD, parent, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 { return true }
                if parent == path { return true }
                guard info.st_mode & S_IFMT == S_IFDIR, !placeholders.contains(parent),
                    info.st_flags & LocalIndexPolicy.dataless == 0, !name.hasSuffix(".icloud"),
                    !Array(name.utf8).withUnsafeBufferPointer({ IndexCrawler.Walk.isPackage($0, path: parent) })
                else { return false }
            }
            return true
        }
    }

    // Coalesce nested events in time proportional to path depth, even when
    // thousands of files change in a single delivery.
    static func hasChangedParent(_ path: String, changes: Set<String>) -> Bool {
        var parent = path
        while parent != "/", !parent.isEmpty {
            parent = (parent as NSString).deletingLastPathComponent
            if changes.contains(parent) { return true }
        }
        return false
    }

    static let everywhereEntryLimit = 16_384

    // Only direct reads spend this allowance. Verify every posting hit
    // against current bytes, subject to cancellation and the result limit.
    struct ReadBudget {
        var files = 4096
        var bytes: Int64 = 128 * 1024 * 1024
        var documents = 32

        var exhausted: Bool { files == 0 || bytes == 0 }

        mutating func admit(name: String, size: Int64) -> Bool {
            guard !exhausted, size >= 0, size <= bytes else { return false }
            if DocumentText.extensions.contains((name as NSString).pathExtension.lowercased()) {
                guard documents > 0 else { return false }
                documents -= 1
            }
            files -= 1
            bytes -= size
            return true
        }
    }

    struct Batch {
        var budgetLimited = false
        var items = [FileItem]()
        var snippets = [URL: String]()
        var failures = [String: String]()
        var skipped: [String: Int] { failures.values.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
        var versions = [URL: ContentVersion]()
        var indexed = false
        var direct = false
        // The extra verified match is evidence that more rows exist.
        var overflow: (path: String, version: ContentVersion)?
        var truncated: Bool { overflow != nil }
        var watchedPaths = Set<String>()

        mutating func trackTruncation(root: String) {
            guard let overflow else { return }
            func track(_ path: String) {
                var current = path
                while watchedPaths.insert(current).inserted, current != root, current != "/" {
                    current = (current as NSString).deletingLastPathComponent
                }
            }
            track(overflow.path)
            for url in versions.keys { track(ContentScanner.physicalPath(url.path)) }
        }

        // A broad query can stay truncated for its entire lifetime. Verify
        // edited matches in place and use the spare match to fill a vacancy.
        func changedHits(changes: Set<String>, cancelled: () -> Bool) -> Set<String> {
            guard let overflow else { return [] }
            func stale(_ path: String, _ stamp: ContentVersion) -> Bool {
                (changes.contains(path) || ContentSearch.hasChangedParent(path, changes: changes)) && !stamp.isCurrent(path)
            }
            var paths = Set<String>()
            for (url, stamp) in versions {
                if cancelled() { return [] }
                let path = ContentScanner.physicalPath(url.path)
                if stale(path, stamp) { paths.insert(path) }
            }
            if !paths.isEmpty || stale(overflow.path, overflow.version) { paths.insert(overflow.path) }
            return paths
        }

        var visited = 0
        var checked = 0
    }

    static func error(_ query: String, pattern: Bool) -> String? {
        if query.isEmpty || query.utf8.contains(0) || query.utf8.count > (pattern ? 512 : 4096) {
            return "Enter a nonempty query up to \(pattern ? 512 : 4096) UTF-8 bytes."
        }
        if pattern
            && (query.utf8.contains(10) || query.utf8.contains(13) || (try? NSRegularExpression(pattern: query, options: .caseInsensitive)) == nil)
        {
            return "Invalid pattern. Check brackets and escapes, or turn off Pattern to search literally."
        }
        return nil
    }

    static func run(
        scope: URL, plan: Plan, everywhere: Bool, query: String, pattern: Bool, limit: Int,
        entryLimit: Int = everywhereEntryLimit, previous: Batch? = nil, changes: Set<String> = [],
        cancelled: () -> Bool, publish: (Batch, Bool) -> Void
    ) {
        guard !plan.pending else { return }
        let root = ContentScanner.physicalPath(scope.path)
        let filter = Filter(root: root, plan: plan, everywhere: everywhere)
        var batch = previous ?? Batch()
        batch.visited = 0
        if previous != nil {
            batch.overflow = nil
            batch.watchedPaths = []
            func affected(_ path: String) -> Bool {
                changes.contains(path) || hasChangedParent(path, changes: changes)
            }
            batch.items.removeAll { affected(ContentScanner.physicalPath($0.url.path)) }
            batch.failures = batch.failures.filter { !affected($0.key) }
        }
        guard scope.isFileURL, let original = filter.directoryInfo() else {
            if !cancelled() {
                batch = Batch()
                batch.failures[root] = "Excluded or unavailable folder"
                publish(batch, true)
            }
            return
        }
        let expression = pattern ? (try? NSRegularExpression(pattern: query, options: .caseInsensitive)) : nil
        func context(_ line: String) -> String {
            // Keep the hit near the start of the visible column. Never run
            // user patterns on the drawing thread.
            if let expression {
                var range: NSRange?
                let deadline = ContinuousClock.now + .milliseconds(10)
                expression.enumerateMatches(
                    in: line, options: .reportProgress,
                    range: NSRange(location: 0, length: line.utf16.count)
                ) { result, _, stop in
                    if let result { range = result.range }
                    if range != nil || cancelled() || ContinuousClock.now > deadline { stop.pointee = true }
                }
                if let range, range.length > 0 {
                    return FolderSearch.snippet(line, around: (line as NSString).substring(with: range))
                }
                return String(line.prefix(200))
            }
            return FolderSearch.snippet(line, around: query)
        }
        var lastBatch = batch.items.count
        var lastProgress = ContinuousClock.now
        let lock = NSLock()
        var publishing = false
        // One walker owns each publication. Other walkers can continue
        // accumulating while its snapshot is revalidated and delivered.
        // The final send follows the join of all workers.
        func send(_ done: Bool) {
            let snapshot: Batch? = lock.withLock {
                guard !publishing,
                    done || (lastBatch == 0 && !batch.items.isEmpty)
                        || batch.items.count >= max(64, lastBatch * 2)
                        || lastProgress.duration(to: .now) > .milliseconds(200)
                else { return nil }
                publishing = true
                return batch
            }
            guard var outgoing = snapshot else { return }
            defer { lock.withLock { publishing = false } }
            guard !cancelled() else { return }
            var current = stat()
            guard fstatat(AT_FDCWD, root, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                original.st_dev == current.st_dev, original.st_ino == current.st_ino
            else {
                if done { publish(Batch(), true) }
                return
            }
            // Earlier hits may have changed while a large document was
            // being extracted. Revalidate on the worker before delivery.
            let versions = outgoing.versions
            outgoing.items.removeAll { item in
                cancelled() || versions[item.url]?.isCurrent(ContentScanner.physicalPath(item.url.path)) != true
            }
            guard !cancelled() else { return }
            if outgoing.items.count != outgoing.snippets.count {
                let live = Set(outgoing.items.map(\.url))
                outgoing.versions = versions.filter { live.contains($0.key) }
                outgoing.snippets = outgoing.snippets.filter { live.contains($0.key) }
                if !done {
                    // Free stale slots without dropping concurrent additions.
                    let removed = Set(versions.keys).subtracting(live)
                    lock.withLock {
                        batch.items.removeAll { removed.contains($0.url) }
                        for url in removed {
                            batch.versions[url] = nil
                            batch.snippets[url] = nil
                        }
                    }
                }
            }
            if done { outgoing.trackTruncation(root: root) }
            publish(outgoing, done)
            lock.withLock {
                lastBatch = outgoing.items.count
                lastProgress = .now
            }
        }
        let small = ContentScanner.SmallText(query: query, pattern: pattern)
        func accept(_ result: ContentScanResult, path: String) {
            if let reason = result.skipReason { fail(path, reason) }
            guard let line = result.snippet, !cancelled() else { return }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard let item = FileItem.load(url), !item.isSymlink, !item.isDirectory else {
                fail(path, "File changed or unreadable")
                return
            }
            let snippet = context(line)
            lock.withLock {
                guard !batch.truncated else { return }
                guard batch.items.count < limit else {
                    if let version = result.version { batch.overflow = (path, version) }
                    return
                }
                batch.versions[item.url] = result.version
                batch.items.append(item)
                batch.snippets[item.url] = snippet
            }
            send(false)
        }

        var directBudget = ReadBudget()
        // A ready table can cover a selection nested below an unindexed
        // home. Keep its ancestors traversable even after the direct pass
        // runs out of work allowance. Use the normal walk so exclusions,
        // mount boundaries, packages and placeholders still apply.
        var indexedPaths = Set<String>()
        if everywhere && !plan.tables.isEmpty {
            for folder in plan.configuration.contentRoots where FilePath.contains(path: folder, in: root) {
                guard plan.coverage(folder) != nil else { continue }
                var path = folder
                while indexedPaths.insert(path).inserted, path != root, path != "/" {
                    path = (path as NSString).deletingLastPathComponent
                }
            }
        }
        let hasCoverage = everywhere && (!indexedPaths.isEmpty || (plan.coverage(root) != nil && plan.configuration.indexesContent(root)))
        var directEntries = 0
        var directExhausted = false
        func reserveEntry(covered: Bool) -> Bool {
            lock.withLock {
                guard !batch.truncated else { return false }
                if !covered {
                    guard !directExhausted, directEntries < entryLimit else {
                        directExhausted = true
                        batch.budgetLimited = true
                        return false
                    }
                    directEntries += 1
                }
                batch.visited += 1
                return true
            }
        }
        var pending = [String]()
        func fail(_ path: String, _ reason: String) {
            lock.withLock { batch.failures[path] = reason }
        }
        func visit(
            _ path: String, name: String, info: stat, directory: Int32 = -1,
            buffer: UnsafeMutableRawBufferPointer? = nil, parent: Coverage? = nil
        ) {
            if info.st_dev != original.st_dev {
                fail(path, "Other volume")
            } else if info.st_mode & S_IFMT == S_IFLNK {
                fail(path, "Symbolic link")
            } else if info.st_flags & LocalIndexPolicy.dataless != 0 || plan.placeholders.contains(path) || name.hasSuffix(".icloud") {
                fail(path, "Cloud placeholder")
            } else if info.st_mode & S_IFMT == S_IFDIR {
                if Array(name.utf8).withUnsafeBufferPointer({ IndexCrawler.Walk.isPackage($0, path: path) }) {
                    fail(path, "Package")
                } else {
                    lock.withLock { pending.append(path) }
                }
            } else if info.st_mode & S_IFMT == S_IFREG {
                // A negative posting is usable only for exactly the bytes indexed.
                // Whole-second change times may conceal an in-place rewrite.
                let candidate = plan.candidate(path, name: name, info: info, parent: parent)
                let indexed = candidate != nil
                let read = candidate ?? true
                let shouldRead = lock.withLock {
                    guard !batch.truncated else { return false }
                    if indexed { batch.indexed = true } else { batch.direct = true }
                    guard read else { return false }
                    if everywhere && !indexed {
                        let admitted = directBudget.admit(name: name, size: info.st_size)
                        if directBudget.exhausted { directExhausted = true }
                        if directBudget.exhausted || !admitted { batch.budgetLimited = true }
                        guard admitted else { return false }
                    }
                    batch.checked += 1
                    return true
                }
                guard shouldRead else { return }
                autoreleasepool {
                    let result: ContentScanResult
                    if let buffer, info.st_size >= 0, info.st_size <= buffer.count,
                        !DocumentText.extensions.contains((name as NSString).pathExtension.lowercased())
                    {
                        result = small.scan(
                            directory: directory, name: name, path: path, info: info,
                            buffer: buffer, cancelled: cancelled)
                    } else {
                        let url = URL(fileURLWithPath: path, isDirectory: false)
                        result = ContentScanner.scan(url, query: query, regex: pattern, cancelled: cancelled)
                    }
                    accept(result, path: path)
                }
            } else {
                fail(path, "Special file")
            }
        }
        if previous == nil {
            pending.append(root)
        } else {
            var edits = Array(changes)
            // Preserve the visible selection when an edit still matches.
            if let spare = previous?.overflow?.path, let position = edits.firstIndex(of: spare) {
                edits.swapAt(position, edits.count - 1)
            }
            for path in edits {
                if cancelled() || batch.truncated || (directExhausted && !hasCoverage) { break }
                if everywhere {
                    let covered = indexedPaths.contains(path) || (plan.coverage(path) != nil && plan.configuration.indexesContent(path))
                    if !reserveEntry(covered: covered) { continue }
                }
                // A parent rename and its child events often share one delivery.
                guard !hasChangedParent(path, changes: changes) else { continue }
                var info = stat()
                guard filter.acceptsEvent(path),
                    fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
                else { continue }
                visit(path, name: (path as NSString).lastPathComponent, info: info, parent: plan.coverage(path))
            }
        }
        func walk(_ folder: String, buffer: UnsafeMutableRawBufferPointer?) {
            let parent = plan.coverage(folder)
            let covered = everywhere && parent != nil && plan.configuration.indexesContent(folder)
            let routing = !covered && indexedPaths.contains(folder)
            if everywhere && !covered && !routing && lock.withLock({ directExhausted }) { return }
            let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            var directory = stat()
            guard fd >= 0, fstat(fd, &directory) == 0, directory.st_dev == original.st_dev,
                directory.st_flags & LocalIndexPolicy.dataless == 0, let stream = fdopendir(fd)
            else {
                if fd >= 0 { close(fd) }
                fail(folder, "Unreadable folder")
                return
            }
            defer { closedir(stream) }
            let prefix = folder == "/" ? folder : folder + "/"
            // Direct reads need no path-based stamp for comparison with postings.
            // Use d_type only as a hint and validate the opened descriptor before
            // reading. Fall back to the full visit for errors and other file types.
            var directChecks = 0
            func flushChecks() {
                guard directChecks > 0 else { return }
                lock.withLock {
                    batch.direct = true
                    batch.checked += directChecks
                }
                directChecks = 0
            }
            defer { flushChecks() }
            // In unrestricted directories ASCII misses need only the dirent
            // name. Otherwise validate the path and exclusions before opening.
            let needsPath = filter.needsEntryPath
            var textSuffix: String?
            func readDirect(
                _ bytes: UnsafeBufferPointer<UInt8>, inode: ino_t,
                buffer: UnsafeMutableRawBufferPointer
            ) -> Bool {
                guard let base = bytes.baseAddress, !bytes.isEmpty else { return false }
                let ascii = bytes.allSatisfy { $0 > 0 && $0 < 128 }
                var fullPath: String?
                if needsPath || !ascii {
                    guard let name = String(validating: bytes, as: UTF8.self) else { return false }
                    let path = prefix + name
                    guard !filter.excluded(path), !plan.placeholders.contains(path) else { return false }
                    fullPath = path
                    if !ascii {
                        guard !name.hasSuffix(".icloud"),
                            !DocumentText.extensions.contains((name as NSString).pathExtension.lowercased())
                        else { return false }
                    }
                }
                // Cache only the classification of an ordinary ASCII extension.
                // Ambiguous suffixes go through the normal NSString routing.
                if ascii, let dot = bytes.lastIndex(of: 46) {
                    let suffix = bytes[(dot + 1)...]
                    guard dot > 0, !suffix.isEmpty, suffix.count <= 15,
                        suffix.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) })
                    else { return false }
                    let ext = String(decoding: suffix, as: UTF8.self)
                    if textSuffix != ext {
                        guard ext != "icloud", !DocumentText.extensions.contains(ext.lowercased()) else { return false }
                        textSuffix = ext
                    }
                }
                let name = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
                let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
                guard file >= 0 else { return false }
                defer { close(file) }
                var info = stat()
                guard fstat(file, &info) == 0, info.st_ino == inode, info.st_dev == original.st_dev,
                    info.st_mode & S_IFMT == S_IFREG, info.st_flags & LocalIndexPolicy.dataless == 0,
                    info.st_size >= 0, info.st_size <= buffer.count
                else { return false }
                directChecks += 1
                func path() -> String { fullPath ?? (prefix + String(decoding: bytes, as: UTF8.self)) }
                let result = small.scan(
                    fd: file, path: path(), info: info, buffer: buffer,
                    direct: true, cancelled: cancelled)
                if result.snippet != nil || result.skipReason != nil {
                    flushChecks()
                    autoreleasepool { accept(result, path: path()) }
                }
                return true
            }
            var progressCheck = ContinuousClock.now
            var entries = 0
            while !cancelled() {
                if entries.isMultiple(of: 32) {
                    flushChecks()
                    if lock.withLock({ batch.truncated }) { break }
                    if progressCheck.duration(to: .now) > .milliseconds(200) {
                        send(false)
                        progressCheck = .now
                    }
                }
                entries += 1
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { fail(folder, "Incomplete folder listing") }
                    break
                }
                if everywhere && !routing && !reserveEntry(covered: covered) { break }
                let length = Int(entry.pointee.d_namlen)
                let inode = entry.pointee.d_ino
                if !everywhere, plan.tables.isEmpty, let buffer, entry.pointee.d_type == UInt8(DT_REG),
                    withUnsafePointer(
                        to: &entry.pointee.d_name,
                        { ptr in
                            let base = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
                            return readDirect(UnsafeBufferPointer(start: base, count: length), inode: inode, buffer: buffer)
                        })
                {
                    continue
                }
                guard let name = withUnsafeBytes(of: entry.pointee.d_name, { String(validating: $0.prefix(length), as: UTF8.self) }) else {
                    fail(folder, "Invalid filename")
                    continue
                }
                if name == "." || name == ".." { continue }
                let path = prefix + name
                if routing && !reserveEntry(covered: indexedPaths.contains(path)) { continue }
                if filter.excluded(path) {
                    if filter.boundaries.contains(path) { fail(path, "Other or unavailable volume") }
                    continue
                }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    fail(path, "Unreadable entry")
                    continue
                }
                visit(path, name: name, info: info, directory: fd, buffer: buffer, parent: parent)
            }
        }
        // Drain one level at a time. Small files reuse one scratch area
        // per worker with cloud materialization disabled for the whole loop.
        let width = everywhere ? 2 : min(12, max(1, ProcessInfo.processInfo.activeProcessorCount))
        while !pending.isEmpty && !batch.truncated && (!directExhausted || hasCoverage) && !cancelled() {
            let folders = pending
            pending = []
            var next = 0
            DispatchQueue.concurrentPerform(iterations: min(width, folders.count)) { _ in
                let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
                let scope = IOPOL_SCOPE_THREAD
                let previous = getiopolicy_np(policy, scope)
                let enabled = previous >= 0 && setiopolicy_np(policy, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
                defer {
                    if enabled { _ = setiopolicy_np(policy, scope, previous & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK) }
                }
                withUnsafeTemporaryAllocation(byteCount: 8192, alignment: 8) { buffer in
                    while !cancelled() {
                        let folder: String? = lock.withLock {
                            guard next < folders.count, !batch.truncated, !directExhausted || hasCoverage else { return nil }
                            defer { next += 1 }
                            return folders[next]
                        }
                        guard let folder else { break }
                        autoreleasepool { walk(folder, buffer: enabled ? buffer : nil) }
                    }
                }
            }
        }
        send(true)
    }
}

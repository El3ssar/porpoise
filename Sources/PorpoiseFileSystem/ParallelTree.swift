import Darwin
import Foundation
import PorpoiseCore

/// Pin both sides of each directory. A single worker pool serves all of the leaves,
/// including small sibling folders. The job still owns publication, journaling and undo.
enum ParallelTree {
    private static let flags = O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW

    private struct Generation: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            seconds = value.st_ctimespec.tv_sec
            nanos = value.st_ctimespec.tv_nsec
        }
    }

    private struct Leaf {
        let folder: Int
        let name: String
        let generation: Generation

        func matches(_ fd: Int32, _ stamp: Generation) -> Bool {
            var current = stat()
            return fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0
                && current.st_mode & S_IFMT == S_IFREG && Generation(current) == stamp
        }
    }

    private struct Receipt {
        let leaf: Leaf
        let output: Generation
    }

    /// Each folder has one writer during creation. Depth barriers ensure workers
    /// only read initialized parents. The coordinator tears down after all joins.
    private final class Folder: @unchecked Sendable {
        let parent: Folder?
        let input: Int32
        let source: Generation
        let depth: Int
        let sourceName: String
        let targetName: String
        var output: Int32 = -1
        var owned = stat()
        var childCount = 0

        init(parent: Folder?, fd: Int32, info: stat, name: String, target: String) {
            self.parent = parent
            input = fd
            source = Generation(info)
            depth = (parent?.depth ?? 0) + 1
            sourceName = name
            targetName = target
        }

        deinit {
            close(input)
            if output >= 0 { close(output) }
        }

        private var destinationParent: Int32 { parent?.output ?? AT_FDCWD }

        func create() throws {
            guard mkdirat(destinationParent, targetName, 0o700) == 0 else { throw systemError() }
            output = openat(destinationParent, targetName, flags)
            guard output >= 0 else { throw systemError() }
            guard fstat(output, &owned) == 0, owned.st_dev == source.device, owned.st_uid == geteuid() else { throw POSIXError(.ESTALE) }
        }

        func stillOwned() -> Bool {
            var now = stat()
            return output >= 0 && fstatat(destinationParent, targetName, &now, AT_SYMLINK_NOFOLLOW) == 0
                && now.st_dev == owned.st_dev && now.st_ino == owned.st_ino && now.st_mode & S_IFMT == S_IFDIR
        }

        func attached() -> Bool { stillOwned() && (parent?.attached() ?? true) }

        func removeIfEmpty() -> Bool {
            stillOwned() && unlinkat(destinationParent, targetName, AT_REMOVEDIR) == 0
        }

        func validateSource() throws {
            var info = stat()
            guard fstatat(parent?.input ?? AT_FDCWD, sourceName, &info, AT_SYMLINK_NOFOLLOW) == 0, Generation(info) == source
            else { throw POSIXError(.ESTALE) }
        }
    }

    /// One writer per lane, read by the coordinator only after concurrentPerform joins.
    private final class Lane: @unchecked Sendable {
        var receipts = [Receipt]()
        var failure: Error?
    }

    private static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func supported(_ info: stat) -> Bool {
        info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0
    }

    private static func scan(
        _ fd: Int32, control: JobControl, visit: (String, ino_t, UInt8) -> Bool
    ) throws -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { throw systemError() }
        guard let directory = fdopendir(copy) else {
            let error = systemError()
            close(copy)
            throw error
        }
        defer { closedir(directory) }
        var count = 0
        while true {
            if count.isMultiple(of: 64) { try control.checkpoint() }
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw systemError() }
                return true
            }
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length + 1) { String(validatingCString: $0) }
            }
            guard let name else { return false }
            if name == "." || name == ".." { continue }
            guard !name.hasPrefix("._"), visit(name, item.pointee.d_ino, item.pointee.d_type) else { return false }
            count += 1
        }
    }

    private static func clone(_ leaf: Leaf, in folder: Folder) throws -> Receipt {
        let file = openat(folder.input, leaf.name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else { throw systemError() }
        defer { close(file) }
        var before = stat(), after = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG, Generation(before) == leaf.generation,
            before.st_nlink == 1, supported(before)
        else { throw POSIXError(.ESTALE) }
        guard fclonefileat(file, folder.output, leaf.name, UInt32(CLONE_ACL)) == 0 else { throw systemError() }
        guard fstatat(folder.output, leaf.name, &after, AT_SYMLINK_NOFOLLOW) == 0, after.st_mode & S_IFMT == S_IFREG,
            after.st_size == before.st_size
        else { throw POSIXError(.ESTALE) }
        return Receipt(leaf: leaf, output: Generation(after))
    }

    /// Reject unsupported trees and stale inventories before the first write.
    static func copy(
        source: URL, destination: URL, expectedFiles: Int, expectedFolders: Int = 1, control: JobControl, workerLimit: Int? = nil,
        progress: (String, Int, Int64) -> Void, created: (stat) -> Void
    ) throws -> Bool {
        guard (64...100_000).contains(expectedFiles), (1...64).contains(expectedFolders),
            control.policy.exclusions.isEmpty, control.policy.bytesPerSecond == 0
        else { return false }
        try control.checkpoint()
        let available = workerLimit ?? CopyStorage.route(source: source, destination: destination).workers
        let workers = workerLimit == nil && available > 1 ? min(8, ProcessInfo.processInfo.activeProcessorCount) : min(available, 4)
        guard workers > 1 else { return false }
        let input = open(source.path, flags)
        guard input >= 0 else { return false }
        var info = stat(), volume = statfs(), parent = stat()
        guard fstat(input, &info) == 0, supported(info), info.st_mode & S_IWUSR != 0, fstatfs(input, &volume) == 0,
            volume.f_flags & UInt32(MNT_LOCAL) != 0,
            withUnsafeBytes(of: volume.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }),
            stat(destination.deletingLastPathComponent().path, &parent) == 0, info.st_dev == parent.st_dev
        else { close(input); return false }
        let root = Folder(parent: nil, fd: input, info: info, name: source.path, target: destination.path)
        var folders = [root]
        var files = [Leaf]()
        files.reserveCapacity(expectedFiles)
        var index = 0
        while index < folders.count {
            let folder = folders[index]
            let valid = try scan(folder.input, control: control) { name, inode, type in
                var current = stat()
                guard fstatat(folder.input, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                    current.st_dev == info.st_dev, current.st_ino == inode, supported(current)
                else { return false }
                if type == DT_REG, current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1, files.count < expectedFiles {
                    files.append(Leaf(folder: index, name: name, generation: Generation(current)))
                } else if type == DT_DIR, current.st_mode & S_IFMT == S_IFDIR, current.st_mode & S_IWUSR != 0,
                    folders.count < expectedFolders, folder.depth < 8
                {
                    let child = openat(folder.input, name, flags)
                    guard child >= 0 else { return false }
                    let sub = Folder(parent: folder, fd: child, info: current, name: name, target: name)
                    guard fstat(child, &current) == 0, Generation(current) == sub.source else { return false }
                    folders.append(sub)
                } else {
                    return false
                }
                folder.childCount += 1
                return true
            }
            if !valid { return false }
            index += 1
        }
        guard folders.count == expectedFolders, files.count == expectedFiles else { return false }
        return try execute(folders, files, workers: workers, control: control, progress: progress, created: created)
    }

    /// Join all siblings, including on failure, before using their results or rolling back.
    private static func parallel<Element: Sendable>(
        _ items: [Element], workers: Int, action: @Sendable (Element) throws -> Void
    ) throws {
        let width = min(workers, items.count)
        guard width > 1 else {
            for item in items { try action(item) }
            return
        }
        let lanes = (0..<width).map { _ in Lane() }
        DispatchQueue.concurrentPerform(iterations: width) { lane in
            do {
                for index in stride(from: lane, to: items.count, by: width) {
                    try action(items[index])
                }
            } catch { lanes[lane].failure = error }
        }
        if let failure = lanes.compactMap(\.failure).first { throw failure }
    }

    private static func restore(_ folder: Folder, control: JobControl) throws {
        try control.checkpoint()
        var count = 0, before = stat(), after = stat()
        guard folder.attached(), fstat(folder.output, &before) == 0,
            try scan(
                folder.output, control: control,
                visit: { _, _, _ in
                    count += 1; return count <= folder.childCount
                }),
            count == folder.childCount, fstat(folder.output, &after) == 0, Generation(before) == Generation(after)
        else { throw POSIXError(.ESTALE) }
        guard fcopyfile(folder.input, folder.output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw systemError() }
    }

    private static func execute(
        _ folders: [Folder], _ files: [Leaf], workers: Int, control: JobControl,
        progress: (String, Int, Int64) -> Void, created: (stat) -> Void
    ) throws -> Bool {
        let root = folders[0]
        var receipts = [Receipt]()
        receipts.reserveCapacity(files.count)
        do {
            // The scan is breadth first. Siblings can safely share a pinned parent.
            var levels = [[Folder]]()
            for folder in folders {
                if levels.count < folder.depth { levels.append([]) }
                levels[folder.depth - 1].append(folder)
            }
            for level in levels {
                try parallel(level, workers: workers) { folder in
                    try control.checkpoint()
                    try folder.validateSource()
                    try folder.create()
                }
            }
            var tuner = CopyStorage.Tuner(limit: workers, cloning: true)
            var cursor = 0
            while cursor < files.count {
                try control.checkpoint()
                // A progress observer or paused user may have moved part of staging.
                guard folders.allSatisfy({ $0.stillOwned() }) else { throw POSIXError(.ESTALE) }
                let start = cursor, width = tuner.width
                let end = min(files.count, start + width * 32)
                let lanes = (0..<width).map { _ in Lane() }
                let began = ProcessInfo.processInfo.systemUptime
                DispatchQueue.concurrentPerform(iterations: width) { lane in
                    do {
                        for i in stride(from: start + lane, to: end, by: width) {
                            try control.checkpoint()
                            let file = files[i]
                            lanes[lane].receipts.append(try clone(file, in: folders[file.folder]))
                        }
                    } catch { lanes[lane].failure = error }
                }
                let count = receipts.count
                for lane in lanes { receipts.append(contentsOf: lane.receipts) }
                try control.checkpoint()
                if let failure = lanes.compactMap(\.failure).first { throw failure }
                tuner.record(items: end - start, seconds: ProcessInfo.processInfo.systemUptime - began)
                progress(files[end - 1].name, end - start, receipts[count...].reduce(0) { $0 + $1.output.size })
                cursor = end
            }
            // Keep revalidation after the final progress callback. Batch checkpoints
            // so the workers spend their time in fstatat instead of contending on JobControl.
            let completed = receipts
            let batches = Array(stride(from: 0, to: completed.count, by: 32))
            try parallel(batches, workers: workers) { start in
                try control.checkpoint()
                for receipt in completed[start..<min(start + 32, completed.count)] {
                    let leaf = receipt.leaf, folder = folders[leaf.folder]
                    guard leaf.matches(folder.input, leaf.generation), leaf.matches(folder.output, receipt.output) else { throw POSIXError(.ESTALE) }
                }
            }
            // Restore timestamps and permissions from children upward. Verify counts as
            // well as leaf identities to reject an extra entry injected into staging.
            for level in levels.reversed() {
                try parallel(level, workers: workers) { try restore($0, control: control) }
            }
            for folder in folders {
                try folder.validateSource()
                guard folder.stillOwned() else { throw POSIXError(.ESTALE) }
            }
            var result = stat()
            guard fstat(root.output, &result) == 0 else { throw systemError() }
            created(result)
            return true
        } catch {
            if root.stillOwned() {
                for receipt in receipts {
                    let leaf = receipt.leaf
                    let folder = folders[leaf.folder]
                    if folder.attached(), leaf.matches(folder.output, receipt.output) { unlinkat(folder.output, leaf.name, 0) }
                }
                for folder in folders.dropFirst().reversed() where folder.attached() { _ = folder.removeIfEmpty() }
                if root.removeIfEmpty(), receipts.isEmpty, (error as? POSIXError)?.code == .ENOTSUP { return false }
            }
            throw error
        }
    }
}

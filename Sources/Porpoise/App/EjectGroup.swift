import AppKit
import DiskArbitration
import PorpoiseServices

/// A physical eject affects every partition on the media. Match registry
/// identities, never a shared path prefix, volume label or disk number.
struct EjectGroup {
    let target: URL
    let members: [DriveEntry]

    static func plan(_ targets: [URL], mounted: [DriveEntry]) -> [EjectGroup] {
        var seen = Set<String>()
        var drives = Set<UInt64>()
        var groups = [EjectGroup]()
        for target in targets where seen.insert(target.path).inserted {
            guard let disk = mounted.first(where: { $0.mountedAt?.path == target.path }),
                disk.canEject, let whole = disk.wholeAttachment
            else {
                groups.append(EjectGroup(target: target, members: []))
                continue
            }
            if drives.insert(whole).inserted {
                groups.append(EjectGroup(target: target, members: mounted.filter { $0.wholeAttachment == whole }))
            }
        }
        return groups
    }

    @MainActor static func mounted() -> [DriveEntry] {
        guard let session = DASessionCreate(nil) else { return [] }
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard let table else { return [] }
        defer { free(table) }
        return (0..<Int(count)).compactMap { i in
            var fs = table[i]
            guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            let device = withUnsafeBytes(of: &fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard device.hasPrefix("/dev/disk"), let disk = DADiskCreateFromBSDName(nil, session, device),
                let entry = DriveMenu.entry(disk), entry.mountedAt != nil
            else { return nil }
            return entry
        }
    }

    @MainActor func eject(_ completion: @escaping @MainActor (Error?) -> Void) {
        if let entry = members.first(where: { $0.mountedAt?.path == target.path }) {
            guard let session = DASessionCreate(nil),
                let disk = DADiskCreateFromVolumePath(nil, session, target as CFURL)
            else { completion(POSIXError(.ENODEV)); return }
            PhysicalEject.start(entry, disk: disk, completion: completion)
            return
        }
        // Services can recreate a network or virtual mount as soon as it leaves.
        // Ask once, never force it, and don't reopen panes on a replacement volume.
        let path = target.path
        guard !VirtualMount.hasPendingWork(path, in: FileOperationsController.shared.activities) else {
            completion(VirtualMount.Failure.pending)
            return
        }
        guard case .present(let original) = VirtualMount.read(path) else { completion(POSIXError(.ENODEV)); return }
        guard Self.ejecting.insert(path).inserted else { completion(POSIXError(.EBUSY)); return }
        let left = MainWindowController.leaveVolume(target)
        DispatchQueue.global(qos: .userInitiated).async {
            let failure: Error?
            do {
                try VirtualMount.detach(original, read: { VirtualMount.read(path) }) {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: target)
                }
                failure = nil
            } catch { failure = error }
            DispatchQueue.main.async {
                Self.ejecting.remove(path)
                if failure != nil, VirtualMount.read(path) == .present(original) { left.putBack() }
                completion(failure)
            }
        }
    }

    @MainActor private static var ejecting = Set<String>()

    @MainActor static func leave(_ members: [DriveEntry]) -> EjectReturn {
        var result = EjectReturn()
        for entry in members {
            if let url = entry.mountedAt {
                result.panes.append((entry, MainWindowController.leaveVolume(url)))
            }
        }
        return result
    }
}

struct EjectReturn {
    var panes = [(DriveEntry, VolumeLeave)]()

    @MainActor func putBack() {
        guard !panes.isEmpty else { return }
        // An unmount may partially succeed. Do not reopen missing partitions
        // or a replacement drive that acquired the same mount path.
        let current = EjectGroup.mounted()
        for (disk, left) in panes where current.contains(disk) { left.putBack() }
    }
}

/// Snapshot the kernel table without opening a potentially unresponsive share.
enum VirtualMount: Equatable {
    struct Identity: Equatable {
        let first: Int32
        let second: Int32
        let source: String
    }
    case unknown, absent, present(Identity)

    // Use paths already in memory. Resolving a symlink can hang on an offline server.
    static func hasPendingWork(_ path: String, in activities: [Activity]) -> Bool {
        let prefix = path + "/"
        func belongs(_ url: URL) -> Bool {
            url.isFileURL && (url.path == path || url.path.hasPrefix(prefix))
        }
        return activities.contains { job in
            !job.state.isEnded && (job.destination.map(belongs) == true || job.sources.contains(where: belongs))
        }
    }

    static func read(_ path: String) -> Self {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard let table else { return .unknown }
        defer { free(table) }
        guard count > 0 else { return .unknown }
        var result = Self.absent
        for i in 0..<Int(count) {
            var fs = table[i]
            let name = withUnsafeBytes(of: &fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name == path else { continue }
            guard result == .absent else { return .unknown }
            let source = withUnsafeBytes(of: &fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            result = .present(Identity(first: fs.f_fsid.val.0, second: fs.f_fsid.val.1, source: source))
        }
        return result
    }

    enum Failure: LocalizedError {
        case changed, stillMounted, unavailable, pending
        var errorDescription: String? {
            switch self {
            case .pending: return "Finish or cancel the pending operations on this volume in Transfers before ejecting."
            case .changed: return "The mount changed. Check the app or service managing it."
            case .stillMounted: return "The volume is still mounted. Close open files and check whether a service keeps it mounted."
            case .unavailable: return "macOS couldn’t confirm the mount status."
            }
        }
    }

    static func detach(
        _ original: Identity, read: () -> Self, wait: () -> Void = { Thread.sleep(forTimeInterval: 0.15) }, request: () throws -> Void
    ) throws {
        guard read() == .present(original) else { throw Failure.changed }
        try request()
        var absent = false
        for _ in 0..<12 {
            wait()
            switch read() {
            case .absent:
                if absent { return }
                absent = true
            case .unknown: throw Failure.unavailable
            case .present(let live):
                if absent || live != original { throw Failure.changed }
            }
        }
        throw Failure.stillMounted
    }
}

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
        // Network shares and virtual volumes have no removable physical media.
        let left = MainWindowController.leaveVolume(target)
        DispatchQueue.global(qos: .userInitiated).async {
            let failure: Error?
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: target); failure = nil } catch { failure = error }
            DispatchQueue.main.async {
                if failure != nil { left.putBack() }
                completion(failure)
            }
        }
    }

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

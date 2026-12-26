import DiskArbitration
import Foundation

/// One non-forced whole-drive request per attachment, shared by every eject action.
@MainActor final class PhysicalEject {
    private static var active: [UInt64: PhysicalEject] = [:]
    private let session: DASession
    private let whole: UInt64
    private let nonce: UUID
    private var requests: DriveRequests
    private var attempt = 0
    private var left = EjectReturn()
    private var completions: [@MainActor (Error?) -> Void]
    private var context: UnsafeMutableRawPointer { Unmanaged.passRetained(self).toOpaque() }

    private init(_ session: DASession, whole: UInt64, nonce: UUID, requests: DriveRequests, completion: @escaping @MainActor (Error?) -> Void) {
        self.session = session
        self.whole = whole
        self.nonce = nonce
        self.requests = requests
        completions = [completion]
    }

    static func start(_ entry: DriveEntry, disk: DADisk, completion: @escaping @MainActor (Error?) -> Void) {
        var requests = DriveRequests()
        guard let session = DASessionCreate(nil), let name = DADiskGetBSDName(disk),
            let live = DADiskCreateFromBSDName(nil, session, name),
            requests.begin(.eject, selected: entry, current: DriveMenu.entry(live), confirmed: true),
            let nonce = requests.nonce, let expected = entry.wholeAttachment,
            let whole = DADiskCopyWholeDisk(live), DriveMenu.identity(whole) == expected
        else { completion(POSIXError(.ENODEV)); return }
        if let existing = active[expected] {
            existing.completions.append(completion)
            return
        }
        let op = PhysicalEject(session, whole: expected, nonce: nonce, requests: requests, completion: completion)
        active[expected] = op
        DASessionSetDispatchQueue(session, .main)
        op.left = EjectGroup.leave(EjectGroup.mounted().filter { $0.wholeAttachment == expected })
        guard let current = op.fresh(whole, id: expected) else {
            op.finish(nonce, error: "The drive changed. Select it again.")
            return
        }
        DADiskUnmount(current, DADiskUnmountOptions(kDADiskUnmountOptionWhole), driveUnmounted, op.context)
    }

    private func finish(_ nonce: UUID, error: String?) {
        guard requests.finish(nonce) else { return }
        DASessionSetDispatchQueue(session, nil)
        Self.active.removeValue(forKey: whole)
        let failure = error.map { NSError(domain: "Porpoise.Eject", code: 1, userInfo: [NSLocalizedDescriptionKey: $0]) }
        if failure != nil { left.putBack() }
        for complete in completions { complete(failure) }
    }

    private func fresh(_ disk: DADisk, id: UInt64) -> DADisk? {
        guard let name = DADiskGetBSDName(disk),
            let current = DADiskCreateFromBSDName(nil, session, name),
            DriveMenu.identity(current) == id
        else { return nil }
        return current
    }

    fileprivate func unmounted(_ disk: DADisk, error: DADissenter?) {
        guard requests.nonce == nonce else { return }
        guard error == nil, let expected = requests.pending?.wholeAttachment,
            let live = fresh(disk, id: expected),
            requests.advanceToEject(nonce, liveWhole: DriveMenu.identity(live))
        else {
            finish(nonce, error: "The drive changed or is busy. Close open files and try again.")
            return
        }
        DADiskEject(live, 0, driveEjected, context)
    }

    private static func confirmedUnmounted(_ whole: DADisk) -> Bool {
        guard let name = DADiskGetBSDName(whole) else { return false }
        let device = "/dev/" + String(cString: name)
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard let table else { return false }
        defer { free(table) }
        guard count > 0 else { return false }
        for index in 0..<Int(count) {
            let from = withUnsafeBytes(of: table[index].f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if from == device || from.hasPrefix(device + "s") { return false }
        }
        return true
    }

    nonisolated static func retryDelay(status: DAReturn, attempt: Int) -> Double? {
        // DADissenterGetStatus can also return unix_err(EBUSY), encoded by mach/error.h.
        let unixBusy: Int32 = (3 << 14) | EBUSY
        let delays = [0.25, 0.75, 1.5]
        guard Int(status) == kDAReturnBusy || status == unixBusy, delays.indices.contains(attempt) else { return nil }
        return delays[attempt]
    }

    // Some providers release their final device handle just after unmount.
    // Retry only the final eject. Never repeat an unmount or force a busy disk.
    fileprivate func ejected(_ disk: DADisk, error: DADissenter?) {
        guard requests.nonce == nonce else { return }
        guard let error else { finish(nonce, error: nil); return }
        let status = DADissenterGetStatus(error)
        guard let delay = Self.retryDelay(status: status, attempt: attempt),
            let expected = requests.pending?.wholeAttachment
        else {
            finish(nonce, error: "macOS couldn’t eject the drive. Check open files and try again.")
            return
        }
        attempt += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            guard requests.nonce == nonce else { return }
            guard let live = fresh(disk, id: expected),
                requests.canRetryEject(
                    nonce, liveWhole: DriveMenu.identity(live),
                    mounted: !Self.confirmedUnmounted(live))
            else {
                finish(nonce, error: "The drive changed. Select it again.")
                return
            }
            DADiskEject(live, 0, driveEjected, context)
        }
    }
}

private func driveUnmounted(_ disk: DADisk, _ error: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let op = Unmanaged<PhysicalEject>.fromOpaque(context).takeRetainedValue()
    MainActor.assumeIsolated { op.unmounted(disk, error: error) }
}

private func driveEjected(_ disk: DADisk, _ error: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let op = Unmanaged<PhysicalEject>.fromOpaque(context).takeRetainedValue()
    MainActor.assumeIsolated { op.ejected(disk, error: error) }
}

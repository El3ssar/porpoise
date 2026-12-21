import AppKit
import DiskArbitration
import IOKit
import PorpoiseServices
import ServiceManagement

/// An entry belongs to a particular media attachment, not to a reusable BSD name.
struct DriveEntry: Equatable {
    let attachment: UInt64
    let name: String
    let format: String
    let mountedAt: URL?
    let ejectable: Bool
    var mountable = true
    var wholeAttachment: UInt64?
    var canEject: Bool { ejectable && wholeAttachment != nil && wholeAttachment != 0 }
    var native: Bool { ["apfs", "hfs", "msdos", "exfat"].contains(format.lowercased()) }
    var canMount: Bool { native && mountable && mountedAt == nil }
    var detail: String {
        if let mountedAt { return mountedAt.path }
        return canMount ? "Not mounted" : "Mounting unavailable • No verified access"
    }
}

struct DriveRequests {
    enum Action { case mount, eject }
    private(set) var pending: DriveEntry?
    private(set) var nonce: UUID?
    private var awaitingUnmount = false
    mutating func begin(_ action: Action, selected: DriveEntry, current: DriveEntry?, confirmed: Bool) -> Bool {
        guard pending == nil, confirmed, selected.attachment != 0, selected == current,
            action == .mount ? selected.canMount : selected.canEject
        else { return false }
        nonce = UUID()
        awaitingUnmount = action == .eject
        pending = selected
        return true
    }
    mutating func advanceToEject(_ operation: UUID, liveWhole: UInt64?) -> Bool {
        guard nonce == operation, awaitingUnmount, let liveWhole,
            pending?.wholeAttachment == liveWhole
        else { return false }
        awaitingUnmount = false
        return true
    }

    @discardableResult mutating func finish(_ operation: UUID) -> Bool {
        guard nonce == operation else { return false }
        nonce = nil
        pending = nil
        awaitingUnmount = false
        return true
    }

    mutating func disappeared(_ id: UInt64) -> Bool {
        guard let nonce, let pending, pending.attachment == id || pending.wholeAttachment == id else { return false }
        return finish(nonce)
    }
}

@MainActor final class DriveMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    static let shared = DriveMenu()
    private var item: NSStatusItem?
    private var session: DASession?
    private var disks: [UInt64: DADisk] = [:]
    private var requests = DriveRequests()
    private var notice: String?
    var keepsRunning: Bool { item != nil || requests.pending != nil }
    private let preference = "showDrivesInMenuBar"

    func start() {
        guard !Settings.isTesting, Settings.store.bool(forKey: preference), item == nil else { return }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: "Porpoise Drives")
        status.button?.toolTip = "Porpoise Drives"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        status.menu = menu
        item = status
        guard let session = DASessionCreate(nil) else { notice = "Disk discovery unavailable. Turn Drives off and on to retry."; return }
        self.session = session
        DARegisterDiskAppearedCallback(
            session, nil,
            { disk, _ in
                MainActor.assumeIsolated { DriveMenu.shared.arrived(disk) }
            }, nil)
        DARegisterDiskDisappearedCallback(
            session, nil,
            { disk, _ in
                MainActor.assumeIsolated { DriveMenu.shared.removed(disk) }
            }, nil)
        DASessionSetDispatchQueue(session, .main)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggle) { menuItem.state = item == nil ? .off : .on }
        return requests.pending == nil
    }

    @objc func toggle() {
        guard requests.pending == nil, !Settings.isTesting else { return }
        Settings.store.set(item == nil, forKey: preference)
        if let item {
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
            if let session { DASessionSetDispatchQueue(session, nil) }
            session = nil
            disks.removeAll()
            notice = nil
        } else {
            start()
        }
    }

    private static func identity(_ disk: DADisk) -> UInt64? {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS, id != 0 else { return nil }
        return id
    }

    private static func entry(_ disk: DADisk) -> DriveEntry? {
        guard let d = DADiskCopyDescription(disk) as? [String: Any],
            d[kDADiskDescriptionDeviceInternalKey as String] as? Bool == false,
            d[kDADiskDescriptionVolumeNetworkKey as String] as? Bool != true,
            d[kDADiskDescriptionDeviceProtocolKey as String] as? String != "Virtual Interface",
            let id = identity(disk), let bsd = DADiskGetBSDName(disk)
        else { return nil }
        let format = d[kDADiskDescriptionVolumeKindKey as String] as? String ?? ""
        guard !format.isEmpty || d[kDADiskDescriptionMediaLeafKey as String] as? Bool == true else { return nil }
        let name = d[kDADiskDescriptionVolumeNameKey as String] as? String ?? String(cString: bsd)
        return DriveEntry(
            attachment: id, name: name, format: format,
            mountedAt: d[kDADiskDescriptionVolumePathKey as String] as? URL,
            ejectable: d[kDADiskDescriptionMediaEjectableKey as String] as? Bool == true,
            mountable: d[kDADiskDescriptionVolumeMountableKey as String] as? Bool == true,
            wholeAttachment: DADiskCopyWholeDisk(disk).flatMap(identity))
    }

    private func fresh(_ disk: DADisk, id: UInt64) -> DADisk? {
        guard let session, let name = DADiskGetBSDName(disk),
            let current = DADiskCreateFromBSDName(nil, session, name),
            Self.identity(current) == id
        else { return nil }
        return current
    }

    private func arrived(_ disk: DADisk) {
        guard session != nil, let entry = Self.entry(disk) else { return }
        disks[entry.attachment] = disk
    }
    private func removed(_ disk: DADisk) {
        let removedID = Self.identity(disk)
        disks = disks.filter { $0.value !== disk && $0.key != removedID }
        guard let pending = requests.pending else { return }
        if let removedID, requests.disappeared(removedID) { return }
        // Disappearance can invalidate the media object before the callback.
        // Never retire a replacement merely because it inherited a BSD name.
        if let prior = disks[pending.attachment], fresh(prior, id: pending.attachment) != nil { return }
        disks.removeValue(forKey: pending.attachment)
        _ = requests.disappeared(pending.attachment)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, action: Selector? = nil, entry: DriveEntry? = nil) {
            let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            row.target = self
            row.representedObject = entry
            row.isEnabled = action != nil && requests.pending == nil
        }
        add("Porpoise Drives")
        if let notice { add(notice) }
        if let working = requests.pending { add("Working on " + working.name + "…") }
        let entries = disks.compactMap { id, disk -> DriveEntry? in
            guard let disk = fresh(disk, id: id), let entry = Self.entry(disk), entry.attachment == id else { return nil }
            return entry
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if entries.isEmpty { add("No external volumes found") }
        for entry in entries {
            menu.addItem(.separator())
            add(entry.format.isEmpty ? entry.name : entry.name + " · " + entry.format.uppercased())
            add(entry.detail)
            if entry.canMount { add("Mount…", action: #selector(mount(_:)), entry: entry) }
            if entry.canEject { add("Eject Drive…", action: #selector(eject(_:)), entry: entry) }
        }
        menu.addItem(.separator())
        let login = DesktopLoginItem.shared
        if login.isAvailable {
            add(login.statusLine.1)
            add(
                login.isRegistered ? "Turn Off Login Startup…" : "Start Porpoise at Login…",
                action: login.isChanging ? nil : #selector(changeLogin(_:)))
            menu.items.last?.representedObject = !login.isRegistered
            if login.status == .requiresApproval { add("Open Login Items…", action: #selector(showLoginItems)) }
        } else {
            add("Install Porpoise in Applications for login startup.")
        }
        add("Hide Drives from Menu Bar", action: #selector(toggle))
    }

    @objc private func showLoginItems() { DesktopLoginItem.shared.showSystemSettings() }

    @objc private func changeLogin(_ sender: NSMenuItem) {
        let login = DesktopLoginItem.shared
        guard let enable = sender.representedObject as? Bool, login.isAvailable, !login.isChanging,
            enable != login.isRegistered
        else { return }
        let alert = NSAlert()
        alert.messageText = enable ? "Start Porpoise at login?" : "Stop starting Porpoise at login?"
        alert.informativeText =
            "Drives and Desktop Mode share one login item. At login, only enabled features start. No browser windows open. Changing this setting affects both features at the next login."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: enable ? "Start at Login" : "Turn Off Login Startup")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task { await login.setEnabled(enable) }
    }

    @objc private func mount(_ sender: NSMenuItem) { perform(sender, .mount) }
    @objc private func eject(_ sender: NSMenuItem) { perform(sender, .eject) }

    private func perform(_ sender: NSMenuItem, _ action: DriveRequests.Action) {
        guard let entry = sender.representedObject as? DriveEntry else { return }
        let alert = NSAlert()
        alert.messageText = action == .mount ? "Mount “\(entry.name)”?" : "Eject the drive containing “\(entry.name)”?"
        alert.informativeText =
            action == .mount
            ? "macOS will mount this volume with its normal access permissions."
            : "This unmounts all volumes on the drive. Save changes and close open files first."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action == .mount ? "Mount" : "Eject")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        guard let prior = disks[entry.attachment], let disk = fresh(prior, id: entry.attachment),
            requests.begin(action, selected: entry, current: Self.entry(disk), confirmed: true),
            let nonce = requests.nonce
        else { notice = "Drive changed. Select it again."; return }
        notice = nil
        let op = DriveOperation(nonce)
        if action == .mount {
            DADiskMount(disk, nil, 0, driveFinished, op.context)
        } else if let expected = entry.wholeAttachment, let whole = DADiskCopyWholeDisk(disk),
            let live = fresh(whole, id: expected)
        {
            DADiskUnmount(live, DADiskUnmountOptions(kDADiskUnmountOptionWhole), driveUnmounted, op.context)
        } else {
            finish(nonce, error: "Couldn’t identify the whole drive.")
        }
    }

    fileprivate func unmounted(_ disk: DADisk, error: DADissenter?, operation: DriveOperation) {
        guard requests.nonce == operation.nonce else { return }
        guard error == nil, let expected = requests.pending?.wholeAttachment,
            let live = fresh(disk, id: expected),
            requests.advanceToEject(operation.nonce, liveWhole: Self.identity(live))
        else {
            finish(operation.nonce, error: "The drive changed or is busy. Close open files and try again.")
            return
        }
        DADiskEject(live, 0, driveFinished, operation.context)
    }

    fileprivate func finish(_ nonce: UUID, error: String?) {
        guard requests.finish(nonce) else { return }
        notice = error
        if let error {
            let alert = NSAlert()
            alert.messageText = "Drive action failed"
            alert.informativeText = error
            alert.runModal()
        }
    }
}

private final class DriveOperation {
    let nonce: UUID
    init(_ nonce: UUID) { self.nonce = nonce }
    var context: UnsafeMutableRawPointer { Unmanaged.passRetained(self).toOpaque() }
}

private func driveUnmounted(_ disk: DADisk, _ error: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let op = Unmanaged<DriveOperation>.fromOpaque(context).takeRetainedValue()
    MainActor.assumeIsolated { DriveMenu.shared.unmounted(disk, error: error, operation: op) }
}

private func driveFinished(_ disk: DADisk, _ error: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let op = Unmanaged<DriveOperation>.fromOpaque(context).takeRetainedValue()
    MainActor.assumeIsolated {
        DriveMenu.shared.finish(op.nonce, error: error == nil ? nil : "macOS refused the request. Check access and close open files before retrying.")
    }
}

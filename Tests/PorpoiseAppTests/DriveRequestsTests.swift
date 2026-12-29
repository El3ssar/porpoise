import DiskArbitration
import Foundation
import PorpoiseServicesTestSupport
import ServiceManagement
import Testing

@testable import Porpoise
@testable import PorpoiseServices

struct DriveRequestsTests {
    @MainActor @Test(.isolatedSettings) func loginStartsDrivesWithoutBrowser() {
        for desktop in [false, true] {
            Settings.shared.desktopModeEnabled = desktop
            var starts = 0
            let app = AppDelegate(
                startupEffects: .init(
                    terminate: { Issue.record("Unexpected termination") }, startDesktop: {},
                    interactive: { Issue.record("Started browser services") }, activate: {},
                    showLayout: { _ in Issue.record("Opened a browser") },
                    startDrives: {
                        starts += 1; return true
                    }))
            app.routeStartup(login: true, arguments: [])
            #expect(starts == 1 && app.desktopOnlyLaunch && app.windows.isEmpty)
        }
    }

    private func volume(_ id: UInt64, _ format: String = "apfs", mounted: Bool = false, path: String = "/synthetic/Backup") -> DriveEntry {
        DriveEntry(
            attachment: id, name: "Backup", format: format,
            mountedAt: mounted ? URL(fileURLWithPath: path) : nil, ejectable: true, wholeAttachment: 99)
    }

    @Test func ejectReleasesUnselectedSiblingsOncePerPhysicalDrive() {
        var partitions = (1...4).map { volume(UInt64($0), mounted: true, path: "/Volumes/USB-\($0)") }
        partitions[3].wholeAttachment = 100
        let paths = partitions.compactMap(\.mountedAt)
        let remote = URL(fileURLWithPath: "/Volumes/USB-10")
        let groups = EjectGroup.plan([paths[1], paths[0], paths[3], remote, remote], mounted: partitions)
        #expect(groups.map(\.target) == [paths[1], paths[3], remote])
        #expect(groups.map { $0.members.map(\.attachment) } == [[1, 2, 3], [4], []])
    }

    @Test func onlyBusyEjectsHaveBoundedRetries() {
        let busy = DAReturn(kDAReturnBusy)
        #expect((0...3).compactMap { PhysicalEject.retryDelay(status: busy, attempt: $0) } == [0.25, 0.75, 1.5])
        #expect(PhysicalEject.retryDelay(status: (3 << 14) | EBUSY, attempt: 0) == 0.25)
        #expect(PhysicalEject.retryDelay(status: (3 << 14) | EPERM, attempt: 0) == nil)
        #expect(PhysicalEject.retryDelay(status: DAReturn(kDAReturnNotPermitted), attempt: 0) == nil)
    }

    @Test func missingIdentityCannotGroupVolumes() {
        var first = volume(1, mounted: true)
        first.wholeAttachment = 0
        var second = volume(2, mounted: true, path: "/synthetic/Backup2")
        second.wholeAttachment = 0
        let disks = [first, second]
        let groups = EjectGroup.plan(disks.compactMap(\.mountedAt), mounted: disks)
        #expect(groups.count == 2 && groups.allSatisfy { $0.members.isEmpty })
    }

    @Test func mountRequiresFreshNativeConsent() throws {
        var requests = DriveRequests()
        let disk = volume(1)
        for current in [nil, volume(2), volume(1, mounted: true), volume(1, "ntfs")] {
            let stale = requests.begin(.mount, selected: disk, current: current, confirmed: true)
            #expect(!stale)
        }
        let denied = requests.begin(.mount, selected: disk, current: disk, confirmed: false)
        #expect(!denied)
        for format in ["NTFS", "ext4", "", "unknown"] {
            let item = volume(1, format)
            let unsupported = requests.begin(.mount, selected: item, current: item, confirmed: true)
            #expect(!unsupported)
        }
        let mounted = requests.begin(.mount, selected: disk, current: disk, confirmed: true)
        #expect(mounted)
        let overlapping = requests.begin(.eject, selected: disk, current: disk, confirmed: true)
        #expect(!overlapping)
        let unrelated = requests.finish(UUID())
        #expect(!unrelated)
        #expect(requests.pending == disk)
        let nonce = try #require(requests.nonce)
        let completed = requests.finish(nonce)
        #expect(completed)
        #expect(requests.pending == nil)
    }

    @Test func ejectionRejectsReplugAndStaleMountPath() throws {
        var requests = DriveRequests()
        let disk = volume(1, mounted: true)
        let replugged = requests.begin(.eject, selected: disk, current: volume(2, mounted: true), confirmed: true)
        #expect(!replugged)
        let unmounted = requests.begin(.eject, selected: disk, current: volume(1), confirmed: true)
        #expect(!unmounted)
        let accepted = requests.begin(.eject, selected: disk, current: disk, confirmed: true)
        #expect(accepted)
        let nonce = try #require(requests.nonce)
        let completed = requests.finish(nonce)
        #expect(completed)
        #expect(requests.pending == nil)
    }

    @Test func ejectRequiresSameWholeAttachmentAndFreshOperation() throws {
        var requests = DriveRequests()
        let disk = volume(1, mounted: true)
        var changed = disk
        changed.wholeAttachment = 100
        let replaced = requests.begin(.eject, selected: disk, current: changed, confirmed: true)
        #expect(!replaced)
        changed.wholeAttachment = nil
        let absent = requests.begin(.eject, selected: changed, current: changed, confirmed: true)
        #expect(!absent)
        let accepted = requests.begin(.eject, selected: disk, current: disk, confirmed: true)
        #expect(accepted)
        let original = try #require(requests.nonce)
        let unrelated = requests.disappeared(100)
        #expect(!unrelated)
        let missingLive = requests.advanceToEject(original, liveWhole: nil)
        #expect(!missingLive)
        let wrongWhole = requests.advanceToEject(original, liveWhole: 100)
        #expect(!wrongWhole)
        let removedWhole = requests.disappeared(99)
        #expect(removedWhole)
        #expect(requests.pending == nil && requests.nonce == nil)
        let restarted = requests.begin(.eject, selected: disk, current: disk, confirmed: true)
        #expect(restarted)
        let latest = try #require(requests.nonce)
        #expect(latest != original)
        let staleAdvance = requests.advanceToEject(original, liveWhole: 99)
        #expect(!staleAdvance)
        let staleFinish = requests.finish(original)
        #expect(!staleFinish)
        let advanced = requests.advanceToEject(latest, liveWhole: 99)
        #expect(advanced)
        #expect(requests.canRetryEject(latest, liveWhole: 99, mounted: false))
        #expect(!requests.canRetryEject(latest, liveWhole: 99, mounted: true))
        #expect(!requests.canRetryEject(latest, liveWhole: 100, mounted: false))
        #expect(!requests.canRetryEject(original, liveWhole: 99, mounted: false))
        let duplicate = requests.advanceToEject(latest, liveWhole: 99)
        #expect(!duplicate)
        let removedLeaf = requests.disappeared(1)
        #expect(removedLeaf)
        let lateFinish = requests.finish(latest)
        #expect(!lateFinish)
    }

    @Test func unplugClearsPendingMountWithoutReleasingReplacement() throws {
        var requests = DriveRequests()
        var disk = volume(1)
        disk.mountable = false
        let unavailable = requests.begin(.mount, selected: disk, current: disk, confirmed: true)
        #expect(!unavailable)
        disk.mountable = true
        let accepted = requests.begin(.mount, selected: disk, current: disk, confirmed: true)
        #expect(accepted)
        let original = try #require(requests.nonce)
        let unexpectedEject = requests.advanceToEject(original, liveWhole: 99)
        #expect(!unexpectedEject)
        #expect(!requests.canRetryEject(original, liveWhole: 99, mounted: false))
        let removed = requests.disappeared(1)
        #expect(removed)
        let replacement = volume(2)
        let restarted = requests.begin(.mount, selected: replacement, current: replacement, confirmed: true)
        #expect(restarted)
        let staleRemoval = requests.disappeared(1)
        #expect(!staleRemoval)
        let staleFinish = requests.finish(original)
        #expect(!staleFinish)
        #expect(requests.pending == replacement)
    }

    @MainActor @Test(.isolatedSettings) func loginRegistrationIsSharedWithoutEnablingDesktopMode() async {
        Settings.shared.desktopModeEnabled = false
        var status = SMAppService.Status.notRegistered
        var changes = [Bool]()
        let login = DesktopLoginItem(
            available: { true }, status: { status },
            register: {
                changes.append(true); status = .enabled
            },
            unregister: {
                changes.append(false); status = .notRegistered
            })
        await login.setEnabled(true)
        #expect(login.statusLine.1.contains("Drives") && login.statusLine.1.contains("Desktop Mode"))
        await login.setEnabled(true)
        #expect(changes == [true] && login.isRegistered)
        await login.setEnabled(false)
        #expect(changes == [true, false] && !login.isRegistered && !Settings.shared.desktopModeEnabled)
    }
}

extension DriveRequestsTests {
    @MainActor @Test func networkEjectRespectsQueuedAndActiveTransfers() {
        let root = URL(fileURLWithPath: "/Volumes/Team", isDirectory: true)
        let upload = Activity(kind: .copy, sources: [], destination: root, job: nil)
        let download = Activity(kind: .move, sources: [root.appendingPathComponent("notes")], destination: nil, job: nil)
        #expect(VirtualMount.hasPendingWork(root.path, in: [upload]))
        upload.state = .completed
        download.state = .waiting
        #expect(!VirtualMount.hasPendingWork(root.path, in: [upload]))
        #expect(VirtualMount.hasPendingWork(root.path, in: [download]))
        #expect(!VirtualMount.hasPendingWork("/Volumes/Tea", in: [download]))
        download.state = .cancelled
        #expect(!VirtualMount.hasPendingWork(root.path, in: [download]))
    }

    @Test func serviceManagedEjectChecksTheResultWithoutRetryingTheCommand() throws {
        let mount = VirtualMount.Identity(first: 1, second: 2, source: "remote")
        let current = VirtualMount.present(mount)
        let other = VirtualMount.present(.init(first: 1, second: 3, source: "remote"))
        var requests = 0
        func run(_ states: [VirtualMount]) throws {
            var samples = states
            try VirtualMount.detach(mount, read: { samples.isEmpty ? current : samples.removeFirst() }, wait: {}) { requests += 1 }
        }
        #expect(throws: VirtualMount.Failure.changed) { try run([other]) }
        #expect(requests == 0)
        try run([current, current, .absent, .absent])
        #expect(throws: VirtualMount.Failure.changed) { try run([current, .absent, current]) }
        #expect(throws: VirtualMount.Failure.changed) { try run([current, other]) }
        #expect(throws: VirtualMount.Failure.unavailable) { try run([current, .unknown]) }
        #expect(throws: VirtualMount.Failure.stillMounted) { try run([current]) }
        #expect(requests == 5)
    }
}

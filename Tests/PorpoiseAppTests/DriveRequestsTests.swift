import Foundation
import PorpoiseServices
import PorpoiseServicesTestSupport
import ServiceManagement
import Testing

@testable import Porpoise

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

    private func volume(_ id: UInt64, _ format: String = "apfs", mounted: Bool = false) -> DriveEntry {
        DriveEntry(
            attachment: id, name: "Backup", format: format,
            mountedAt: mounted ? URL(fileURLWithPath: "/synthetic/Backup") : nil, ejectable: true, wholeAttachment: 99)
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

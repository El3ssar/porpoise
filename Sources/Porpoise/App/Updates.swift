import AppKit
import PorpoiseServices
import Sparkle

/// In-app updates with Sparkle: a daily check (optional, in Settings › General), Sparkle's update window with the
/// release notes, then download, signature check, install and relaunch. The feed is published by the release
/// workflow next to each release (see SUFeedURL in Info.plist); updates are signed with the project's EdDSA key.
final class Updates: NSObject, SPUUpdaterDelegate {
    static let shared = Updates()
    private var controller: SPUStandardUpdaterController?

    // The full installer verifies the app together with the services on
    // upgrade and removal. Sparkle's standalone DMG would break that receipt.
    private let managedByInstaller =
        Bundle.main.bundleURL.resolvingSymlinksInPath().path == "/Applications/Porpoise.app"
        && FileManager.default.fileExists(atPath: "/Library/PrivilegedHelperTools/app.porpoise.native.drives/owner")

    /// Test instances don't update themselves unless given a feed to test against (PORPOISE_UPDATE_FEED).
    /// Only test instances: a release always checks the feed it was built with.
    private var feedOverride: String? { Settings.isTesting ? TestEnvironment.updateFeed.value() : nil }

    func start() {
        guard !managedByInstaller, controller == nil, !Settings.isTesting || feedOverride != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    var isAvailable: Bool { controller != nil }

    @objc func checkForUpdates(_ sender: Any?) {
        guard managedByInstaller else {
            controller?.checkForUpdates(sender)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Update Porpoise and drive support together"
        alert.informativeText =
            "Use the Porpoise.pkg installer from a newer release. Eject and disconnect external drives, then quit Porpoise before installing. The standalone app update leaves drive support behind."
        alert.addButton(withTitle: "View Releases")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn, let url = URL(string: "https://github.com/El3ssar/porpoise/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Check once a day, in the background.
    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Download and install found updates without asking (applied when Porpoise quits).
    var automaticallyInstalls: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    func feedURLString(for updater: SPUUpdater) -> String? { feedOverride }
}

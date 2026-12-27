import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

/// Exercise the real settings pages. The isolated suite owns all preferences used by these scenes.
@MainActor func captureSettings(_ dark: Bool) async throws {
    try #require(Settings.isTesting)
    let s = Settings.shared
    let backend = CloudAccounts.shared.backend
    let service = CloudOfflineHub.service
    let drive = CloudAccount(id: "00000000-0000-0000-0000-000000000001", email: "studio@example.invalid", displayName: "Studio")
    let dropbox = CloudAccount(id: "00000000-0000-0000-0000-000000000002", provider: .dropbox, email: "files@example.invalid", displayName: "Files")
    CloudAccounts.shared.backend = DemoCloudBackend(accounts: [drive, dropbox])
    let offline = DemoOfflineService()
    offline.root = URL(fileURLWithPath: "/Library/Application Support/Porpoise/Cloud")
    offline.usages[drive.id] = CloudOfflineUsage(account: drive.id, kept: 1_200_000_000)
    offline.usages[dropbox.id] = CloudOfflineUsage(account: dropbox.id, kept: 646_000_000)
    CloudOfflineHub.service = offline
    let previousMenu = NSApp.mainMenu
    let previous = Settings.store.dictionaryRepresentation()
    let keys = [
        "dblClickBg2", "dynamicView", "homeURL", "singleWindow", "alwaysTabBar", "tabClose", "tabStyle", "autoExpand", "selectionMarker",
        "hideBackup", "zoomSlider2", "verifyCopies", "transferBackoffSeconds", "transferExclusions",
        "transferCompareMethod", SettingsWindowController.lastPageKey,
    ]
    defer {
        CloudOfflineHub.service = service
        CloudAccounts.shared.backend = backend
        NSApp.mainMenu = previousMenu
        for key in keys {
            if let value = previous[key] { Settings.store.set(value, forKey: key) } else { Settings.store.removeObject(forKey: key) }
        }
    }
    s.homeURL = URL(fileURLWithPath: "/Pictures/Japan")
    s.doubleClickBackground = .goUp
    s.dynamicView = true
    s.singleWindow = true
    s.alwaysShowTabBar = true
    s.closeButtonsOnTabs = false
    s.tabStyle = .fullWidth
    s.openFoldersDuringDrag = true
    s.showSelectionMarker = false
    s.hideBackupFiles = true
    s.showZoomSlider = false
    s.verifyCopies = true
    s.transferBackoffSeconds = 2
    s.transferExclusions = "*.tmp;.git;project/build/*"
    s.transferCompareMethod = .content
    NSApp.mainMenu = AppDelegate.shared.buildMainMenu()
    let settings = SettingsWindowController(page: "General")
    let window = try #require(settings.window)
    defer { window.close() }
    let canvas = NSSize(width: 1200, height: 750)
    window.contentMinSize = canvas
    window.setContentSize(canvas)
    let pages: [(Int, String, String?)] = [
        (16, "General", nil), (17, "Appearance", nil), (18, "Keyboard", nil), (19, "Advanced", "Instant search"),
        (20, "Views", nil), (21, "Sidebar & Bars", nil), (22, "Files", "Copies and moves"), (23, SettingsPages.accountsAndServers, nil),
    ]
    for (id, page, section) in pages {
        settings.show(page: page, section: section)
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(75))
        window.contentView?.layoutSubtreeIfNeeded()
        try GlassCapture.save(window, scene: id, dark: dark)
    }
}

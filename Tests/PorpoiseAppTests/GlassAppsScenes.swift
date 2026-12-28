import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor func captureApps(_ dark: Bool, _ wc: MainWindowController) async throws {
    try #require(Settings.isTesting)
    let scratch = try Scratch("glass-apps", physical: true)
    defer { withExtendedLifetime(scratch) {} }
    let names = [
        "App Store", "Automator", "Books", "Calculator", "Calendar", "Chess", "Clock", "Contacts", "Dictionary", "FaceTime", "Freeform", "Home",
        "Mail", "Maps", "Messages", "Music", "Notes", "Photos", "Podcasts", "Preview", "Reminders", "Shortcuts", "System Settings", "TextEdit",
    ]
    let root = try scratch.folder("Applications")
    for name in names { try scratch.folder("Applications/\(name).app") }
    let oldRoots = AppLibrary.roots
    let oldLibrary = Settings.shared.appLibraryView
    let oldFiles = Settings.store.object(forKey: "applications.showAsFiles")
    defer {
        AppLibrary.roots = oldRoots
        Settings.shared.appLibraryView = oldLibrary
        Settings.store.set(oldFiles, forKey: "applications.showAsFiles")
    }
    AppLibrary.roots = [root]
    Settings.shared.appLibraryView = true
    Settings.store.set(false, forKey: "applications.showAsFiles")
    let window = try #require(wc.window)
    let pane = wc.view
    pane.setURL(AppLibrary.location)
    try #require(await eventually { pane.showsApps && !pane.model.isLoading && pane.model.rows.count == names.count })
    window.layoutIfNeeded()
    pane.layoutSubtreeIfNeeded()
    let apps = try #require(pane.apps)
    // Only the artwork is supplied by the system. Listing, ordering and layout use the synthetic apps.
    var artwork: [URL: NSImage] = [:]
    for row in pane.model.rows {
        let name = row.item.url.lastPathComponent
        try #require(names.contains(row.item.url.deletingPathExtension().lastPathComponent))
        artwork[row.item.url] = NSWorkspace.shared.icon(forFile: "/System/Applications/" + name)
    }
    apps.grid.installFixtureIcons(artwork)
    apps.prepareForDisplay()
    apps.reload()
    try await Task.sleep(for: .milliseconds(100))
    try GlassCapture.save(window, scene: 9, dark: dark)

    let review = try studioReview(in: scratch)
    review.trackFocus(over: window)
    let dialog = try #require(review.window)
    defer { dialog.close() }
    try #require(await eventually { !review.busy && review.rows.count == 3 })
    try GlassCapture.save(dialog, scene: 10, dark: dark, over: window)

    let selected = try #require(pane.model.rows.first?.item.url)
    pane.model.selection = [selected]
    pane.setURL(PlacesModel.airDropURL)
    window.layoutIfNeeded()
    pane.layoutSubtreeIfNeeded()
    try #require(await eventually { pane.airDropPage?.selectionButton.isEnabled == true })
    try GlassCapture.save(window, scene: 11, dark: dark)
}

@MainActor private func studioReview(in scratch: Scratch) throws -> AppCleanupWindow {
    let app = try scratch.folder("Catalog/Studio.app/Contents").deletingLastPathComponent()
    let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.studio"], format: .binary, options: 0)
    try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
    try scratch.file("Library/Caches/com.example.studio/cache", size: 36_000_000)
    try scratch.file("Library/Preferences/com.example.studio.plist", size: 2_000)
    try scratch.file("Library/Application Support/Studio/content", size: 8_000_000)
    return AppCleanupWindow(
        applications: [app], originals: [app], libraries: [scratch.path("Library")], catalogRoots: [scratch.path("Catalog")], displayHome: scratch.url
    ) { _ in }
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassPageTests {
    @Test func cleanupKeepsUncertainDataAndRequiresAnExplicitAction() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("review-fixture", physical: true)
        defer { withExtendedLifetime(scratch) {} }
        let review = try studioReview(in: scratch)
        defer { review.close() }
        try #require(await eventually { !review.busy && review.rows.count == 3 })
        let column = try #require(review.table.tableColumns.first)
        for (index, row) in review.rows.enumerated() {
            let check = try #require(review.tableView(review.table, viewFor: column, row: index) as? NSButton)
            #expect(check.state == .off)
            #expect(row[1].hasPrefix("~/Library/"))
            #expect(check.isEnabled == !row[1].hasSuffix("/Studio"))
        }
        let actions = try #require(review.stack.arrangedSubviews.last as? NSStackView)
        let trash = try #require(actions.arrangedSubviews.last as? NSButton)
        #expect(trash.title == "Move to Trash" && trash.keyEquivalent.isEmpty)
    }

    @Test func airDropKeepsBothActionsReachableInNarrowPanes() {
        _ = NSApplication.shared
        let page = AirDropPage(frame: .zero)
        for width: CGFloat in [240, 460, 979] {
            page.frame = CGRect(x: 0, y: 0, width: width, height: 592)
            page.layoutSubtreeIfNeeded()
            let choose = page.chooseButton.frame, selection = page.selectionButton.frame
            #expect(choose.width > 0 && !choose.intersects(selection))
            #expect(choose.minX >= 0 && selection.maxX <= width)
            #expect(width == 240 ? choose.maxY < selection.minY : choose.midY == selection.midY)
        }
    }
}

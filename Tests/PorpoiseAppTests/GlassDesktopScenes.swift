import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

/// Simulate focus for the active selection without ever activating the application or ordering in a window.
private final class FocusedDesktopFixtureWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

/// Match the two sample wallpapers, including their baked-in shading, underneath the live grid.
private final class DesktopWallpaperFixture: NSImageView {
    var night = false
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let sky = NSColor(srgbRed: 16 / 255, green: 37 / 255, blue: 72 / 255, alpha: night ? 0.30 : 0.09)
        let lake = NSColor(srgbRed: 5 / 255, green: 19 / 255, blue: 42 / 255, alpha: night ? 0.37 : 0.12)
        NSGradient(starting: sky, ending: lake)?.draw(in: bounds, angle: isFlipped ? 90 : -90)
        let edge = NSColor(srgbRed: 18 / 255, green: 32 / 255, blue: 57 / 255, alpha: 0.28)
        NSGradient(starting: edge.withAlphaComponent(0), ending: edge)?.draw(
            in: bounds.divided(atDistance: 352, from: .maxXEdge).slice, angle: 0)
    }
}

/// Real grid over a synthetic wallpaper. The system menu bar and Dock are intentionally outside the test.
@MainActor func captureDesktop(_ dark: Bool, series: URL? = nil) async throws {
    try #require(Settings.isTesting)
    let scratch = try Scratch()
    let pictures = try series ?? glassJapan(scratch)
    let location = try scratch.folder("Workspace")
    var items: [FileItem] = []
    for name in ["Macintosh HD", "Studio SSD", "Japan", "Fieldwork", "Prints", "Originals"] {
        let path = try scratch.folder("Workspace/" + name)
        // Model the volumes with scratch folders carrying system icons. Never open a device.
        let disk = items.count < 2
        if disk {
            let resource = items.isEmpty ? "Internal" : "External"
            let pathToIcon = "/System/Library/Extensions/IOStorageFamily.kext/Contents/Resources/" + resource + ".icns"
            if let icon = NSImage(contentsOfFile: pathToIcon) {
                _ = NSWorkspace.shared.setIcon(icon, forFile: path.path, options: [])
            }
        }
        items.append(FileItem(url: path, name: name, isDirectory: true, hasCustomIcon: disk))
    }
    for name in ["Fuji.png", "Coast.png", "Moon.png", "Dusk.png"] {
        let url = location.appendingPathComponent(name)
        try FileManager.default.copyItem(at: pictures.appendingPathComponent(name), to: url)
        items.append(FileItem(url: url, name: name, isDirectory: false))
    }
    let oldClipboard = FileOperationsController.shared.clipboard
    FileOperationsController.shared.clipboard = LocalClipboard()
    defer { FileOperationsController.shared.clipboard = oldClipboard }
    let oldLines = Settings.store.object(forKey: "maxLines")
    Settings.shared.iconsMaxLines = 1
    defer {
        if let oldLines { Settings.store.set(oldLines, forKey: "maxLines") } else { Settings.store.removeObject(forKey: "maxLines") }
    }
    let controller = DesktopWindowController(
        location: location, displays: { [] }, volumes: { [] }, revealDesktop: {},
        loadListing: { model in
            model.leadingItems = items
        }, presentSurface: { _ in Issue.record("Desktop fixture must stay offscreen") })
    defer { controller.close() }
    let model = try #require(controller.model)
    // Keep the sample desktop independent of the gallery zoom used in the other appearance.
    model.props.setIconSize(64, for: .icons)
    try #require(model.rows.count == 10)
    let canvas = NSRect(x: 0, y: 0, width: 1200, height: 750)
    let window = FocusedDesktopFixtureWindow(contentRect: canvas, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSView(frame: canvas)
    window.contentView = host
    let image = try #require(NSImage(contentsOf: pictures.appendingPathComponent(dark ? "Moon.png" : "Fuji.png")))
    let wallpaper = DesktopWallpaperFixture(frame: canvas)
    wallpaper.night = dark
    wallpaper.image = image
    wallpaper.imageScaling = .scaleAxesIndependently
    host.addSubview(wallpaper)
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 76, width: 1200, height: 640))
    scroll.drawsBackground = false
    scroll.contentView.drawsBackground = false
    let grid = DesktopGridView(model: model)
    grid.onDesktop = true
    grid.delegate = controller
    scroll.documentView = grid
    defer { grid.stopPresentation() }
    host.addSubview(scroll)
    host.layoutSubtreeIfNeeded()
    grid.relayout()
    #expect(grid.geometry.visibleRows == 6)
    model.selection = [items[6].url, items[7].url]
    for _ in 0..<80 {
        if items.suffix(4).allSatisfy({ Thumbnails.shared.thumbnail(for: $0, size: grid.iconSize) != nil }) { break }
        try await Task.sleep(for: .milliseconds(25))
    }
    grid.needsDisplay = true
    try GlassCapture.save(window, scene: 24, dark: dark)
    model.selection = []
    grid.needsDisplay = true
    let originalMenu = NSApp.mainMenu
    NSApp.mainMenu = AppDelegate.shared.buildMainMenu()
    MenuCommandRegistry.shared.refresh(fillDynamic: false)
    defer { NSApp.mainMenu = originalMenu; MenuCommandRegistry.shared.refresh(fillDynamic: false) }
    let menu = controller.desktopMenu(for: nil)
    menu.update()
    let submenu = try #require(menu.item(withTitle: "Start Corner")?.submenu)
    #expect(submenu.item(withTitle: "Top Right")?.state == .on)
    #expect(menu.item(withTitle: "Snap to Grid")?.state == .on)
    GlassMenuPreview.attach(menu, to: host, at: CGPoint(x: 387, y: 133), expanded: "Start Corner")
    try GlassCapture.save(window, scene: 25, dark: dark)
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassDesktopTests {
    @Test func desktopTreatmentStaysOnTheTransparentGridAndHonorsLabelSettings() throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        let folder = try scratch.folder("Fieldwork")
        let model = DirectoryModel(location: scratch.url, prefetchFolders: false)
        model.props.mode = .icons
        model.props.setIconSize(64, for: .icons)
        model.leadingItems = [FileItem(url: folder, name: "Fieldwork", isDirectory: true)]
        model.selection = [folder]
        try #require(model.rows.count == 1)
        let grid = DesktopGridView(model: model)
        defer { grid.stopPresentation() }
        grid.frame = NSRect(x: 0, y: 0, width: 1200, height: 640)
        Settings.shared.iconsMaxLines = 1
        grid.relayout()
        #expect(!grid.onStyledDesktop && grid.drawsBackground)
        grid.onDesktop = true
        grid.relayout()
        #expect(grid.onStyledDesktop && !grid.drawsBackground)
        #expect(grid.geometry.visibleRows == 6)
        #expect(grid.iconRect(0).midX == grid.geometry.frame(for: 0).midX)
        #expect(grid.iconSelectionRect(0).maxY < grid.iconsNamePillRect(0).minY)
        let height = grid.geometry.cell.height
        Settings.shared.iconsMaxLines = 3
        grid.relayout()
        #expect(grid.geometry.cell.height > height)
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        grid.relayout()
        #expect(!grid.onStyledDesktop && !grid.drawsBackground)
        #expect(grid.geometry.cell == grid.iconsCellSize)
        #expect(model.selection == [folder])
    }
}

import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

/// Render live views offscreen. The test target never reads reference pixels while capturing.
@MainActor enum GlassCapture {
    static let directory = ProcessInfo.processInfo.environment["PORPOISE_GLASS_CAPTURE"]
    static func save(_ window: NSWindow, scene: Int, dark: Bool, over: NSWindow? = nil, sheet: Bool = false) throws {
        try autoreleasepool {
            let canvas = CGRect(x: 0, y: 0, width: 1200, height: 750)
            let bitmap = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1500, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let ctx = try #require(NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext)
            let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
            ctx.scaleBy(x: 2, y: 2)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            @MainActor func draw(_ view: NSView, _ origin: CGPoint) throws {
                guard !view.isHidden, !view.bounds.isEmpty else { return }
                let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let image = NSImage(size: view.bounds.size); image.addRepresentation(rep);
                image.draw(in: CGRect(origin: origin, size: view.bounds.size), from: .zero, operation: .sourceOver, fraction: 1)
            }
            @MainActor func render(_ host: NSWindow) throws {
                host.layoutIfNeeded()
                let content = try #require(host.contentView)
                content.layoutSubtreeIfNeeded()
                let point = CGPoint(x: floor((canvas.width - content.bounds.width) / 2), y: floor((canvas.height - content.bounds.height) / 2))
                // cacheDisplay omits the window server's mask. Approximate its measured contour
                // for inset titled panels only. Live windows retain the system-provided shape.
                ctx.saveGState()
                defer { ctx.restoreGState() }
                if host.styleMask.contains(.titled), point.x > 0, point.y > 0 {
                    let frame = CGRect(origin: point, size: content.bounds.size)
                    let radius: CGFloat = if #available(macOS 26, *) { 18 } else { 10 }
                    NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius).addClip()
                }
                try draw(content, point)
                var extras: [NSView] = [.closeButton, .miniaturizeButton, .zoomButton].compactMap { host.standardWindowButton($0) }
                if host.toolbar != nil, let frame = host.standardWindowButton(.closeButton)?.superview?.superview { extras = [frame] }
                if let wc = host.windowController as? MainWindowController { extras.append(wc.toolbar) }
                // SwiftTerm clears its drawing context and relies on its layer for the background.
                if let wc = host.windowController as? MainWindowController, wc.showTerminal {
                    let terminal = wc.terminal.terminalView
                    let base = content.convert(content.bounds, to: nil)
                    let rect = terminal.convert(terminal.bounds, to: nil).offsetBy(dx: point.x - base.minX, dy: point.y - base.minY)
                    terminal.nativeBackgroundColor.setFill()
                    rect.fill()
                    try draw(terminal, rect.origin)
                }
                for view in extras where !view.isDescendant(of: content) && view.window === host {
                    let position = view.convert(view.bounds, to: nil)
                    let base = content.convert(content.bounds, to: nil)
                    try draw(view, CGPoint(x: point.x + position.minX - base.minX, y: point.y + position.minY - base.minY))
                }
            }
            var failure: Error?
            appearance.performAsCurrentDrawingAppearance {
                do {
                    ctx.saveGState()
                    ctx.translateBy(x: 0, y: canvas.height)
                    ctx.scaleBy(x: 1, y: -1)
                    RootView(frame: canvas).draw(canvas)
                    ctx.restoreGState()
                    if let over {
                        let controller = window.windowController as? SecondaryWindowController
                        controller?.setBrowserFocus(true)
                        defer { controller?.setBrowserFocus(false) }
                        let owner = sheet ? over.windowController as? MainWindowController : nil
                        owner?.windowWillBeginSheet(Notification(name: NSWindow.willBeginSheetNotification, object: over))
                        defer { owner?.windowDidEndSheet(Notification(name: NSWindow.didEndSheetNotification, object: over)) }
                        try render(over)
                    }
                    try render(window)
                } catch { failure = error }
            }
            if let failure { throw failure }
            let dir = URL(fileURLWithPath: try #require(directory))
            let url = dir.appendingPathComponent("A-\(scene)-\(dark ? "dark":"light").png")
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: url, options: .withoutOverwriting)
        }
    }
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassSceneTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PORPOISE_GLASS_CAPTURE"] != nil))
    func capture() async throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy(); defer { app.setActivationPolicy(policy) }; app.setActivationPolicy(.prohibited)
        let saved = app.appearance
        defer { app.appearance = saved; Theme.lookChanged() }
        let s = try Scratch()
        let folder = try glassJapan(s)
        let pngItems = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "png" }
        try #require(pngItems.count == 6)
        for dark in [false, true] {
            app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            Theme.lookChanged()
            func browser(_ expanded: Bool = true, _ body: @MainActor (Bool, MainWindowController) async throws -> Void) async throws {
                let wc = MainWindowController(urls: [folder, s.path("Home/Downloads"), s.path("Home/Pictures/Fieldwork")])
                let w = try #require(wc.window)
                defer { w.orderOut(nil); wc.terminal.terminate() }
                wc.showTab(0)
                #if DEBUG
                (w as? DolphinWindow)?.simulatesKeyWindow = true
                #endif
                w.setContentSize(NSSize(width: 1200, height: 750))
                wc.showPlaces = true; wc.showShelf = false; wc.showInformation = false
                wc.rebuildPanels()
                wc.view.setMode(.details)
                for _ in 0..<100 {
                    if wc.view.model.items.count >= 14 { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let photos = wc.view.model.items.filter { $0.name.hasSuffix(".png") }
                try #require(photos.count == pngItems.count)
                wc.view.model.props.previews = true
                try #require(await poll(timeout: 12) { photos.map { Thumbnails.shared.thumbnail(for: $0, size: 26) != nil }.allSatisfy { $0 } })
                let item = try #require(wc.view.model.items.first { $0.url.lastPathComponent == "Fuji.png" })
                wc.view.model.selection = [item.url]
                wc.view.model.currentURL = item.url
                wc.containerSelectionChanged(wc.view)
                try preparePlaces(wc, expanded: expanded)
                wc.tab.navigators[0].places = [
                    PlaceEntry(title: "Pictures", url: folder.deletingLastPathComponent(), icon: "folder-pictures", section: .places)
                ]
                w.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
                wc.tab.navigators[0].places = [
                    PlaceEntry(title: "Pictures", url: folder.deletingLastPathComponent(), icon: "folder-pictures", section: .places)
                ]
                wc.view.list.hoverIndex = nil
                wc.view.updateStatus()
                try await body(dark, wc)
            }
            try await browser(false) { dark, wc in
                let window = try #require(wc.window)
                try GlassCapture.save(window, scene: 1, dark: dark)
                let file = try #require(wc.view.model.items.first { $0.url.lastPathComponent == "Fuji.png" })
                let originalMenu = NSApp.mainMenu
                NSApp.mainMenu = AppDelegate.shared.buildMainMenu()
                MenuCommandRegistry.shared.refresh(fillDynamic: false)
                defer { NSApp.mainMenu = originalMenu; MenuCommandRegistry.shared.refresh(fillDynamic: false) }
                let menu = try #require(wc.container(wc.view, menuFor: file))
                GlassMenuPreview.attach(menu, to: wc.root, at: CGPoint(x: 449, y: 250))
                try GlassCapture.save(window, scene: 6, dark: dark)
            }
            try await captureWelcome(dark); try await captureSettings(dark); try await browser(true, captureConnect)
            try await browser(false, captureSplit)
            try await browser(true, captureSidebar); try await captureDesktop(dark, series: folder); try await browser(false, captureTransfers)
            try await captureUtilities(dark); try await browser(false, capturePreview)
            try await browser(true, captureApps)
            try await browser(true, captureCommands); try await browser(false, captureSearch)
        }
    }
}

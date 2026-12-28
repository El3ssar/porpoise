import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor func capturePreview(_ dark: Bool, _ wc: MainWindowController) async throws {
    try #require(Settings.isTesting)
    let w = try #require(wc.window)
    let pane = wc.view
    let fuji = try #require(pane.model.items.first { $0.name == "Fuji.png" })
    let images = pane.model.items.filter { $0.fileExtension == "png" }
    let old = pane.model.props
    let width = PanelSize.informationWidth.stored
    let settings = Settings.shared
    let lines = settings.iconsMaxLines, info = settings.infoShowPreview, photos = settings.previewImages
    defer {
        settings.iconsMaxLines = lines
        settings.infoShowPreview = info
        settings.previewImages = photos
        pane.model.props = old
        if let width { PanelSize.informationWidth.restore(width) } else { Settings.store.removeObject(forKey: PanelSize.informationWidth.rawValue) }
    }
    settings.iconsMaxLines = 1
    settings.infoShowPreview = true
    settings.previewImages = true
    PanelSize.informationWidth.restore(300)
    pane.setMode(.icons)
    pane.model.props.previews = true
    pane.model.props.setIconSize(112, for: .icons)
    wc.showInformation = true
    wc.rebuildPanels()
    pane.list.select(fuji.url)
    wc.syncToActiveView()
    w.layoutIfNeeded()
    pane.list.computeLayout()
    pane.list.scroll(.zero)
    let inspector = wc.information
    inspector.show(hovered: nil, container: pane)
    try #require(images.count == 6)
    try #require(
        await poll(timeout: 12) {
            let ready = images.map { Thumbnails.shared.thumbnail(for: $0, size: 168) != nil }
            return ready.allSatisfy { $0 } && Thumbnails.shared.thumbnail(for: fuji, size: 256) != nil
        })
    try await Task.sleep(for: .milliseconds(260))
    pane.list.stopTransitions()
    pane.list.hoverIndex = nil
    pane.updateStatus()
    wc.tab.navigators[0].places = [
        PlaceEntry(title: "Pictures", url: pane.url.deletingLastPathComponent(), icon: "folder-pictures", section: .places)
    ]
    pane.list.needsDisplay = true
    try GlassCapture.save(w, scene: 3, dark: dark)

    wc.showInformation = false
    wc.rebuildPanels()
    pane.setMode(.details)
    pane.list.select(fuji.url)
    wc.syncToActiveView()
    w.layoutIfNeeded()
    let panel = SpacePreviewPanel()
    defer { panel.close() }
    panel.appearance = w.appearance
    panel.setPreviewItems([fuji])
    panel.setContentSize(NSSize(width: 890, height: 652))
    try #require(await poll(timeout: 12) { panel.state == "photo" })
    panel.setPreviewOwner(w)
    panel.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: panel))
    let shade = try #require(wc.root.subviews.last as? SheetShade)
    try GlassCapture.save(panel, scene: 37, dark: dark, over: w)
    panel.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: panel))
    #expect(shade.superview == nil)
}

@MainActor @Suite(.serialized, .isolatedSettings) struct GlassPreviewTests {
    init() { _ = NSApplication.shared }

    @Test func landscapeCellsKeepFoldersSquareAndSelectionInsideTheCell() throws {
        let scratch = try Scratch()
        let model = DirectoryModel(location: scratch.url, prefetchFolders: false)
        model.searchResults = [
            FileItem(url: scratch.path("Frame.png"), name: "Frame.png", isDirectory: false),
            FileItem(url: scratch.path("Album"), name: "Album", isDirectory: true),
        ]
        model.props.mode = .icons
        model.props.previews = true
        model.props.setIconSize(112, for: .icons)
        let list = ItemListView(model: model)
        list.layoutWidthOverride = 678
        list.computeLayout()
        let photo = try #require(model.index(of: scratch.path("Frame.png")))
        let folder = try #require(model.index(of: scratch.path("Album")))
        #expect(list.iconRect(folder).size == CGSize(width: 112, height: 112))
        #expect(list.iconRect(photo).size == CGSize(width: 168, height: 112))
        for width in [CGFloat(142), 430, 678] {
            list.layoutWidthOverride = width
            list.computeLayout()
            let image = list.iconRect(photo)
            #expect(list.frames[photo].contains(image))
            #expect(list.frames[photo].contains(list.iconSelectionRect(photo)))
            #expect(list.iconSelectionRect(photo).maxY <= list.iconsNamePillRect(photo).minY)
            #expect(list.index(at: CGPoint(x: image.minX + 1, y: image.midY)) == photo)
        }
        let props = model.props
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        #expect(!list.gallery && list.iconRect(photo).width == 112)
        #expect(model.props == props)
    }

    @Test func photoSummaryRetainsMetadataAndOnlyOffersActionsForTheSelection() throws {
        for compact in [true, false] {
            let card = PhotoInspector(compact: compact)
            card.frame.size = CGSize(width: 293, height: 592)
            card.configure(expanded: false, selected: false, shareable: false)
            let disclosure = try #require(card.keyboardControls.first { $0.accessibilityLabel() == "Show All Metadata" })
            #expect(!card.keyboardControls.contains { $0.accessibilityLabel() == "Quick Look" })
            card.configure(expanded: false, selected: true, shareable: true)
            #expect(card.keyboardControls.contains { $0.accessibilityLabel() == "Quick Look" } == !compact)
            card.layoutSubtreeIfNeeded()
            #expect(card.keyboardControls.allSatisfy { card.bounds.contains($0.frame) && !card.imageFrame.intersects($0.frame) })
            card.configure(expanded: true, selected: true, shareable: true)
            #expect(disclosure.accessibilityLabel() == "Show Photo Summary")
            #expect(!card.keyboardControls.contains { $0.accessibilityLabel() == "Share" })
        }
    }

    @Test func stillPictureCanOpenSystemControlsAndDropAPendingSelection() async throws {
        let scratch = try Scratch()
        let url = scratch.path("first.png")
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url)
        let file = try #require(FileItem.load(url))
        let panel = SpacePreviewPanel()
        defer { panel.close() }
        panel.setPreviewItems([file])
        try #require(await poll { panel.state == "photo" })
        var opened: URL?
        panel.localQuickLook = { opened = $0 }
        let controls = try #require(
            panel.material.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Show Quick Look controls" }
        )
        controls.performClick(nil)
        #expect(opened == url && panel.state == "quicklook")
        let second = try scratch.file("second.txt", "Second selection")
        panel.localQuickLook = nil
        let text = try #require(FileItem.load(second))
        panel.setPreviewItems([file, text])
        panel.move(1)
        try #require(await poll { panel.state == "code" })
        #expect(panel.code.document?.text == "Second selection" && controls.isHidden)
    }
}

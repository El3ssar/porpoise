import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@Suite(.serialized, .isolatedSettings) @MainActor struct DesignStyleTests {
    init() { NSApplication.shared.setActivationPolicy(.prohibited) }

    @Test func sameWindowDifferentComposition() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("Japan")
        let destination = try scratch.folder("Prints")
        let controller = MainWindowController(urls: [folder, destination], split: [destination])
        let w = try #require(controller.window)
        defer { w.orderOut(nil) }
        w.setContentSize(NSSize(width: 1200, height: 750))
        controller.showPlaces = true
        controller.showShelf = false
        controller.showInformation = false
        controller.rebuildPanels()
        let tab = controller.tab, first = tab.primary, second = try #require(tab.secondary)
        func layout() {
            Theme.lookChanged()
            w.layoutIfNeeded()
            controller.root.layoutSubtreeIfNeeded()
        }
        layout()
        #expect(DesignStyle.current == .glass)
        #expect(controller.sidebar.frame.width == 210)
        #expect(controller.sidebarSurface.frame == CGRect(x: 8, y: 8, width: 194, height: 734))
        #expect(!controller.toolbar.pathBar.isHidden)
        #expect(controller.toolbar.pathBar.frame.height == 51)
        #expect(controller.tabBar.frame.height == 35)
        #expect(first.frame.width == 485)
        #expect(second.frame.minX == 494)
        #expect(first.convert(first.bounds, to: controller.root).minY == 148)
        #expect(first.layer?.cornerRadius == 15)
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("design/Example.theme.json")
        let data = try DesignThemeLibrary.read(example)
        let saved = Settings.shared.appearancePreferences
        Settings.shared.appearancePreferences = try DesignThemeLibrary.importing(data, into: saved)
        layout()
        #expect(controller.tab === tab && tab.primary === first && tab.secondary === second)
        #expect(controller.toolbar.pathBar.isHidden)
        #expect(controller.sidebar.frame.width == 184)
        #expect(controller.sidebarSurface.layer?.backgroundFilters?.count == 1 || DesignStyle.opaque)
        #expect(second.frame.minX - first.frame.maxX == 1)
        #expect(DesignStyle.symbol("go-previous", "chevron.left") == "arrow.left")
        #expect(Motion.fade == 0.09)
        #expect(Motion.fold == 0.16)
        #expect(Tokens.Radius.card == 4 && Tokens.Space.m == 10)
        #expect(first.layer?.cornerRadius == 2)
        #expect(controller.navigator.compactPicker.isHidden)
        Settings.shared.appearancePreferences = saved
        layout()
        #expect(controller.sidebar.frame.width == 210)
        #expect(first.frame.width == 485)
        #expect(first.layer?.cornerRadius == 15)
        #expect(!controller.toolbar.pathBar.isHidden)
        #expect(controller.sidebarSurface.layer?.backgroundFilters == nil)
    }
}

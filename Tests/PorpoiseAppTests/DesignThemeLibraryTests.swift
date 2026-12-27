import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@Suite(.serialized) struct DesignThemeLibraryTests {
    @Test func firstEditForksGlassAndPreservesBothVariants() throws {
        let start = AppearancePreferences()
        let glass = try #require(start.designTheme)
        let edited = try DesignThemeLibrary.editing(start) {
            $0.metrics["paneRadius"] = 4
            $0.setColor(.accent, ThemeColor(22, 120, 88), dark: true)
        }
        let copy = try #require(edited.designTheme)
        #expect(copy.name != glass.name && copy.light == glass.light)
        #expect(copy.metric("paneRadius") == 4 && copy.palette(dark: true)[.accent] == ThemeColor(22, 120, 88))
        #expect(try DesignTheme.decode(copy.encoded()) == copy)
        let changed = try DesignThemeLibrary.editing(edited) { $0.options["rows"] = "striped" }
        #expect(changed.designThemes.count == 1 && changed.designTheme?.options["rows"] == "striped")
        #expect(start.designTheme == glass && start.designThemes.isEmpty)
        #expect(throws: Error.self) { try DesignThemeLibrary.editing(changed) { $0.name = "gLaSs" } }
    }

    @Test func resolvedImportAndDuplicateNeverOverwriteAnExistingDesign() throws {
        let base = try DesignThemeLibrary.adding(.glass, to: AppearancePreferences(), name: "Studio")
        let data = Data(#"{"version":2,"name":"Print","extends":"Studio","options":{"tabs":"underline"}}"#.utf8)
        let imported = try DesignThemeLibrary.importing(data, into: base)
        let child = try #require(imported.designTheme)
        #expect(child.options["tabs"] == "underline" && child.metrics == base.designTheme?.metrics)
        let next = try DesignThemeLibrary.importing(data, into: imported)
        #expect(next.designThemes.count == 3 && next.themeName == "Print Copy")
        #expect(next.designThemes[1] == child)
        #expect(try DesignTheme.decode(child.encoded()) == child)
        #expect(throws: Error.self) { try DesignThemeLibrary.importing(data, into: AppearancePreferences()) }
        #expect(throws: Error.self) { try DesignThemeLibrary.adding(child, to: imported, name: "PRINT") }
        let classic = try DesignThemeLibrary.importing(Data(#"{"version":2,"name":"Classic","extends":"Glass"}"#.utf8), into: base)
        #expect(classic.themeName == "Classic Copy")
        #expect(throws: Error.self) { try DesignThemeLibrary.editing(imported) { $0.name = "Classic" } }
    }

    @Test func legacyImportsStillWorkAndVersionedFilesCannotDowngradeToPalettes() throws {
        let prefs = AppearancePreferences()
        let data = try AppearanceTheme.builtIns[0].encoded()
        let legacy = try DesignThemeLibrary.importing(data, into: prefs)
        #expect(legacy.customTheme == AppearanceTheme.builtIns[0] && legacy.themeName == "Custom")
        let kde = try DesignThemeLibrary.importing(Data("[Colors:Window]\nBackgroundNormal=4,6,9".utf8), kdeName: "Sample", into: prefs)
        #expect(kde.customTheme?[.windowBackground] == ThemeColor(4, 6, 9))
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["version"] = 100
        let newer = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: Error.self) { try DesignThemeLibrary.importing(newer, into: prefs) }
        #expect(throws: Error.self) { try DesignThemeLibrary.importing(JSONEncoder().encode(prefs), into: prefs) }
    }

    @Test func boundedReadsRejectLargeAndNonRegularFiles() throws {
        let scratch = try Scratch()
        let theme = try scratch.file("theme.json", "{}")
        #expect(try DesignThemeLibrary.read(theme) == Data("{}".utf8))
        let large = try scratch.file("large.json", size: DesignTheme.maxBytes + 1)
        #expect(throws: Error.self) { try DesignThemeLibrary.read(large) }
        #expect(throws: Error.self) { try DesignThemeLibrary.read(scratch.url) }
        let link = scratch.path("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: theme)
        #expect(throws: Error.self) { try DesignThemeLibrary.read(link) }
    }

    @Test(.isolatedSettings) @MainActor func previewsRenderEachVariantWithoutChangingTheSelectedTheme() throws {
        _ = NSApplication.shared
        let changed = try DesignThemeLibrary.editing(AppearancePreferences()) {
            $0.setColor(.viewBackground, ThemeColor(240, 245, 251), dark: false)
            $0.setColor(.viewBackground, ThemeColor(26, 42, 58), dark: true)
        }
        Settings.shared.appearancePreferences = changed
        let initial = Settings.shared.appearance
        for choice in AppearanceChoice.allCases {
            let card = ThemePreviewButton(choice: choice)
            card.frame = NSRect(x: 0, y: 0, width: 229, height: 113)
            let bitmap = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 229, pixelsHigh: 113, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            card.draw(card.bounds)
            // Sample the empty area of the preview's file pane on either side of the light/dark split.
            let left = try #require(bitmap.colorAt(x: 96, y: 53)?.usingColorSpace(.sRGB))
            let right = try #require(bitmap.colorAt(x: 198, y: 53)?.usingColorSpace(.sRGB))
            #expect((left.redComponent > 0.5) == (choice != .dark))
            #expect((right.redComponent > 0.5) == (choice == .light))
        }
        #expect(Settings.shared.appearance == initial && Settings.shared.appearancePreferences == changed)
    }

    @Test(.isolatedSettings) @MainActor func openFormFollowsSavedDesignsAndSwitchesLive() throws {
        _ = NSApplication.shared
        let form = FormBuilder()
        DesignThemeLibrary.designPicker(form)
        DesignThemeLibrary.controls(form)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let selector = try #require(
            descendants(form.view).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains(DesignTheme.glass.name) })
        #expect(selector.accessibilityLabel() == "Design")
        #expect(selector.itemTitles == ["Glass", "Classic"])
        #expect(selector.titleOfSelectedItem == "Glass")
        let styles = try #require(descendants(form.view).compactMap { $0 as? NSButton }.first { $0.title == "Show Component Styles" })
        styles.performClick(nil)
        let controls = try #require(descendants(form.view).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains("Frost") })
        #expect(!controls.isHiddenOrHasHiddenAncestor)
        selector.selectItem(withTitle: "Classic")
        _ = selector.sendAction(selector.action, to: selector.target)
        #expect(Settings.shared.appearancePreferences.usesSystemColors)
        #expect(styles.isHiddenOrHasHiddenAncestor && controls.isHiddenOrHasHiddenAncestor)
        let palette = try #require(
            descendants(form.view).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains("Dracula") })
        #expect(palette.accessibilityLabel() == "Palette")
        #expect(!palette.isHiddenOrHasHiddenAncestor && palette.titleOfSelectedItem == AppearanceTheme.systemName)
        palette.selectItem(withTitle: "Dracula")
        _ = palette.sendAction(palette.action, to: palette.target)
        #expect(Settings.shared.appearancePreferences.themeName == "Dracula" && selector.titleOfSelectedItem == "Classic")
        let saved = try DesignThemeLibrary.adding(.glass, to: Settings.shared.appearancePreferences, name: "Evening")
        Settings.shared.appearancePreferences = saved
        #expect(selector.titleOfSelectedItem == "Evening")
        for name in ["Classic", DesignTheme.glass.name, "Evening", "Classic"] {
            selector.selectItem(withTitle: name)
            _ = selector.sendAction(selector.action, to: selector.target)
            #expect(Settings.shared.appearancePreferences.themeName == (name == "Classic" ? "Dracula" : name))
            #expect(palette.isHiddenOrHasHiddenAncestor == (name != "Classic"))
            #expect(controls.isHiddenOrHasHiddenAncestor == (name == "Classic"))
        }
    }
}

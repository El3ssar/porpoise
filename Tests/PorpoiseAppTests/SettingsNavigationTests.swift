import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

@Suite(.serialized, .isolatedSettings) @MainActor struct SettingsNavigationTests {
    init() { _ = NSApplication.shared }

    @Test func sidebarAndToolbarUseTheSamePages() throws {
        let owner = SettingsWindowController(page: "Appearance")
        let window = try #require(owner.window)
        defer { window.close() }
        let controller = try #require(window.contentViewController as? NSTabViewController)
        let navigation = try #require(controller.tabView as? SettingsNavigation)
        let initialItems = controller.tabViewItems
        window.setContentSize(NSSize(width: 1200, height: 750))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.tabStyle == .unspecified && navigation.showsSidebar)
        #expect(navigation.pageButtons.map(\.title) == SettingsPages.all.map(\.title))
        #expect(navigation.pageButtons[1].state == .on)
        #expect(navigation.contentRect.minX == 229 && navigation.contentRect.width == 961)
        let page = try #require(initialItems[1].viewController?.view)
        #expect(page.convert(page.bounds, to: navigation).minX == navigation.contentRect.minX)
        navigation.pageButtons[4].performClick(nil)
        #expect(controller.selectedTabViewItemIndex == 4 && navigation.pageButtons[4].state == .on)
        #expect(Settings.store.string(forKey: SettingsWindowController.lastPageKey) == "Files")

        let toolbar = try DesignThemeLibrary.editing(Settings.shared.appearancePreferences) { $0.options["settingsNavigation"] = "toolbar" }
        Settings.shared.appearancePreferences = toolbar
        Theme.lookChanged()
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.tabStyle == .toolbar && !navigation.usesSidebar)
        #expect(controller.selectedTabViewItemIndex == 4)
        #expect(controller.tabViewItems[1].viewController?.view === page)
        #expect(navigation.pageButtons.allSatisfy { $0.isHiddenOrHasHiddenAncestor })
        Settings.shared.updateAppearance { $0.themeName = DesignTheme.glass.name }
        Theme.lookChanged()
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.tabStyle == .unspecified && navigation.showsSidebar)
        #expect(controller.selectedTabViewItemIndex == 4 && navigation.pageButtons[4].state == .on)
        owner.show(page: "Shortcuts")
        #expect(navigation.pageButtons[6].state == .on)
    }

    @Test func groupedFormsReflowWithoutReplacingTheBoundControl() throws {
        var checked = false
        let form = FormBuilder()
        form.section("Test")
        form.check("Toggle", checked) { checked = $0 }
        form.help("What the toggle does")
        let usage = OfflineUsageView()
        let original = usage.edgeInsets
        form.wide(usage)
        let row = try #require(form.stack.arrangedSubviews[1] as? NSStackView)
        let button = try #require(row.arrangedSubviews.last as? SettingsCheckButton)
        let document = SettingsFormDocument(form: form)
        document.setFrameSize(NSSize(width: 961, height: 600))
        #expect(document.groupedRows && button.showsSwitch)
        #expect(usage.edgeInsets.left == row.edgeInsets.left && usage.edgeInsets.left > 0)
        #expect(usage.edgeInsets.right == row.edgeInsets.right)
        #expect(button.toolTip == "What the toggle does")
        button.performClick(nil)
        #expect(checked)
        let columns = try DesignThemeLibrary.editing(Settings.shared.appearancePreferences) { $0.options["settingsForm"] = "columns" }
        Settings.shared.appearancePreferences = columns
        Theme.lookChanged()
        #expect(!document.groupedRows && !button.showsSwitch)
        #expect(usage.edgeInsets.left == original.left && usage.edgeInsets.right == original.right)
        #expect(button.state == .on && row.arrangedSubviews.last === button)
        button.performClick(nil)
        #expect(!checked)
    }

    @Test func compactWindowOffersEveryPageWithoutOverlappingForms() throws {
        let owner = SettingsWindowController(page: "General")
        let window = try #require(owner.window)
        defer { window.close() }
        let controller = try #require(window.contentViewController as? NSTabViewController)
        let navigation = try #require(controller.tabView as? SettingsNavigation)
        window.setContentSize(window.contentMinSize)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(!navigation.showsSidebar && navigation.usesSidebar)
        #expect(navigation.contentRect.width >= window.contentMinSize.width)
        #expect(navigation.pageButtons.allSatisfy { $0.isHiddenOrHasHiddenAncestor })
        let titles = SettingsPages.all.map(\.title)
        let picker = try #require(navigation.subviews.flatMap(\.subviews).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles == titles })
        #expect(!picker.isHiddenOrHasHiddenAncestor)
        picker.selectItem(at: 7)
        _ = picker.sendAction(picker.action, to: picker.target)
        #expect(controller.selectedTabViewItemIndex == 7)
    }
}

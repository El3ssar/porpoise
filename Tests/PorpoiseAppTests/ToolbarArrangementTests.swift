import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

@Suite(.serialized, .isolatedSettings) @MainActor struct ToolbarArrangementTests {
    init() { _ = NSApplication.shared }

    @Test func referenceCommandGroupsAt1200Points() {
        let start: CGFloat = 211
        let plan = ToolbarArrangement(bounds: CGRect(x: 0, y: 0, width: 1200 - start, height: 62), leading: 12, height: 36, gutter: 8)
        #expect(plan.groups.map { $0.minX + start } == [226, 464, 602, 740])
        #expect(plan.groups.map { $0.width } == [116, 116, 116, 152])
        #expect(plan.search.offsetBy(dx: start, dy: 0) == CGRect(x: 939, y: 13, width: 241, height: 36))
        #expect(plan.title.minX + start == 360)
    }

    @Test func smallAndLargeWindowsKeepControlsInBounds() {
        for width in stride(from: 280, through: 1550, by: 7) {
            for gap in [0, 8, 24] {
                let plan = ToolbarArrangement(
                    bounds: CGRect(x: 0, y: 0, width: CGFloat(width), height: 62), leading: 12, height: 36, gutter: CGFloat(gap))
                let all = plan.groups + [plan.search]
                #expect(zip(all, all.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 0.001 })
                #expect(plan.search.width >= 30 && plan.search.maxX <= CGFloat(width))
                #expect(plan.title.maxX <= plan.groups[1].minX || plan.condensed)
            }
        }
    }

    @Test func navigationMovesWithoutReplacingTheFields() {
        Settings.shared.updateAppearance { $0.themeName = DesignTheme.glass.name }
        let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 989, height: 62))
        let nav = BreadcrumbView()
        toolbar.navigatorViews = [nav]
        toolbar.pathBar.frame = CGRect(x: 0, y: 0, width: 979, height: 51)
        toolbar.layoutSubtreeIfNeeded()
        toolbar.pathBar.layoutSubtreeIfNeeded()
        #expect(nav.isDescendant(of: toolbar.pathBar) && nav.frame.width > 300)
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        Theme.lookChanged()
        toolbar.layoutSubtreeIfNeeded()
        #expect(nav.isDescendant(of: toolbar) && nav.frame.width > 100)
    }
}

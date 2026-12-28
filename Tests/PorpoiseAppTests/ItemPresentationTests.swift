import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@Suite(.serialized, .isolatedSettings) @MainActor struct ItemPresentationTests {
    init() { _ = NSApplication.shared }

    private func list(_ scratch: Scratch) -> ItemListView {
        let model = DirectoryModel(location: scratch.url, prefetchFolders: false)
        model.searchResults = ["Cedar.png", "Fuji.png"].map {
            FileItem(url: scratch.url.appendingPathComponent($0), name: $0, isDirectory: false)
        }
        model.props.mode = .details
        let view = ItemListView(model: model)
        view.frame.size = CGSize(width: 979, height: 500)
        view.computeLayout()
        return view
    }

    @Test func defaultAndSplitGeometryMatchReference() throws {
        let scratch = try Scratch()
        let view = list(scratch)
        #expect(view.frames[0] == CGRect(x: 8, y: 0, width: 963, height: 35))
        #expect(view.detailsRoles == [.name, .modificationTime, .type, .size])
        #expect(view.iconRect(0).minX == 22)
        #expect(view.nameTextRect(0).minX == 59)
        #expect(ItemListView.headerHeight == 33)
        #expect(StatusBarView.height == 35)
        view.layoutWidthOverride = 485
        #expect(view.frames[0] == CGRect(x: 8, y: 0, width: 469, height: 27))
        #expect(view.detailsRoles == [.name, .modificationTime, .size])
        #expect(view.nameTextRect(0).minX == 55)
        #expect(view.index(at: CGPoint(x: 60, y: 40)) == 1)
    }

    @Test func switchingAnOpenListChangesCompositionWithoutChangingTheModel() throws {
        let scratch = try Scratch()
        let view = list(scratch)
        let props = view.model.props
        let alternate = try DesignTheme.decode(
            Data(
                #"""
                {"version":2,"name":"Outline test","extends":"Glass",
                 "metrics":{"rowHeight":42,"rowInset":20,"gutter":12,"statusHeight":39},
                 "options":{"detailColumns":"standard","rows":"striped","selection":"outline"}}
                """#.utf8))
        Settings.shared.updateAppearance {
            $0.designThemes = [alternate]; $0.themeName = alternate.name
        }
        #expect(view.presentation.striped && view.presentation.outline)
        #expect(view.frames[0].height == 42 && view.frames[0].minX == 12)
        #expect(view.detailsRoles == [.name, .size, .modificationTime])
        #expect(view.iconRect(0).minX == 32)
        #expect(view.index(at: CGPoint(x: 64, y: 40)) == 0)
        #expect(StatusBarView.height == 39)
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        #expect(!view.presentation.styled && view.frames[0].minX == 20)
        #expect(StatusBarView.height == 28)
        Settings.shared.updateAppearance { $0.themeName = DesignTheme.glass.name }
        #expect(view.frames[0].height == 35 && view.frames[0].minX == 8)
        #expect(view.index(at: CGPoint(x: 64, y: 40)) == 1)
        #expect(view.model.props == props)
    }

    @Test func explicitColumnsAndZoomSurviveNarrowPanes() throws {
        let scratch = try Scratch()
        let view = list(scratch)
        view.model.props.setRoles([.type, .creationTime], for: .details)
        view.model.props.setIconSize(64, for: .details)
        view.layoutWidthOverride = 210
        #expect(view.detailsRoles == [.name, .type, .creationTime])
        #expect(view.iconRect(1).width == 64)
        #expect(view.frames[1].height >= 64)
        #expect(view.nameTextRect(1).width > 0)
    }
}

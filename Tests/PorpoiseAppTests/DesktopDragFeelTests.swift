import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

/// A dragged group squashes against the desktop's walls instead of stopping, and icons dragged off the desktop leave
/// holes (their names fading) until the drag ends, instead of jumping home.
@MainActor @Suite(.serialized, .isolatedSettings) struct DesktopDragFeelTests {
    init() { _ = NSApplication.shared }

    private typealias Cell = DesktopGroupFit.Cell
    private func cells(_ pairs: [(Int, Int)]) -> [Cell] { pairs.map { Cell(column: $0.0, row: $0.1) } }

    /// The invariants every placement keeps: the lead under the pointer, one cell each, all inside the grid.
    private func check(_ placed: [Cell], lead: Int, target: Cell, columns: Int, rows: Int, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(placed[lead] == target, sourceLocation: sourceLocation)
        #expect(Set(placed).count == placed.count, sourceLocation: sourceLocation)
        #expect(placed.allSatisfy { $0.column >= 0 && $0.column < columns && $0.row >= 0 && $0.row < rows }, sourceLocation: sourceLocation)
    }

    @Test func awayFromTheWallsTheGroupKeepsItsShapeExactly() {
        let group = cells([(2, 1), (3, 2), (4, 1)])
        let placed = DesktopGroupFit.place(cells: group, lead: 0, target: Cell(column: 4, row: 3), columns: 10, rows: 6, visibleRows: 6)
        #expect(placed == cells([(4, 3), (5, 4), (6, 3)]))
    }

    @Test func aRowPushedIntoEachWallBendsAlongItAndTheLeadStaysUnderThePointer() {
        let row = cells([(3, 2), (4, 2), (5, 2), (6, 2)])  // a solid row: the case that used to stop dead
        // Right wall: lead (the first) pushed so the others would leave on the right.
        var placed = DesktopGroupFit.place(cells: row, lead: 0, target: Cell(column: 8, row: 2), columns: 10, rows: 6, visibleRows: 6)
        check(placed, lead: 0, target: Cell(column: 8, row: 2), columns: 10, rows: 6)
        #expect(placed[1] == Cell(column: 9, row: 2))
        #expect(placed[2].column == 9 && placed[3].column == 9)  // along the wall, nearest first
        // Left wall, lead last.
        placed = DesktopGroupFit.place(cells: row, lead: 3, target: Cell(column: 1, row: 2), columns: 10, rows: 6, visibleRows: 6)
        check(placed, lead: 3, target: Cell(column: 1, row: 2), columns: 10, rows: 6)
        #expect(placed[2] == Cell(column: 0, row: 2) && placed[0].column == 0 && placed[1].column == 0)
        // A column pushed into the top and bottom walls.
        let column = cells([(4, 1), (4, 2), (4, 3)])
        placed = DesktopGroupFit.place(cells: column, lead: 2, target: Cell(column: 4, row: 0), columns: 10, rows: 6, visibleRows: 6)
        check(placed, lead: 2, target: Cell(column: 4, row: 0), columns: 10, rows: 6)
        #expect(placed[0].row == 0 && placed[1].row == 0)
        placed = DesktopGroupFit.place(cells: column, lead: 0, target: Cell(column: 4, row: 5), columns: 10, rows: 6, visibleRows: 6)
        check(placed, lead: 0, target: Cell(column: 4, row: 5), columns: 10, rows: 6)
        #expect(placed[1].row == 5 && placed[2].row == 5)
    }

    @Test func aRectangleSquashesIntoACornerAndPullingBackRestoresIt() {
        let block = cells([(2, 1), (3, 1), (2, 2), (3, 2)])
        let corner = Cell(column: 9, row: 5)
        let placed = DesktopGroupFit.place(cells: block, lead: 0, target: corner, columns: 10, rows: 6, visibleRows: 6)
        check(placed, lead: 0, target: corner, columns: 10, rows: 6)
        // Every icon stays right next to the corner: the group is squashed, not scattered.
        #expect(placed.allSatisfy { abs($0.column - 9) + abs($0.row - 5) <= 2 })
        // The placement depends only on where the pointer is: back away from the wall, the exact shape returns.
        let back = DesktopGroupFit.place(cells: block, lead: 0, target: Cell(column: 5, row: 2), columns: 10, rows: 6, visibleRows: 6)
        #expect(back == cells([(5, 2), (6, 2), (5, 3), (6, 3)]))
    }

    @Test func sparseDiagonalAndLShapedGroupsStayDistinctAndInside() {
        let shapes = [
            cells([(0, 0), (2, 2), (4, 4)]),  // diagonal
            cells([(1, 1), (1, 2), (1, 3), (2, 3), (3, 3)]),  // L
            cells([(0, 0), (7, 0), (0, 5), (7, 5)]),  // spread to the corners
        ]
        for group in shapes {
            for target in [
                Cell(column: 0, row: 0), Cell(column: 9, row: 0), Cell(column: 0, row: 5), Cell(column: 9, row: 5), Cell(column: 5, row: 3),
            ] {
                for lead in group.indices {
                    let placed = DesktopGroupFit.place(cells: group, lead: lead, target: target, columns: 10, rows: 6, visibleRows: 6)
                    check(placed, lead: lead, target: target, columns: 10, rows: 6)
                    #expect(placed.count == group.count)
                }
            }
        }
    }

    @Test func manyIconsOnAShortGridStillFitOneEach() {
        // 200 icons on a 3-row, 12-column screen: the grid has more rows than fit (rows grow to hold them all).
        let rows = 17, all = (0..<200).map { Cell(column: $0 / rows, row: $0 % rows) }
        let placed = DesktopGroupFit.place(cells: all, lead: 0, target: Cell(column: 11, row: 2), columns: 12, rows: rows, visibleRows: 3)
        check(placed, lead: 0, target: Cell(column: 11, row: 2), columns: 12, rows: rows)
        #expect(placed.count == 200)
    }

    @Test func withSnapToGridOffIconsPushedPastTheEdgeSquashWithoutCoveringEachOther() async throws {
        let scratch = try Scratch()
        let names = ["a", "b", "c", "d"]
        let urls = try names.map { try scratch.file("\($0).txt", $0) }
        let controller = makeDesktop(scratch.url)
        defer { controller.close() }
        try #require(await eventually { controller.model?.rows.count == 4 })
        let grid = try #require(controller.grids.first)
        grid.window?.contentView?.layoutSubtreeIfNeeded(); grid.relayout()
        controller.setSnapToGrid(false)
        let previous = DropTargetPolicy.heldModifiers
        DropTargetPolicy.heldModifiers = { [] }
        defer { DropTargetPolicy.heldModifiers = previous; DropTargetPolicy.dragEnded(); grid.dragAnchor = nil }
        let first = try #require(grid.model.index(of: urls[0]))
        let before = grid.baseFrames
        grid.model.selection = Set(urls)
        grid.dragAnchor = urls[0]
        grid.mouseDownPoint = NSPoint(x: before[first].midX, y: before[first].midY)
        // Held by the first icon and pushed to the bottom left, far enough that the rest would leave the desktop.
        let spot = NSPoint(x: 40, y: grid.visibleHeight - 40)
        let drag = FakeDrag(urls, mask: [.move, .generic], at: grid.convert(spot, to: nil), source: grid)
        #expect(grid.performDragOperation(drag))
        grid.relayout()
        let bounds = NSRect(x: 0, y: 0, width: grid.visibleWidth, height: grid.visibleHeight)
        let frames = try urls.map { try grid.baseFrames[#require(grid.model.index(of: $0))] }
        #expect(frames.allSatisfy { bounds.contains($0) })
        for (i, one) in frames.enumerated() {
            for other in frames[(i + 1)...] { #expect(!one.insetBy(dx: 8, dy: 8).intersects(other.insetBy(dx: 8, dy: 8))) }
        }
    }

    // MARK: Lifting off the desktop

    private func makeDesktop(_ location: URL) -> DesktopWindowController {
        let controller = DesktopWindowController(
            location: location, displays: { [DesktopDisplay(id: 11, frame: NSRect(x: 0, y: 0, width: 640, height: 480))] },
            volumes: { [] }, revealDesktop: {})
        controller.start()
        return controller
    }

    private struct Fixture {
        let controller: DesktopWindowController, grid: DesktopGridView, a: URL, b: URL, folder: URL, scratch: Scratch
        func center(_ slot: Int) -> NSPoint { let f = grid.geometry.frame(for: slot); return NSPoint(x: f.midX, y: f.midY) }
        func index(_ url: URL) throws -> Int { try #require(grid.model.index(of: url)) }
    }

    private func fixture() async throws -> Fixture {
        DesktopDrag.droppedOnGrid = false
        DesktopDrag.picturesHidden = false
        let scratch = try Scratch()
        let a = try scratch.file("a.txt", "a"), b = try scratch.file("b.txt", "b"), folder = try scratch.folder("Folder")
        let controller = makeDesktop(scratch.url)
        try #require(await eventually { controller.model?.rows.count == 3 })
        let grid = try #require(controller.grids.first)
        grid.window?.contentView?.layoutSubtreeIfNeeded(); grid.relayout()
        grid.model.selection = [a, b]
        grid.dragAnchor = a
        return Fixture(controller: controller, grid: grid, a: a, b: b, folder: folder, scratch: scratch)
    }

    private func withPlainKeys(_ body: () async throws -> Void) async rethrows {
        let previous = DropTargetPolicy.heldModifiers
        DropTargetPolicy.heldModifiers = { [] }
        defer { DropTargetPolicy.heldModifiers = previous; DropTargetPolicy.dragEnded() }
        try await body()
    }

    private func endDrag(_ operation: NSDragOperation) {
        NotificationCenter.default.post(name: DesktopDrag.ended, object: operation.rawValue)
    }

    @Test func leavingTheDesktopLeavesHolesInsteadOfBringingTheIconsHome() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            let rows = f.grid.geometry.rows
            let drag = FakeDrag([f.a, f.b], mask: [.move, .generic], at: f.grid.convert(f.center(2 * rows + 1), to: nil), source: f.grid)
            #expect(f.grid.draggingUpdated(drag) == .move)
            f.grid.draggingExited(drag)  // onto the Dock
            #expect(f.grid.lifted == [f.a, f.b])
            #expect(try f.grid.hiddenItems == [f.index(f.a), f.index(f.b)])
            // Nothing is drawn or hit at home: their places are holes, not the icons back.
            let home = try f.grid.baseFrames[f.index(f.a)]
            #expect(f.grid.index(at: NSPoint(x: home.midX, y: home.midY)) == nil)
            #expect(drag.pictureChanges == 2)  // hidden over the desktop, back (named-less pictures) off it
            // Back onto the desktop: the icons are where the pointer holds them again, not flying in from home.
            #expect(f.grid.draggingUpdated(drag) == .move)
            #expect(f.grid.lifted.isEmpty && f.grid.hiddenItems.isEmpty)
            #expect(try f.grid.frames[f.index(f.a)] == f.grid.geometry.frame(for: 2 * rows + 1))
            f.grid.draggingExited(drag)
            // Cancelled: they come home.
            endDrag([])
            #expect(f.grid.lifted.isEmpty && f.grid.hiddenItems.isEmpty)
        }
    }

    @Test func aCopyLeavesTheOriginalsAtHome() async throws {
        let f = try await fixture()
        defer { f.controller.close() }
        let previous = DropTargetPolicy.heldModifiers
        DropTargetPolicy.heldModifiers = { .option }
        defer { DropTargetPolicy.heldModifiers = previous; DropTargetPolicy.dragEnded() }
        let drag = FakeDrag([f.a, f.b], mask: [.copy, .move, .generic], at: f.grid.convert(f.center(5), to: nil), source: f.grid)
        _ = f.grid.draggingUpdated(drag)
        f.grid.draggingExited(drag)
        #expect(f.grid.lifted.isEmpty && f.grid.hiddenItems.isEmpty)
    }

    @Test func eachWayADragEndsDecidesWhetherTheIconsComeBack() async throws {
        try await withPlainKeys {
            // Porpoise's own drops report .generic (they may ask move or copy): held, like a move.
            for (operation, comesBack) in [
                (NSDragOperation(), true), (.copy, true), (.link, true), (.generic, false), (.move, false), (.delete, false),
            ] {
                let f = try await fixture()
                defer { f.controller.close() }
                f.grid.liftHold = 0.2
                let drag = FakeDrag([f.a], mask: [.move, .generic], at: f.grid.convert(f.center(4), to: nil), source: f.grid)
                _ = f.grid.draggingUpdated(drag)
                f.grid.draggingExited(drag)
                #expect(f.grid.lifted == [f.a])
                endDrag(operation)
                #expect(f.grid.lifted.isEmpty == comesBack, "\(operation)")
                if !comesBack {
                    // Moved or trashed but still listed after the hold (a failed eject or move): back home.
                    #expect(await eventually(3) { f.grid.lifted.isEmpty })
                }
            }
        }
    }

    @Test func aDropOnTheDesktopBringsBackWhatAnotherDisplayLifted() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            let drag = FakeDrag([f.a], mask: [.move, .generic], at: f.grid.convert(f.center(4), to: nil), source: f.grid)
            _ = f.grid.draggingUpdated(drag)
            f.grid.draggingExited(drag)
            #expect(!f.grid.lifted.isEmpty)
            DesktopDrag.droppedOnGrid = true  // dropped on another display's desktop
            defer { DesktopDrag.droppedOnGrid = false }
            endDrag(.move)
            #expect(f.grid.lifted.isEmpty)
        }
    }

    @Test func movedFilesTakeTheirHolesWithThem() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            f.grid.liftHold = 100  // only the listing may clear the hole here
            let drag = FakeDrag([f.a], mask: [.move, .generic], at: f.grid.convert(f.center(4), to: nil), source: f.grid)
            _ = f.grid.draggingUpdated(drag)
            f.grid.draggingExited(drag)
            endDrag(.move)
            try FileManager.default.removeItem(at: f.a)  // the scratch file was moved away
            f.grid.model.reload()
            #expect(await eventually { f.grid.model.rows.count == 2 && f.grid.lifted.isEmpty && f.grid.hiddenItems.isEmpty })
        }
    }

    @Test func liftedIconsAreNotSelectedWhileInvisibleAndAreAgainWhenTheyComeBack() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            let drag = FakeDrag([f.a, f.b], mask: [.move, .generic], at: f.grid.convert(f.center(4), to: nil), source: f.grid)
            _ = f.grid.draggingUpdated(drag)
            f.grid.draggingExited(drag)
            #expect(f.grid.model.selection.isEmpty)
            _ = f.grid.draggingUpdated(drag)  // back over the desktop
            #expect(f.grid.model.selection == [f.a, f.b])
            f.grid.draggingExited(drag)
            endDrag([])  // cancelled: home, and selected as before
            #expect(f.grid.model.selection == [f.a, f.b] && f.grid.lifted.isEmpty)
        }
    }

    @Test func aDiskDraggedOffTheDesktopLiftsTooAndAFailedEjectBringsItBack() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            f.grid.liftHold = 0.2
            f.grid.draggingVolumes = .ejectable  // as for a USB drive: copy, link or eject only
            defer { f.grid.draggingVolumes = .none }
            let drag = FakeDrag([f.a], mask: [.copy, .link], at: f.grid.convert(f.center(4), to: nil), source: f.grid)
            _ = f.grid.draggingUpdated(drag)
            f.grid.draggingExited(drag)  // onto the Dock, towards the Trash
            #expect(f.grid.lifted == [f.a])
            endDrag(.delete)  // dropped on the Trash; the disk stayed mounted
            #expect(!f.grid.lifted.isEmpty)
            #expect(await eventually(3) { f.grid.lifted.isEmpty })
        }
    }

    @Test func snapToGridOffKeepsDropsOnTheScrolledPartOfTheDesktop() async throws {
        let scratch = try Scratch()
        for n in 0..<40 { _ = try scratch.file(String(format: "file %02d.txt", n)) }
        let controller = makeDesktop(scratch.url)
        defer { controller.close() }
        try #require(await eventually { controller.model?.rows.count == 40 })
        let grid = try #require(controller.grids.first)
        grid.window?.contentView?.layoutSubtreeIfNeeded(); grid.relayout()
        controller.setSnapToGrid(false)
        try #require(grid.geometry.contentSize.height > grid.visibleHeight)  // more icons than one screen holds
        grid.scroll(NSPoint(x: 0, y: grid.geometry.contentSize.height - grid.visibleHeight))
        let shown = grid.visibleRect
        try #require(shown.minY > 0)
        let previous = DropTargetPolicy.heldModifiers
        DropTargetPolicy.heldModifiers = { [] }
        defer { DropTargetPolicy.heldModifiers = previous; DropTargetPolicy.dragEnded(); grid.dragAnchor = nil }
        let visible = Array(grid.baseFrames.indices.filter { shown.contains(grid.baseFrames[$0]) }.prefix(2))
        try #require(visible.count == 2)
        let moving = visible.map { grid.model.rows[$0].item.url }
        grid.model.selection = Set(moving)
        grid.dragAnchor = moving[0]
        let lead = grid.baseFrames[visible[0]]
        grid.mouseDownPoint = NSPoint(x: lead.midX, y: lead.midY)
        let drag = FakeDrag(
            moving, mask: [.move, .generic], at: grid.convert(NSPoint(x: shown.midX, y: shown.midY), to: nil), source: grid)
        #expect(grid.performDragOperation(drag))
        grid.relayout()
        for url in moving { #expect(try shown.contains(grid.baseFrames[#require(grid.model.index(of: url))])) }
    }

    @Test func aClickOrClosingTheDesktopNeverLeavesHoles() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            let drag = FakeDrag([f.a], mask: [.move, .generic], at: f.grid.convert(f.center(4), to: nil), source: f.grid)
            _ = f.grid.draggingUpdated(drag)
            f.grid.draggingExited(drag)
            #expect(!f.grid.lifted.isEmpty)
            f.grid.stopPresentation()
            #expect(f.grid.lifted.isEmpty && f.grid.hiddenItems.isEmpty)
        }
    }

    @Test func overADesktopFolderAMoveLiftsTheIconsSoTheFolderTakesThem() async throws {
        try await withPlainKeys {
            let f = try await fixture()
            defer { f.controller.close() }
            let folder = try f.grid.baseFrames[f.index(f.folder)]
            let drag = FakeDrag(
                [f.a, f.b], mask: [.move, .generic], at: f.grid.convert(NSPoint(x: folder.midX, y: folder.midY), to: nil), source: f.grid)
            _ = f.grid.draggingUpdated(drag)
            #expect(try f.grid.dropTargetIndex == f.index(f.folder))
            #expect(f.grid.lifted == [f.a, f.b])
            #expect(try f.grid.hiddenItems == [f.index(f.a), f.index(f.b)])
            f.grid.draggingExited(drag)
            endDrag([])
        }
    }
}

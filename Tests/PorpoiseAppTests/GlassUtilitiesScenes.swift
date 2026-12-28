import AppKit
import PorpoiseServices
import PorpoiseTestSupport
import Testing

@testable import Porpoise

/// Real scans, digest verification, duplicate review controls and local text comparison.
@MainActor func captureUtilities(_ dark: Bool) async throws {
    try #require(Settings.isTesting)
    let scratch = try Scratch("glassUtilities", physical: true)
    let size = NSSize(width: 1200, height: 750)
    func scan(_ controller: DiskUtilityWindow, scene: Int, count: Int) async throws {
        let w = try #require(controller.window)
        defer { w.close() }
        w.setContentSize(size)
        try #require(await eventually { !controller.busy })
        try #require(controller.errors.isEmpty)
        try #require(controller.rows.count == count)
        w.layoutIfNeeded()
        if scene == 27 {
            let hash = try #require(controller.table.tableColumns.last)
            try #require(hash.width >= 500)
            let path = try #require(controller.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
            #expect(path.textField?.stringValue == "Pictures/Japan/Cedar.png")
            #expect(path.textField?.toolTip == controller.rows[0][0])
        }
        if scene == 28 {
            for row in [1, 3, 5] {
                let box = try #require(controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSButton)
                box.performClick(nil)
                try #require(box.state == .on)
            }
        } else {
            controller.table.selectRowIndexes([scene == 26 ? 0 : 3], byExtendingSelection: false)
        }
        try GlassCapture.save(w, scene: scene, dark: dark)
    }
    let pictures = try scratch.folder("Studio SSD/Pictures")
    for (name, mb) in [("Japan", 48), ("Fieldwork", 24), ("Prints", 12), ("References", 8), ("Sketches", 5), ("Proofs", 3)] {
        try scratch.file("Studio SSD/Pictures/\(name)/Collection.tif", size: mb * 1_000_000)
    }
    try await scan(DiskUsageWindow(roots: [pictures]), scene: 26, count: 6)

    let checksums = try scratch.folder("Gallery/Pictures")
    for (i, file) in [
        "Cedar.png", "Coast.png", "Dusk.png", "Fuji.png", "Moon.png", "Palette.ase", "Print notes.md", "Series.pdf", "Specs.txt", "Textures.zip",
        "Valley.png",
    ].enumerated() {
        try scratch.file("Gallery/Pictures/Japan/" + file, String(i))
    }
    try await scan(ChecksumWindow(roots: [checksums]), scene: 27, count: 11)

    let copies = try scratch.folder("Review/Pictures")
    for (photo, size) in [("Fuji", 84), ("Coast", 72), ("Valley", 91), ("Dusk", 65), ("Cedar", 62)] {
        for folder in ["Japan", "Prints"] {
            try scratch.file("Review/Pictures/\(folder)/\(photo).png", size: size * 100_000)
        }
    }
    try await scan(DuplicateWindow(roots: [copies]), scene: 28, count: 10)

    let notes = """
        # Japan  /  Print notes

        Series:     Mountain studies
        Edition:    01 of 25
        Paper:      Cotton rag
        Size:       30 × 40 cm
        Finish:     Matte

        ## Layout

        Border:     12 mm
        Bleed:      3 mm
        Profile:    Display P3

        ## Delivery

        - Include proof sheet
        - Sign on reverse
        - Ship flat
        """
    let revision = notes.replacingOccurrences(of: "30 × 40", with: "40 × 50").replacingOccurrences(of: "12 mm", with: "16 mm").replacingOccurrences(
        of: "flat", with: "in archival tube")
    let left = try scratch.file("Pictures/Japan/Print notes.md", notes)
    let right = try scratch.file("Pictures/Prints/Print notes.md", revision)
    let comparison = FileDiffWindow(left: left, right: right)
    let window = try #require(comparison.window)
    defer { window.close() }
    window.setContentSize(size)
    try #require(await eventually { comparison.displayedChanges == 3 })
    try GlassCapture.save(window, scene: 29, dark: dark)
}

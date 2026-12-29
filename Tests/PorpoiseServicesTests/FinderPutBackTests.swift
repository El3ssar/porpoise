import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

@Suite(.isolatedSettings) struct FinderPutBackTests {
    private func number(_ n: Int) -> Data {
        withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }
    }
    private func string(_ s: String) -> Data {
        number(s.utf16.count) + s.data(using: .utf16BigEndian)!
    }

    // Synthetic Bud1 file. No reads or writes to the user's Trash.
    private func database(_ folder: String, _ name: String, cycle: Bool = false) -> Data {
        var data = Data(count: 8196)
        func put(_ at: Int, _ value: Data) { data.replaceSubrange(at..<(at + value.count), with: value) }
        put(0, number(1) + Data("Bud1".utf8) + number(32) + number(2048))
        put(36, number(2) + number(0) + number(2048 | 5) + number(4096 | 12))
        put(36 + 8 + 1024, number(1) + Data([4]) + Data("DSDB".utf8) + number(0))
        put(2052, number(1))
        let item = string("cafe\u{301} 2.txt")
        var node = number(cycle ? 1 : 0) + number(cycle ? 0 : 3)
        node += item + Data("Ilocblob".utf8) + number(4) + number(0)
        node += item + Data("ptbLustr".utf8) + string(folder)
        node += item + Data("ptbNustr".utf8) + string(name)
        put(4100, node)
        return data
    }

    @Test func readsBothFieldsAndRejectsDamagedOrUnsafeRecords() {
        let wanted: Set<String> = ["café 2.txt"]
        let good = database("Sample/Docs", "café.txt")
        #expect(FinderPutBack.decode(good, wanted: wanted)["café 2.txt"]?.path == "/Sample/Docs/café.txt")
        #expect(FinderPutBack.decode(good, wanted: ["other"]).isEmpty)
        for data in [
            database("Docs/../Other", "x"), database("Docs", "a/b"), database("Docs", ".."), database("Docs", "a\0b"),
            database("Docs", "x", cycle: true), good.prefix(4140), Data(), Data(repeating: 255, count: 100),
        ] { #expect(FinderPutBack.decode(data, wanted: wanted).isEmpty) }
    }

    @Test func approvedDestinationRestoresOriginalNameAndKeepsExistingFile() throws {
        let scratch = try Scratch()
        let trash = try scratch.folder("trash")
        let folder = try scratch.folder("Docs")
        let item = try scratch.file("trash/café 2.txt", "incoming")
        let store = trash.appendingPathComponent(".DS_Store")
        try database(folder.path, "old.txt").write(to: store)
        let proposed = FinderPutBack.suggestions(for: [item], trash: trash)
        #expect(proposed[item]?.destination.path == folder.path + "/old.txt")
        let original = try scratch.file("Docs/old.txt", "keep")
        let controller = makeController(ScriptedUI())
        #expect(controller.restore([item], window: nil, approved: proposed).isEmpty)
        #expect(try String(contentsOf: original, encoding: .utf8) == "keep")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
        #expect(try files.contains { try String(contentsOf: $0, encoding: .utf8) == "incoming" })
    }

    @Test func replacedItemAndSymlinksAreNotTrusted() throws {
        let scratch = try Scratch()
        let trash = try scratch.folder("trash")
        let folder = try scratch.folder("Docs")
        let item = try scratch.file("trash/café 2.txt", "first")
        let store = trash.appendingPathComponent(".DS_Store")
        let fm = FileManager.default
        func match() -> FinderPutBack.Suggestion? { FinderPutBack.suggestions(for: [item], trash: trash)[item] }
        try database(folder.path, "a").write(to: store)
        let saved = try #require(match())
        let service = TrashService()
        service.record([(folder.appendingPathComponent("previous"), item)])
        #expect(service.originalLocation(of: item)?.lastPathComponent == "previous")
        try fm.moveItem(at: item, to: scratch.path("aside"))
        _ = try scratch.file("trash/café 2.txt", "second")
        #expect(!saved.stillValid(item))
        let ui = ScriptedUI()
        let controller = makeController(ui)
        #expect(controller.restore([item], window: nil, approved: [item: saved]).isEmpty)
        #expect(ui.errors.count == 1 && controller.undoStack.isEmpty)
        #expect(try String(contentsOf: item, encoding: .utf8) == "second")
        #expect(service.originalLocation(of: item) == nil)
        try database("/Library", "a").write(to: store)
        #expect(match() == nil)
        try fm.createSymbolicLink(at: scratch.path("alias"), withDestinationURL: folder)
        try database(scratch.path("alias").path, "a").write(to: store)
        #expect(match() == nil)
        try database(folder.path, "a").write(to: store)
        let real = scratch.path("metadata")
        try fm.moveItem(at: store, to: real)
        try fm.createSymbolicLink(at: store, withDestinationURL: real)
        #expect(match() == nil)
    }
}

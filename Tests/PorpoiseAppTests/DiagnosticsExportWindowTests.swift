import AppKit
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@Suite(.serialized) @MainActor struct DiagnosticsExportWindowTests {
    init() { _ = NSApplication.shared }

    @Test func showsExactlyWhatItSaves() throws {
        let store = DiagnosticStore()
        store.record(.transferFailed, failure: .notFound)
        store.record(.providerError, failure: .network)
        let window = DiagnosticsExportWindowController(export: try store.preview())
        defer { window.window?.close() }
        // Recorded after the window opened: neither shown nor saved.
        store.record(.helperFailed, failure: .unknown)
        #expect(window.textView.string == window.export.text)
        #expect(window.textView.string.contains("transfer.failed") && !window.textView.string.contains("helper.failed"))
        #expect(!window.textView.isEditable)
        let s = try Scratch()
        let file = s.path("Porpoise Diagnostics.json")
        try window.write(to: file)
        #expect(try Data(contentsOf: file) == window.export.data)
        // Replacing a file the save panel asked about.
        try Data("old".utf8).write(to: file)
        try window.write(to: file)
        #expect(try Data(contentsOf: file) == window.export.data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url.path) == [file.lastPathComponent])
    }

    @Test func refusesFoldersLinksAndNonlocalURLsBeforeChangingAnything() throws {
        let window = DiagnosticsExportWindowController(export: try DiagnosticStore().preview())
        defer { window.window?.close() }
        let s = try Scratch()
        let folder = try s.folder("folder.json")
        let original = try s.file("folder.json/keep", "preserve")
        let link = s.path("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        #expect(throws: (any Error).self) { try window.write(to: folder) }
        #expect(throws: (any Error).self) { try window.write(to: link) }
        let remote = try #require(URL(string: "file://remote-host" + original.path))
        #expect(throws: DiagnosticExport.Failure.localFileRequired) { try window.write(to: remote) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == original.path)
        #expect(try Data(contentsOf: original) == Data("preserve".utf8))
    }
}

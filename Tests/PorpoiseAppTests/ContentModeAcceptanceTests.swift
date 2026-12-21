#if M6_MODES
import AppKit
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct ContentModeAcceptanceTests {
    @Test func switchingModesReplacesResultsWithoutChangingQuery() async throws {
        _ = NSApplication.shared
        let scratch = try Scratch()
        try scratch.file("needle.txt", "other")
        try scratch.file("body.txt", "contains needle here")
        let pane = ViewContainer(url: scratch.url)
        try #require(await eventually { !pane.model.isLoading })
        pane.configureSearchForTesting = { runner in runner.usesIndex = false }
        pane.showSearch()
        defer { pane.closeSearch() }
        let bar = pane.searchBar
        #expect(!bar.contents)
        bar.field.stringValue = "needle"
        bar.fire()
        for contents in [false, true, false] {
            bar.contents = contents
            let expected = contents ? "body.txt" : "needle.txt"
            try #require(
                await eventually {
                    pane.model.isSearching && pane.statusBar.progress == nil && pane.model.rows.map(\.item.name) == [expected]
                })
            #expect(bar.field.stringValue == "needle")
        }
    }
}
#endif

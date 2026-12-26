import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

struct PaneSearchStateTests {
    private let a = URL(fileURLWithPath: "/sample/a")
    private let b = URL(fileURLWithPath: "/sample/b")
    private let c = URL(fileURLWithPath: "/sample/c")

    @Test func invalidationSupersedesSortingWithoutRetiringTheRunner() {
        var state = PaneSearchState()
        let generation = state.begin(restoring: nil, intent: 0)
        let sorting = state.version
        state.invalidateRows()
        #expect(state.version != sorting)
        #expect(state.version.generation == generation)
        let preparing = state.version
        state.cancel()
        #expect(state.version != preparing)
        #expect(state.version.generation != generation)
    }

    @Test func repeatedRefreshRestoresOnlyConfirmedHitsAndIndependentFocus() {
        var state = PaneSearchState()
        _ = state.begin(restoring: nil, intent: 1)
        state.remember(.init(urls: [a, b], current: c, anchor: b))
        let first = state.takeConfirmed(visible: [a], done: false)
        #expect(first == PaneSearchState.Selection(urls: [a]))

        // The mount changes again while b and the unselected focused row are still missing.
        state.remember(.init(urls: [a]))
        state.scrollAnchor = .init(key: "c", horizontal: true, offset: -3)
        let snapshot = state
        state.cancel()
        #expect(state.scrollAnchor == nil)
        _ = state.begin(restoring: snapshot, intent: 3)
        #expect(state.scrollAnchor == snapshot.scrollAnchor)
        let focus = state.takeConfirmed(visible: [c], done: false)
        #expect(focus == PaneSearchState.Selection(current: c))
        let last = state.takeConfirmed(visible: [b, c], done: true)
        #expect(last == PaneSearchState.Selection(urls: [b], anchor: b))
        let late = state.takeConfirmed(visible: [a, b, c], done: true)
        #expect(late == nil)
    }

    @Test func newInputAndReplacementQueriesNeverRevivePendingHits() {
        var state = PaneSearchState()
        _ = state.begin(restoring: nil, intent: 7)
        state.remember(.init(urls: [a], current: b))
        state.scrollAnchor = .init(key: "b", horizontal: false, offset: 4)
        state.trackIntent(8)
        let unchanged = state.discardIfSuperseded(by: 8)
        #expect(!unchanged && state.scrollAnchor != nil)
        let clicked = state.discardIfSuperseded(by: 9)
        #expect(clicked && state.scrollAnchor == nil)
        let retired = state.takeConfirmed(visible: [a, b], done: false)
        #expect(retired == nil)

        state.remember(.init(urls: [c]))
        state.cancel()
        _ = state.begin(restoring: nil, intent: 10)
        let unrelated = state.takeConfirmed(visible: [c], done: true)
        #expect(unrelated == nil)
    }
}

#if DEBUG || PORPOISE_TEST_HOOKS
@MainActor @Suite(.serialized, .isolatedSettings) struct PaneSearchObserverTests {
    private func withSelectedHit(_ test: (ViewContainer, SearchRunner, FileItem) async throws -> Void) async throws {
        _ = NSApplication.shared
        let scratch = try Scratch("search-observer")
        defer { withExtendedLifetime(scratch) {} }
        let pane = ViewContainer(url: scratch.url)
        pane.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        defer { pane.closeSearch() }
        try #require(await eventually { !pane.model.isLoading })
        var source: SearchRunner?
        pane.configureSearchForTesting = {
            $0.usesIndex = false
            $0.usesSpotlight = false
            $0.folderTools = nil
            source = $0
        }
        pane.showSearch()
        pane.searchBar(pane.searchBar, search: "needle", everywhere: false, contents: true)
        try #require(await eventually { pane.model.isSearching && pane.statusBar.progress == nil })
        let runner = try #require(source)
        let item = FileItem(url: scratch.path("needle"), name: "needle", isDirectory: false)
        runner.update([item], true)
        try #require(await eventually { pane.model.rows.count == 1 })
        pane.model.currentURL = item.url
        pane.model.anchorURL = item.url
        pane.model.selection = [item.url]
        try await test(pane, runner, item)
    }

    @Test(arguments: [false, true])
    func closingDuringSelectionResetCannotRecreateHiddenSearch(submitting: Bool) async throws {
        try await withSelectedHit { pane, runner, _ in
            var starts = 0
            pane.configureSearchForTesting = { _ in starts += 1 }
            let original = pane.model.onSelectionChanged
            defer { pane.model.onSelectionChanged = original }
            pane.model.onSelectionChanged = { [weak pane] in
                original?()
                guard let pane, pane.model.selection.isEmpty else { return }
                pane.closeSearch()
            }
            if submitting {
                pane.searchBar(pane.searchBar, search: "replacement", everywhere: false, contents: true)
            } else {
                let invalidate = try #require(runner.onResultsInvalidated)
                invalidate()
            }
            #expect(pane.searchBar.isHidden && !pane.model.isSearching)
            #expect(starts == 0 && pane.statusBar.progress == nil)
        }
    }

    @Test func selectionObserverCanRetireTheQueryDuringRestoration() async throws {
        try await withSelectedHit { pane, runner, item in
            let invalidate = try #require(runner.onResultsInvalidated)
            invalidate()
            try #require(pane.model.selection.isEmpty)
            let generation = pane.searchGeneration
            let original = pane.model.onSelectionChanged
            defer { pane.model.onSelectionChanged = original }
            pane.model.onSelectionChanged = { [weak pane] in
                original?()
                guard let pane, pane.model.selection == [item.url] else { return }
                #expect(pane.model.currentURL == item.url && pane.model.anchorURL == item.url)
                pane.retireSearch(keepingRows: true)
            }
            runner.update([item], false)
            try #require(await eventually { pane.searchGeneration != generation })
            #expect(pane.statusBar.progress == nil && pane.model.selection == [item.url])
        }
    }
}
#endif

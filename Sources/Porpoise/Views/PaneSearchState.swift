import Foundation

/// Per-pane lifetime of a local search. A runner can invalidate its rows
/// without being replaced. Work scheduled against either old value is stale.
struct PaneSearchState {
    struct Version: Equatable {
        fileprivate(set) var generation = 0
        fileprivate var revision = 0
    }

    struct ScrollAnchor: Equatable {
        let key: String
        let horizontal: Bool
        let offset: CGFloat
    }

    struct Selection: Equatable {
        var urls: Set<URL> = []
        var current: URL?
        var anchor: URL?
    }

    private(set) var version = Version()
    var scrollAnchor: ScrollAnchor?
    private var pending = Selection()
    private var selectionIntent: UInt64?

    mutating func invalidateRows() {
        version.revision += 1
    }

    mutating func cancel() {
        version.generation += 1
        clearRestoration()
    }

    /// Keep a snapshot only for a restart of the same content query. The
    /// pane may have captured a new scroll anchor while retiring old rows.
    mutating func begin(restoring snapshot: PaneSearchState?, intent: UInt64) -> Int {
        version.generation += 1
        pending = snapshot?.pending ?? Selection()
        if let anchor = snapshot?.scrollAnchor { scrollAnchor = anchor }
        selectionIntent = intent
        return version.generation
    }

    mutating func trackIntent(_ intent: UInt64) {
        selectionIntent = intent
    }

    /// A user action, even one reaffirming an existing selection, overrides
    /// outstanding restoration. Pruning as rows arrive does not advance intent.
    mutating func discardIfSuperseded(by intent: UInt64) -> Bool {
        guard let selectionIntent, selectionIntent != intent else { return false }
        clearRestoration()
        return true
    }

    private mutating func clearRestoration() {
        pending = Selection()
        scrollAnchor = nil
        selectionIntent = nil
    }

    /// A second refresh can arrive before all previously selected hits return.
    mutating func remember(_ selection: Selection) {
        pending.urls.formUnion(selection.urls)
        pending.current = selection.current ?? pending.current
        pending.anchor = selection.anchor ?? pending.anchor
    }

    /// Consume first, then let the pane notify observers. A synchronous
    /// observer can change or close the search during a selection write.
    mutating func takeConfirmed(visible: some Sequence<URL>, done: Bool) -> Selection? {
        guard !pending.urls.isEmpty || pending.current != nil || pending.anchor != nil else { return nil }
        let visible = Set(visible)
        var confirmed = Selection(urls: pending.urls.intersection(visible))
        if let current = pending.current, visible.contains(current) {
            confirmed.current = current
            pending.current = nil
        }
        if let anchor = pending.anchor, visible.contains(anchor) {
            confirmed.anchor = anchor
            pending.anchor = nil
        }
        if done {
            pending = Selection()
        } else {
            pending.urls.subtract(confirmed.urls)
        }
        return confirmed
    }
}

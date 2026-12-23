import AppKit

/// Back and Forward in Column view: each history entry keeps its columns as they were (the first one, each column's
/// size, the selection, where each column was scrolled), and going back to it puts them back.
extension ColumnBrowserView {
    struct Snapshot {
        var root: URL
        /// The focused column's folder: the history entry's own.
        var focused: URL
        var sizes: [ColumnSize]
        var previewWidth: CGFloat?
        /// The selection, when it's small (a large one isn't kept for every entry: the current item is).
        var selection: Set<URL>
        var current: URL?
        var anchor: URL?
        /// Where each of the other columns was scrolled, by folder.
        var origins: [URL: CGPoint]
    }

    static let keptSelection = 1000

    /// The columns as they are now.
    func snapshot() -> Snapshot {
        let model = container.model
        var origins: [URL: CGPoint] = [:]
        for c in before + [after].compactMap({ $0 }) { origins[Self.key(c.url)] = c.list.visibleRect.origin }
        return Snapshot(
            root: root, focused: container.url, sizes: sizes, previewWidth: previewWidth,
            selection: model.selection.count <= Self.keptSelection ? model.selection : [],
            current: model.currentURL, anchor: model.anchorURL, origins: origins)
    }

    /// After the pane went back to `s`'s folder (its columns and sizes already in place): its selection and the other
    /// columns' scroll positions.
    func apply(_ s: Snapshot) {
        container.pendingColumnSelection = nil
        restoreSelection(s)
        for c in before + [after].compactMap({ $0 }) {
            guard let o = s.origins[Self.key(c.url)] else { continue }
            if c.model.rows.isEmpty {
                c.pendingOrigin = o
            } else {
                if c.list.frames.count != c.model.rows.count { c.list.computeLayout() }
                c.list.scroll(o)
            }
        }
    }

    func restoreSelection(_ s: Snapshot) {
        let model = container.model
        func listed(_ url: URL) -> URL? {
            model.index(of: url) != nil ? url : nil
        }
        let selection = s.selection.filter { model.index(of: $0) != nil }
        let current = s.current.flatMap(listed)
        let anchor = s.anchor.flatMap(listed)
        let visit = container.visits
        let mode = model.props.mode
        if !model.rows.isEmpty {
            container.restoreColumnSelection {
                model.currentURL = current ?? model.currentURL
                model.anchorURL = anchor ?? model.anchorURL.flatMap(listed)
                if !selection.isEmpty { model.selection = selection }
            }
        }
        // Even a complete range must outlast a child reveal if the child
        // itself is absent from the cached or borrowed rows.
        guard container.visits == visit, model.props.mode == mode, model.isLoading || model.isRefreshing,
            container.pendingVisitChild != nil || selection.count != s.selection.count || current != s.current || anchor != s.anchor
        else { return }
        container.pendingColumnSelection = .init(
            browser: self, snapshot: s, mode: mode, intent: model.selectionIntentRevision)
    }
}

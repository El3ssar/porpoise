import AppKit
import PorpoiseCore
import PorpoiseServices

/// Column view in the pane: the browser takes the list's place and puts the list (the focused column) among its
/// columns. See `ColumnBrowserView`.
extension ViewContainer {
    var showsColumns: Bool { model.props.mode == .columns && !showsApps && !showsAirDrop }

    /// Lays out the column browser in `frame` (Column view), or puts the list back where it was (any other mode).
    func layoutColumns(in frame: CGRect) {
        guard showsColumns else {
            leaveColumns()
            return
        }
        let browser: ColumnBrowserView
        if let b = columnBrowser {
            browser = b
        } else {
            browser = ColumnBrowserView(container: self)
            columnBrowser = browser
            model.browsesColumns = true
            list.columnNavigator = browser
            scroll.hasHorizontalScroller = false
            addSubview(browser, positioned: .below, relativeTo: listState)
            browser.frame = frame
            browser.syncPath()
        }
        browser.isHidden = false
        if browser.frame != frame { browser.frame = frame }
        browser.layoutSubtreeIfNeeded()
        columnsArranged()
    }

    /// The browser put its columns in place: the empty-folder and error messages cover the focused column only.
    func columnsArranged() {
        guard columnBrowser != nil, scroll.superview != nil, scroll.superview !== self else { return }
        listState.frame = convert(scroll.frame, from: scroll.superview)
    }

    private func leaveColumns() {
        guard let browser = columnBrowser else { return }
        let hadFocus = window?.firstResponder.map { ($0 as? NSView)?.isDescendant(of: browser) ?? false } ?? false
        browser.tearDown()
        browser.removeFromSuperview()
        columnBrowser = nil
        model.browsesColumns = false
        list.columnNavigator = nil
        scroll.hasHorizontalScroller = true
        addSubview(scroll, positioned: .below, relativeTo: listState)
        if hadFocus { window?.makeFirstResponder(list) }
    }

    /// Before the pane goes to `url`: in Column view, a folder outside the columns starts them again, with its own
    /// view settings (Columns stays unless that folder is set to show otherwise). Returns the column already listing
    /// `url`, whose rows the pane can show at once.
    func columnsWillNavigate(to url: URL, leftAt: CGPoint) -> BrowserColumn? {
        guard let browser = columnBrowser else { return nil }
        if !ColumnPath.contains(browser.root, url) { model.browsesColumns = false }
        return browser.willNavigate(to: url, leftAt: leftAt)
    }

    /// After the pane went to its new folder (`lender`: the column that lent it its rows).
    func columnsDidNavigate(lender: BrowserColumn?) {
        guard let browser = columnBrowser else { return }
        // Its listing was taken as it is (current: read and watched there), or shows while the folder is read again.
        if let lender, model.items.isEmpty { model.showListing(of: lender.model) }
        if model.props.mode == .columns { model.browsesColumns = true }
        // Revealing the child and resizing its column can both move the clip.
        withoutScrollInput {
            restoreBorrowedChild()
            browser.didNavigate()
        }
        needsLayout = true
    }

    /// Back or Forward (`go`) to an entry: its columns as they were.
    func restoreColumns(_ go: () -> Void) {
        columnBrowser?.restoring = columnSnapshots[history.index]
        go()
        columnBrowser?.restoring = nil
    }
}

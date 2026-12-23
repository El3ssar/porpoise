import AppKit
import PorpoiseCore
import PorpoiseServices

/// Virtual key codes handled by the item view.
private enum Key {
    static let returnKey = 36, tab = 48, space = 49, backspace = 51, escape = 53, enter = 76
    static let home = 115, pageUp = 116, forwardDelete = 117, end = 119, pageDown = 121
    static let left = 123, right = 124, down = 125, up = 126
    static let f10 = 109
}

/// Type-ahead keeps extending the typed prefix while keys come within this interval.
private let typeAheadTimeout: TimeInterval = 1.0

// MARK: - Keyboard

extension ItemListView {
    override func keyDown(with event: NSEvent) {
        userActions += 1
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let chars = event.characters ?? ""
        let shift = mods.contains(.shift)
        switch Int(event.keyCode) {
        case Key.up where mods == [.command]:
            if MenuCommandRegistry.shared.fallbackAllowed(#selector(MainWindowController.goUp(_:))) {
                NSApp.sendAction(#selector(MainWindowController.goUp(_:)), to: nil, from: self)
            }; return
        case Key.down where mods == [.command]:
            // Finder's Cmd+↓, unless Open has been rebound.
            if MenuCommandRegistry.shared.fallbackAllowed(#selector(MainWindowController.openSelected(_:))) { openSelection() }; return
        case Key.up: moveCurrent(.up, extend: shift); return
        case Key.down: moveCurrent(.down, extend: shift); return
        case Key.left:
            if mode == .columns, mods.isEmpty { columnNavigator?.columnKey(right: false, from: self); return }
            if mode == .details, mods.isEmpty, collapseOrGoToParent() { return }
            moveCurrent(.left, extend: shift); return
        case Key.right:
            if mode == .columns, mods.isEmpty { columnNavigator?.columnKey(right: true, from: self); return }
            if mode == .details, mods.isEmpty, expandCurrent() { return }
            moveCurrent(.right, extend: shift); return
        case Key.tab where mode == .columns && (mods.isEmpty || mods == [.shift]):
            // Finder: Tab and ⇧Tab go to the next and previous item by name, whatever the order shown.
            selectByName(forward: !shift); return
        case Key.home: moveCurrent(.home, extend: shift); return
        case Key.end: moveCurrent(.end, extend: shift); return
        case Key.pageUp: moveCurrent(.pageUp, extend: shift); return
        case Key.pageDown: moveCurrent(.pageDown, extend: shift); return
        case Key.returnKey where mods.isEmpty:
            // AppKit offers a key to the menu bar only with ⌘ or ⌃, so a bare Return always comes here, even when a menu
            // item has it (Open with Dolphin's keys, Rename with the Mac keys): it does that item's job. Open is this
            // list's own (a column's selection, or its current item). With no item on Return, Dolphin's keys open.
            let open = #selector(MainWindowController.openSelected(_:))
            if let item = MenuCommandRegistry.shared.item(bound: KeyboardShortcut(key: "\r")) {
                if item.action == open { openSelection() } else { perform(item) }
            } else if Settings.shared.shortcutKeySet == .dolphin, MenuCommandRegistry.shared.fallbackAllowed(open) {
                openSelection()
            }
            return
        case Key.enter:
            if mods.isEmpty && MenuCommandRegistry.shared.fallbackAllowed(#selector(MainWindowController.openSelected(_:))) {
                openSelection(); return
            }
        case Key.f10 where mods == [.shift]:
            // ⇧F10, the context-menu key: the current item's menu (the folder's when there's none).
            showKeyboardMenu(); return
        case Key.escape:
            typeAhead = ""
            if selectionModeActive, let c = delegate as? ViewContainer {
                c.selectionMode = false
                return
            }
            // Escape also clears a selection waiting for later search hits.
            if !model.selection.isEmpty { needsDisplay = true }
            model.selection = []
            return
        case Key.backspace where mods.isEmpty:
            // ⌫ = Back (Dolphin's Backspace), only while the view has focus.
            if MenuCommandRegistry.shared.fallbackAllowed(#selector(MainWindowController.goBack(_:))) {
                NSApp.sendAction(#selector(MainWindowController.goBack(_:)), to: nil, from: self)
            }
            return
        case Key.forwardDelete where (mods.isEmpty || mods == [.shift]) && Settings.shared.shortcutKeySet == .dolphin:
            // Dolphin keys: fn+⌫ (Delete) = Move to Trash, Shift+Delete = Delete permanently. Finder's keys need ⌘⌫.
            let action = mods.isEmpty ? #selector(MainWindowController.moveToTrash(_:)) : #selector(MainWindowController.deleteItem(_:))
            if MenuCommandRegistry.shared.fallbackAllowed(action) { NSApp.sendAction(action, to: nil, from: self) }
            return
        case Key.space:
            if mods.isEmpty && !isTypingAhead { delegate?.itemListQuickLook(self); return }
            if mods == [.control], let c = model.currentURL {
                if model.selection.contains(c) { model.selection.remove(c) } else { model.selection.insert(c) }
                needsDisplay = true
                return
            }
        default: break
        }
        if mods == [.option], event.charactersIgnoringModifiers == "." {
            // Alt+. = Show Hidden Files (Dolphin)
            if MenuCommandRegistry.shared.fallbackAllowed(#selector(MainWindowController.toggleHiddenFiles(_:))) {
                NSApp.sendAction(#selector(MainWindowController.toggleHiddenFiles(_:)), to: nil, from: self)
            }
            return
        }
        if mods.isEmpty, chars == "/", !isTypingAhead {
            if MenuCommandRegistry.shared.fallbackAllowed(#selector(MainWindowController.showFilterBar(_:))) {
                NSApp.sendAction(#selector(MainWindowController.showFilterBar(_:)), to: nil, from: self)
            }
            return
        }
        if mods.subtracting(.shift).isEmpty, let ch = chars.first, !ch.isNewline,
            ch.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        {
            typeAheadSearch(chars, backwards: shift && chars.count == 1 && !ch.isLetter)
            return
        }
        super.keyDown(with: event)
    }

    /// Details ←: collapse the current folder, or go to its parent row. False without a current item.
    private func collapseOrGoToParent() -> Bool {
        guard let c = model.currentURL, let i = model.index(of: c) else { return false }
        let r = model.rows[i]
        if r.isExpanded {
            model.setExpanded(c, false)
        } else if r.depth > 0, let parent = (0..<i).last(where: { model.rows[$0].depth < r.depth }) {
            select(model.rows[parent].item.url)
        }
        return true
    }

    /// Details →: expand the current folder. False without a current item.
    private func expandCurrent() -> Bool {
        guard let c = model.currentURL, let i = model.index(of: c) else { return false }
        if model.rows[i].item.isBrowsableFolder && !model.rows[i].isExpanded && expanderWidth > 0 { model.setExpanded(c, true) }
        return true
    }

    /// The item after (or before) the current one by name; the first (or last) by name without one. One pass over
    /// the rows, each name read once, so a huge folder needn't be sorted again for a key press. Names that compare
    /// the same (they differ only in case) keep the order shown.
    func selectByName(forward: Bool) {
        guard !model.rows.isEmpty else { return }
        let here = model.currentURL.flatMap { model.index(of: $0) }.map { (model.displayName(for: model.rows[$0].item), $0) }
        var best: (String, Int)?
        for i in model.rows.indices where i != here?.1 {
            let key = (model.displayName(for: model.rows[i].item), i)
            // Beyond the current one in the direction asked, and closer to it than the best so far.
            if let h = here, forward ? !Self.byName(h, key) : !Self.byName(key, h) { continue }
            if let b = best, forward ? !Self.byName(key, b) : !Self.byName(b, key) { continue }
            best = key
        }
        guard let target = best?.1 else { return }
        select(model.rows[target].item.url)
    }

    /// (name, row) in name order, the row breaking ties between names that compare the same.
    static func byName(_ a: (String, Int), _ b: (String, Int)) -> Bool {
        switch a.0.localizedStandardCompare(b.0) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.1 < b.1
        }
    }

    /// Runs `item` as the menu bar would for its key: on the first responder in this list's chain that takes its
    /// action, if that responder enables it.
    private func perform(_ item: NSMenuItem) {
        guard let action = item.action else { return }
        var responder: NSResponder? = self
        while let r = responder, !r.responds(to: action) { responder = r.nextResponder }
        guard let target = item.target ?? responder else { return }
        if let validation = target as? NSMenuItemValidation, !validation.validateMenuItem(item) { return }
        NSApp.sendAction(action, to: target, from: item)
    }

    func openSelection() {
        let items = model.selectedItems
        if !items.isEmpty {
            delegate?.itemList(self, open: items, inNewTab: false)
        } else if let c = model.currentURL, let i = model.index(of: c) {
            delegate?.itemList(self, open: [model.rows[i].item], inNewTab: false)
        }
    }

    // MARK: Moving the current item

    private enum Move { case up, down, left, right, home, end, pageUp, pageDown }

    private func moveCurrent(_ m: Move, extend: Bool) {
        guard !model.rows.isEmpty else { return }
        if frames.count != model.rows.count { computeLayout() }
        let count = model.rows.count
        if mode == .icons, iconsLayout != nil, let current = model.currentURL.flatMap({ model.index(of: $0) }) {
            switch m {
            case .up, .down, .left, .right:
                let next = placedIconsNeighbor(of: current, direction: m) ?? current
                selecting.move(to: next, extend: extend)
                scrollToItem(next); needsDisplay = true
                return
            default: break
            }
        }
        var n: Int
        if let c = model.currentURL.flatMap({ model.index(of: $0) }) {
            let pendingHeight = 2 * Self.pad + max(iconSize, lineHeight * CGFloat(1 + model.props.roles(for: .compact).count)) + 2
            let pageRows = max(1, Int(visibleHeight / max(1, frames.first?.height ?? pendingHeight)) - 1)
            switch (mode, m) {
            case (.icons, .up): n = iconsRowNeighbor(of: c, below: false) ?? 0
            case (.icons, .down): n = iconsRowNeighbor(of: c, below: true) ?? c
            case (.icons, .left), (.details, .left): n = c - 1
            case (.icons, .right), (.details, .right): n = c + 1
            case (.compact, .left): n = compactColumnNeighbor(of: c, right: false) ?? 0
            case (.compact, .right): n = compactColumnNeighbor(of: c, right: true) ?? count - 1
            case (.columns, .left), (.columns, .right): n = c  // with modifiers: ← and → move between columns only
            case (_, .up): n = c - 1
            case (_, .down): n = c + 1
            case (_, .home): n = 0
            case (_, .end): n = count - 1
            case (.icons, .pageUp): n = c - columns * pageRows
            case (.icons, .pageDown): n = c + columns * pageRows
            case (_, .pageUp): n = c - pageRows
            case (_, .pageDown): n = c + pageRows
            }
            if mode == .icons, m == .pageDown, n >= count {
                // Last row: jump to the last item only if it is on a lower row.
                n = frames[count - 1].minY > frames[c].minY ? count - 1 : c
            }
            n = max(0, min(count - 1, n))
        } else {
            n = (m == .end) ? count - 1 : 0
        }
        selecting.move(to: n, extend: extend)
        scrollToItem(n)
        needsDisplay = true
    }

    /// A placed grid need not follow the model's row order. Keep the same selection controller, using visual neighbours.
    private func placedIconsNeighbor(of current: Int, direction: Move) -> Int? {
        let vertical = direction == .up || direction == .down
        let forward = direction == .down || direction == .right
        let origin = frames[current]
        func distance(_ i: Int) -> (CGFloat, CGFloat) {
            let delta = vertical ? frames[i].midY - origin.midY : frames[i].midX - origin.midX
            return (forward ? delta : -delta, abs(vertical ? frames[i].midX - origin.midX : frames[i].midY - origin.midY))
        }
        return frames.indices.filter { distance($0).0 > 0.5 }.min {
            let a = distance($0), b = distance($1)
            return a.0 == b.0 ? a.1 < b.1 : a.0 < b.0
        }
    }

    /// Icons ↑/↓: the item of the visual row above/below that is nearest in x. Rows restart under each group
    /// header, so stepping by `columns` would land in the wrong column. Nil when there is no such row.
    private func iconsRowNeighbor(of c: Int, below: Bool) -> Int? {
        let y = frames[c].minY, x = frames[c].minX
        let step = below ? 1 : -1
        var j = c
        while frames.indices.contains(j) && frames[j].minY == y { j += step }
        guard frames.indices.contains(j) else { return nil }
        let rowY = frames[j].minY
        var best = j
        while frames.indices.contains(j) && frames[j].minY == rowY {
            if abs(frames[j].minX - x) < abs(frames[best].minX - x) { best = j }
            j += step
        }
        return best
    }

    /// Compact ←/→: the item of the column left/right that is nearest in y. Groups start new (possibly short) columns,
    /// so stepping by `rowsPerColumn` would land on the wrong row. Nil when there is no such column.
    private func compactColumnNeighbor(of c: Int, right: Bool) -> Int? {
        if isPreparingCompact { return preparingCompactColumnNeighbor(of: c, right: right) }
        let x = frames[c].minX, y = frames[c].minY
        let step = right ? 1 : -1
        var j = c
        while frames.indices.contains(j) && frames[j].minX == x { j += step }
        guard frames.indices.contains(j) else { return nil }
        let colX = frames[j].minX
        var best = j
        while frames.indices.contains(j) && frames[j].minX == colX {
            if abs(frames[j].minY - y) < abs(frames[best].minY - y) { best = j }
            j += step
        }
        return best
    }

    /// Column membership depends on group boundaries and row height, not on the
    /// text width still being measured. Arrow keys can therefore respond immediately.
    private func preparingCompactColumnNeighbor(of current: Int, right: Bool) -> Int? {
        let starts = geometryHeaderStarts
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= current { lo = mid + 1 } else { hi = mid }
        }
        let group = lo - 1
        let start = group >= 0 ? starts[group] : 0
        let end = lo < starts.count ? starts[lo] : model.rows.count
        let column = start + ((current - start) / rowsPerColumn) * rowsPerColumn
        let offset = current - column
        let target: Int, targetEnd: Int
        if right {
            target = column + rowsPerColumn < end ? column + rowsPerColumn : end
            guard target < model.rows.count else { return nil }
            let groupEnd = target < end ? end : (lo + 1 < starts.count ? starts[lo + 1] : model.rows.count)
            targetEnd = min(groupEnd, target + rowsPerColumn)
        } else {
            if column > start {
                target = column - rowsPerColumn
                targetEnd = column
            } else {
                guard start > 0 else { return nil }
                let previousStart = group > 0 ? starts[group - 1] : 0
                target = previousStart + ((start - previousStart - 1) / rowsPerColumn) * rowsPerColumn
                targetEnd = start
            }
        }
        return target + min(offset, targetEnd - target - 1)
    }

    func select(_ url: URL, scroll: Bool = true) {
        selecting.select(url)
        if scroll, let i = model.index(of: url) { scrollToItem(i) }
        needsDisplay = true
    }

    func scrollToItem(_ i: Int) {
        if isPreparingCompact, model.rows.indices.contains(i) {
            compactPendingScrollItem = model.rows[i].item.url
            compactPendingAnchor = nil
            return
        }
        guard i < frames.count else { return }
        let r =
            mode == .details
            ? frames[i].insetBy(dx: -Self.sidePadding, dy: -2)
            : mode == .columns ? frames[i].insetBy(dx: 0, dy: -2) : frames[i].insetBy(dx: -4, dy: -4)
        scrollToVisible(r)
    }

    // MARK: Type-ahead

    /// A type-ahead prefix is being typed (Space and / then belong to it).
    private var isTypingAhead: Bool { !typeAhead.isEmpty && Date().timeIntervalSince(typeAheadTime) <= typeAheadTimeout }

    private func typeAheadSearch(_ s: String, backwards: Bool) {
        let newSearch = !isTypingAhead
        if newSearch { typeAhead = "" }
        typeAheadTime = Date()
        typeAhead += s
        // Dolphin (KItemListKeyboardSearchManager): the same key again cycles through the items starting with it,
        // and a new search starts after the current item, so typing "a" on an "a…" item moves on.
        let first = typeAhead.first.map(String.init) ?? ""
        let sameKey = typeAhead.count > 1 && typeAhead.allSatisfy { String($0) == first }
        let needle = sameKey ? first : typeAhead
        let rows = model.rows
        let n = rows.count
        guard n > 0 else { return }
        let current = model.currentURL.flatMap { model.index(of: $0) }
        let fromNext = (newSearch || sameKey) && current != nil
        let start = ((current ?? 0) + (fromNext ? (backwards ? n - 1 : 1) : 0)) % n
        for k in 0..<n {
            let j = backwards ? (start - k + n) % n : (start + k) % n
            if Self.name(rows[j].item.name, startsWith: needle) {
                select(rows[j].item.url)
                return
            }
        }
    }

    /// Type-ahead's match: ignoring case and accents ("e" finds "École"), and without copying the name, which in a
    /// 100,000-item folder is one allocation per item per key.
    static func name(_ name: String, startsWith needle: String) -> Bool {
        name.range(of: needle, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
    }
}

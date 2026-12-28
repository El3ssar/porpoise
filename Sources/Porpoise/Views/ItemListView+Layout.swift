import AppKit
import PorpoiseCore
import PorpoiseServices

/// Regular cells are represented by one band per group, rather than one rectangle per file.
/// Compact retains its existing measured-column layout. Value semantics also keep transition snapshots stable.
struct ItemCellFrames: RandomAccessCollection {
    struct Band {
        let start: Int
        let origin: CGPoint
    }
    var count = 0
    var bands: [Band] = []
    var columns = 1
    /// Compact fills down a column before advancing horizontally.
    var rowsPerColumn: Int?
    var cellSize = CGSize.zero
    var materialized: [CGRect] = []
    var startIndex: Int { 0 }
    var endIndex: Int { count }
    subscript(index: Int) -> CGRect {
        precondition(index >= 0 && index < count)
        if !materialized.isEmpty { return materialized[index] }
        var lo = 0, hi = bands.count
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if bands[mid].start <= index { lo = mid } else { hi = mid }
        }
        let band = bands[lo], offset = index - band.start
        if let rowsPerColumn {
            return CGRect(
                x: band.origin.x + CGFloat(offset / rowsPerColumn) * cellSize.width,
                y: band.origin.y + CGFloat(offset % rowsPerColumn) * cellSize.height,
                width: cellSize.width, height: cellSize.height)
        }
        return CGRect(
            x: band.origin.x + CGFloat(offset % columns) * cellSize.width,
            y: band.origin.y + CGFloat(offset / columns) * cellSize.height,
            width: cellSize.width, height: cellSize.height)
    }
}

// MARK: - Layout

extension ItemListView {
    var visibleHeight: CGFloat { enclosingScrollView?.contentView.bounds.height ?? bounds.height }
    var visibleWidth: CGFloat { enclosingScrollView?.contentView.bounds.width ?? bounds.width }

    func relayout() {
        computeLayout()
        needsDisplay = true
    }

    /// Label lines in Icons mode; "Unlimited" (0) reserves room for 6 lines.
    var maxLabelLines: Int { Settings.shared.iconsMaxLines == 0 ? 6 : Settings.shared.iconsMaxLines }

    func computeLayout() {
        // Deferred compact measurement can resize the document and replay a
        // saved origin long after the pane's original layout pass returned.
        let nested = isComputingLayout
        isComputingLayout = true
        defer { isComputingLayout = nested }
        if mode != .compact {
            compactTextPreparation = nil
            compactMetadataChangedWhilePreparing = false
            compactPendingScroll = nil
            compactLayoutOrigin = nil
            compactPendingScrollItem = nil
            compactPendingAnchor = nil
            compactPendingRename = nil
        }
        cloudRects = [:]
        refreshFontAfterModeChange()
        cacheGeometryTopology()
        groupHeaderFrames = []
        let width = max(layoutWidthOverride ?? visibleWidth, 100)
        let contentSize: NSSize
        switch mode {
        case .icons: contentSize = iconsLayout?() ?? layoutIcons(width: width)
        case .compact: contentSize = layoutCompact(width: width)
        case .details: contentSize = layoutDetails(width: width)
        case .columns: contentSize = layoutColumns(width: width)
        }
        // Laid out for a coming width while the real one animates: keep the view as wide as it is (the pane just shows
        // less of it). Resizing it on every step makes AppKit keep stale pieces of earlier frames at its tile seams.
        let size =
            layoutWidthOverride == nil
            ? contentSize : NSSize(width: max(contentSize.width, visibleWidth, frame.width), height: contentSize.height)
        if frame.size != size { setFrameSize(size) }
        dropStaleIndexes()
        if mode == .compact, !isPreparingCompact { restoreCompactPosition() }
        // Measurement may finish after a reorder, a mode change or newer input.
        if let pending = pendingAccessibilityFocus, !isPreparingCompact {
            pendingAccessibilityFocus = nil
            if pending == model.currentURL { accessibilityFocusChanged() }
        }
        if let i = renamingIndex, i < frames.count { positionRenameField(i) }
        thumbnailVisibilityChanged()
    }

    /// Row indexes kept across a layout may point past the end once rows were removed.
    private func dropStaleIndexes() {
        let n = frames.count
        if let i = hoverIndex, i >= n { hoverIndex = nil }
        if let i = dropTargetIndex, i >= n { dropTargetIndex = nil }
    }

    private var groupHeaderHeight: CGFloat { model.groups.isEmpty ? 0 : lineHeight + 14 }

    /// The desktop has a placed grid of its own. In a browsing pane a landscape preview
    /// can use the space alongside its square glyph without stretching the glyph.
    var gallery: Bool { mode == .icons && presentation.styled && !onStyledDesktop && model.props.previews }

    func iconsItemWidth() -> CGFloat {
        let level = CGFloat(ZoomLevels.continuousLevel(for: iconSize))
        let idx = CGFloat(Settings.shared.iconsLabelWidthIndex)
        let fontFactor = max(0.8, textWidth("x") / 7)
        let w = 48 + idx * 64 * fontFactor * exp(level / 13)
        return max(iconSize + 4 * Self.pad + 12, w, gallery ? iconSize * 1.5 + 32 : 0)
    }

    var iconsCellSize: NSSize {
        let lines = maxLabelLines + model.props.roles(for: .icons).count
        let spacing = gallery ? 30 + 2 * Self.pad : 3 * Self.pad + 4
        return NSSize(width: iconsItemWidth(), height: iconSize + CGFloat(lines) * lineHeight + spacing)
    }

    /// Icons: rows of equal cells; each group starts a new row under its header.
    private func layoutIcons(width: CGFloat) -> NSSize {
        let margin: CGFloat = gallery ? 12 : Self.margin
        let groupH = groupHeaderHeight
        let avail = width - 2 * margin
        columns = max(1, Int(avail / iconsItemWidth()))
        let w = floor(avail / CGFloat(columns))
        let h = iconsCellSize.height
        var y = gallery ? margin + 8 : margin
        var bands: [ItemCellFrames.Band] = []
        var start = 0
        for end in geometryHeaderStarts + [model.rows.count] {
            if end > start {
                bands.append(.init(start: start, origin: CGPoint(x: margin, y: y)))
                y += CGFloat((end - start + columns - 1) / columns) * h
            }
            if end < model.rows.count {
                groupHeaderFrames.append(CGRect(x: margin, y: y, width: avail, height: groupH))
                y += groupH
            }
            start = end
        }
        frames = ItemCellFrames(count: model.rows.count, bands: bands, columns: columns, cellSize: CGSize(width: w, height: h))
        return NSSize(width: width, height: max(visibleHeight, y + margin))
    }

    /// Compact: columns as tall as the view, all as wide as each other (CompactColumns). Grouped, each group starts a
    /// new column under its header (Dolphin's horizontal group layout).
    private func layoutCompact(width: CGFloat) -> NSSize {
        let rows = model.rows
        let margin = Self.margin, pad = Self.pad, groupH = groupHeaderHeight
        let roles = model.props.roles(for: .compact)
        let h = 2 * pad + max(iconSize, lineHeight * CGFloat(1 + roles.count)) + 2
        let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
        let top = margin + groupH
        let availH = max(h, visibleHeight - top - margin - scroller)
        rowsPerColumn = max(1, Int(availH / h))
        let charWidth = textWidth("x")
        let maxChars = Settings.shared.compactMaxWidth
        let limit = (maxChars > 0 ? CGFloat(maxChars) : CompactColumns.defaultChars(iconSize: iconSize)) * charWidth
        guard let widest = compactWidestText(roles: roles, limit: limit) else {
            // No guessed column widths: publish the final geometry once, after exact
            // measurement. Old rows must not remain clickable under a new listing.
            frames = ItemCellFrames()
            return NSSize(width: width, height: visibleHeight)
        }
        // A large first pass can evict the common font metric from the bounded text cache.
        // Keep it alongside the scalar result so resizing/zooming need no fresh measurement.
        textWidthCache["x"] = charWidth
        let text = CompactColumns.textWidth(
            widest: widest, iconSize: iconSize, charWidth: charWidth, maxChars: maxChars,
            minimum: 5 * lineHeight)
        let colW = ceil(4 * pad + iconSize + 6 + text + 10)
        let headerFont = NSFont.systemFont(ofSize: Theme.fontSize, weight: .semibold)
        var x = margin
        var bands: [ItemCellFrames.Band] = []
        var start = 0
        for end in geometryHeaderStarts + [rows.count] where end > start {
            let group = rows[start].group
            let groupX = x
            bands.append(.init(start: start, origin: CGPoint(x: x, y: top)))
            x += CGFloat((end - start + rowsPerColumn - 1) / rowsPerColumn) * colW
            if group >= 0, group < model.groups.count {
                // The header is never narrower than its title, so titles of narrow groups don't run into the next one.
                let titleW = ceil((model.groups[group].title as NSString).size(withAttributes: [.font: headerFont]).width) + 16
                x = max(x, groupX + titleW)
                groupHeaderFrames.append(CGRect(x: groupX, y: margin, width: x - groupX - 4, height: groupH))
            }
            start = end
        }
        frames = ItemCellFrames(count: rows.count, bands: bands, rowsPerColumn: rowsPerColumn, cellSize: CGSize(width: colW, height: h))
        return NSSize(width: max(width, x + margin), height: visibleHeight)
    }

    /// Geometry changes reuse one scalar. A new listing/rename/filter, changed roles or loaded metadata rebuild it.
    private func compactWidestText(roles: [ItemRole], limit: CGFloat) -> CGFloat? {
        let minute =
            Settings.shared.dateStyle == .relative
                && roles.contains(where: {
                    [.modificationTime, .creationTime, .accessTime, .sharedTime, .lastOpened].contains($0)
                }) ? Int(Date().timeIntervalSince1970 / 60) : nil
        if var cached = compactTextMeasurement, cached.roles == roles, cached.relativeMinute == minute {
            // commitZoom synchronously rebuilds identical rows while saving only their icon size.
            if committingZoom { cached.revision = model.rowsRevision; compactTextMeasurement = cached }
            if cached.revision == model.rowsRevision, cached.complete || cached.width >= limit { return cached.width }
        }
        if let pending = compactTextPreparation {
            if committingZoom { pending.revision = model.rowsRevision }
            if pending.revision == model.rowsRevision, pending.roles == roles,
                pending.relativeMinute == minute, pending.font == font, pending.limit == limit
            {
                return nil
            }
            if pending.revision != model.rowsRevision {
                // A fresh folder batch invalidates the old geometry, but a
                // scroll requested during measurement still belongs to this visit.
                if !model.isSearching { compactLayoutOrigin = nil }
                if let target = compactPendingScrollItem, model.index(of: target) == nil {
                    compactPendingScrollItem = nil
                }
                compactPendingAnchor = nil
                compactPendingRename = nil
            }
            compactTextPreparation = nil
            compactMetadataChangedWhilePreparing = false
        }
        var widest: CGFloat = 0
        var complete = true
        for (index, row) in model.rows.enumerated() {
            widest = max(widest, textWidth(model.displayName(for: row.item)))
            for role in roles { widest = max(widest, textWidth(model.text(for: role, of: row.item))) }
            // Every column is capped. Once a measured value reaches that cap, later
            // names cannot affect this layout. A larger zoom cap rechecks the cache.
            if widest >= limit {
                complete = index == model.rows.count - 1
                break
            }
            // Most capped folders finish above with just one or two labels. A large
            // uncapped scan must not monopolize the event loop on its first layout.
            if index == 15, model.rows.count >= 2000 {
                let request = CompactTextPreparation(
                    revision: model.rowsRevision, roles: roles, relativeMinute: minute,
                    font: font, limit: limit, nextRow: index + 1, widest: widest)
                if compactLayoutOrigin == nil { compactLayoutOrigin = visibleRect.origin }
                compactTextPreparation = request
                NSAccessibility.post(element: self, notification: .valueChanged)
                prepareCompactBatch(request)
                return nil
            }
        }
        compactTextMeasurement = CompactTextMeasurement(
            revision: model.rowsRevision, roles: roles, relativeMinute: minute, width: widest, complete: complete)
        return widest
    }

    /// Metadata reads started by role snapshots may finish during the pass. Let that
    /// pass visit every row rather than repeatedly restarting its prefix; coalesce the
    /// changed labels into one follow-up pass before publishing final geometry.
    func invalidateCompactMetadata() {
        if compactTextPreparation != nil {
            compactMetadataChangedWhilePreparing = true
        } else {
            compactTextMeasurement = nil
        }
    }

    /// Snapshot a bounded piece on main (role formatting can consult model caches),
    /// then measure away from the event loop. Cancellation drops the request identity;
    /// at most this one small batch can remain in flight for an obsolete listing.
    private func prepareCompactBatch(_ request: CompactTextPreparation) {
        guard compactTextPreparation === request, mode == .compact, request.revision == model.rowsRevision else { return }
        #if PORPOISE_TEST_HOOKS
        let snapshotStart = ProcessInfo.processInfo.systemUptime
        #endif
        let end = min(model.rows.count, request.nextRow + CompactTextPreparation.rowsPerBatch)
        var labels: [String] = []
        labels.reserveCapacity((end - request.nextRow) * (request.roles.count + 1))
        for row in model.rows[request.nextRow..<end] {
            labels.append(model.displayName(for: row.item))
            for role in request.roles { labels.append(model.text(for: role, of: row.item)) }
        }
        #if PORPOISE_TEST_HOOKS
        compactSnapshotMaxMilliseconds = max(compactSnapshotMaxMilliseconds, (ProcessInfo.processInfo.systemUptime - snapshotStart) * 1000)
        #endif
        let font = request.font
        let snapshot = labels
        CompactTextPreparation.queue.async { [weak self] in
            let widest = CompactTextPreparation.widest(snapshot, font: font)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.compactTextPreparation === request,
                    self.mode == .compact, self.model.rowsRevision == request.revision
                else { return }
                request.widest = max(request.widest, widest)
                request.nextRow = end
                #if PORPOISE_TEST_HOOKS
                self.textMeasurementCount += snapshot.count
                #endif
                if request.widest < request.limit, end < self.model.rows.count {
                    self.prepareCompactBatch(request)
                    return
                }
                self.compactTextPreparation = nil
                if self.compactMetadataChangedWhilePreparing {
                    self.compactMetadataChangedWhilePreparing = false
                    self.compactTextMeasurement = nil
                    self.relayout()
                    return
                }
                self.compactTextMeasurement = CompactTextMeasurement(
                    revision: request.revision, roles: request.roles, relativeMinute: request.relativeMinute,
                    width: request.widest, complete: end == self.model.rows.count)
                self.relayout()
                guard !self.isPreparingCompact else { return }
                if let rename = self.compactPendingRename {
                    self.compactPendingRename = nil
                    if self.window?.isKeyWindow == true, self.window?.firstResponder === self,
                        self.userActions == rename.userActions, self.model.index(of: rename.url) != nil
                    {
                        self.beginRename(rename.url)
                    }
                }
                self.refreshHover()
                self.onCompactLayoutReady?()
                NSAccessibility.post(element: self, notification: .valueChanged)
                NSAccessibility.post(element: self, notification: .layoutChanged)
            }
        }
    }

    private func restoreCompactPosition() {
        if let point = compactPendingScroll ?? compactLayoutOrigin {
            compactPendingScroll = nil
            compactLayoutOrigin = nil
            scroll(point)
        }
        if let anchor = compactPendingAnchor {
            compactPendingAnchor = nil
            if let index = model.index(of: anchor.url), index < frames.count {
                let origin = frames[index].origin
                scroll(CGPoint(x: max(0, origin.x - anchor.offset.x), y: max(0, origin.y - anchor.offset.y)))
            }
        }
        if let url = compactPendingScrollItem {
            compactPendingScrollItem = nil
            if let index = model.index(of: url) { scrollToItem(index) }
        }
    }

    /// Details: one row per item; Name takes the width the other columns leave, unless the user sized it.
    private func layoutDetails(width: CGFloat) -> NSSize {
        let side = Self.sidePadding, groupH = groupHeaderHeight
        let saved = ViewStyleStore().columnWidths
        let props = model.props
        let compact = width <= presentation.compactWidth
        adaptiveDetails = presentation.adaptive && props.extraRoles[ViewMode.details.rawValue] == nil
        let roles: [ItemRole] =
            adaptiveDetails ? (compact ? [.modificationTime, .size] : [.modificationTime, .type, .size]) : props.roles(for: .details)
        detailsRoles = [.name] + roles
        let widths = adaptiveDetails ? presentation.widths(compact: compact) : [:]
        let sizeKey = ViewMode.details.rawValue + (props.previews ? ".preview" : "")
        let defaultSize = compact ? presentation.compactIconWidth : presentation.iconWidth
        defaultDetailsIcon = defaultSize > 0 && props.sizes[sizeKey] == nil && props.zoom[sizeKey] == nil ? defaultSize : nil
        let h =
            presentation.styled
            ? presentation.height(compact: compact, icon: iconSize, line: lineHeight, padding: Self.pad)
            : 2 * Self.pad + max(iconSize, lineHeight) + 2
        var fixed: CGFloat = 0
        for r in detailsRoles.dropFirst() {
            let w = saved[r.rawValue] ?? widths[r] ?? r.defaultColumnWidth
            columnWidths[r] = w
            fixed += w
        }
        columnWidths[.name] = saved[ItemRole.name.rawValue] ?? max(220, width - 2 * side - fixed)
        let total = detailsRoles.reduce(0) { $0 + (columnWidths[$1] ?? 0) }
        var y: CGFloat = 0
        var start = 0
        var bands: [ItemCellFrames.Band] = []
        for end in geometryHeaderStarts + [model.rows.count] {
            if end > start {
                bands.append(.init(start: start, origin: CGPoint(x: side, y: y)))
                y += CGFloat(end - start) * h
            }
            if end < model.rows.count {
                groupHeaderFrames.append(CGRect(x: side, y: y, width: total, height: groupH))
                y += groupH
            }
            start = end
        }
        frames = ItemCellFrames(count: model.rows.count, bands: bands, cellSize: CGSize(width: total, height: h))
        computeTreeLines()
        return NSSize(width: max(width, total + 2 * side), height: max(visibleHeight, y + 4))
    }

    /// Column view: one full-width row per item, inset from the column's edges, with room for the folder chevron. The
    /// column never scrolls sideways: a long name is elided instead.
    private func layoutColumns(width: CGFloat) -> NSSize {
        let natural = 2 * Self.pad + max(iconSize, lineHeight) + 2
        let h = max(natural, (presentation.columnHeight * presentation.density).rounded())
        let side = presentation.styled ? max(2, presentation.inset / 2) : Self.columnsInset, groupH = groupHeaderHeight
        let w = max(40, width - 2 * side)
        var y: CGFloat = presentation.styled ? max(0, presentation.inset - 2) : Self.columnsTop
        var start = 0
        var bands: [ItemCellFrames.Band] = []
        for end in geometryHeaderStarts + [model.rows.count] {
            if end > start {
                bands.append(.init(start: start, origin: CGPoint(x: side, y: y)))
                y += CGFloat(end - start) * h
            }
            if end < model.rows.count {
                groupHeaderFrames.append(CGRect(x: side, y: y, width: w, height: groupH))
                y += groupH
            }
            start = end
        }
        frames = ItemCellFrames(count: model.rows.count, bands: bands, cellSize: CGSize(width: w, height: h))
        return NSSize(width: width, height: max(visibleHeight, y + Self.columnsTop))
    }

    /// Column view: the chevron that says a row opens a column (folders and other browsable items).
    func chevronRect(_ i: Int) -> CGRect? {
        guard mode == .columns, model.rows[i].item.isBrowsableFolder else { return nil }
        let f = frames[i]
        return CGRect(x: f.maxX - Self.chevronWidth, y: f.midY - 6, width: 12, height: 12)
    }

    /// Group boundaries depend only on the row generation, not the window or zoom level.
    private func cacheGeometryTopology() {
        guard geometryRowsRevision != model.rowsRevision else { return }
        geometryRowsRevision = model.rowsRevision
        rowKeys = [:]
        rowKeysRevision = nil
        geometryHeaderStarts = []
        var lastGroup = -2
        for (i, row) in model.rows.enumerated() where row.group >= 0 && row.group != lastGroup {
            geometryHeaderStarts.append(i)
            lastGroup = row.group
        }
    }

    /// Backward pass: does a later sibling exist at each level (KItemListSiblingsInformation)?
    private func computeTreeLines() {
        // Only drawn with expanders: without them, an array per row (100k in a big folder) on every layout,
        // each column-resize drag event included, for nothing.
        guard expanderWidth > 0 else { treeLines = []; treeLinesRevision = nil; return }
        guard treeLinesRevision != model.rowsRevision else { return }
        treeLinesRevision = model.rowsRevision
        let rows = model.rows
        treeLines = Array(repeating: [], count: rows.count)
        var seen: [Bool] = []
        for i in stride(from: rows.count - 1, through: 0, by: -1) {
            let d = rows[i].depth
            if seen.count <= d { seen += Array(repeating: false, count: d + 1 - seen.count) }
            treeLines[i] = Array(seen[0...d])
            seen[d] = true
            if seen.count > d + 1 { seen.removeSubrange((d + 1)...) }
        }
    }

    // MARK: - Details column widths

    func setColumnWidth(_ w: CGFloat, for role: ItemRole) {
        var saved = ViewStyleStore().columnWidths
        saved[role.rawValue] = max(40, w)
        ViewStyleStore().columnWidths = saved
        relayout()
    }

    /// Width that fits the widest value of a column (header double-click).
    func fittingWidth(for role: ItemRole) -> CGFloat {
        var w =
            max(textWidth(columnTitle(for: role)), (columnTitle(for: role) as NSString).size(withAttributes: [.font: presentation.heading]).width)
            + 36
        for r in model.rows.prefix(2000) {
            var tw = textWidth(role == .name ? model.displayName(for: r.item) : model.text(for: role, of: r.item)) + 18
            if role == .name { tw += iconSize + 20 + CGFloat(r.depth) * Self.indentPerLevel + expanderWidth }
            w = max(w, tw)
        }
        return ceil(min(w, 800))
    }

    func resetColumnWidths() {
        ViewStyleStore().columnWidths = [:]
        relayout()
    }

    // MARK: - Text measurement

    /// Width of a string in the label font (cached).
    func textWidth(_ s: String) -> CGFloat {
        if let w = textWidthCache[s] { return w }
        if textWidthCache.count > 50_000 { textWidthCache = [:] }
        #if PORPOISE_TEST_HOOKS
        textMeasurementCount += 1
        #endif
        let w = (s as NSString).size(withAttributes: [.font: font]).width
        textWidthCache[s] = w
        return w
    }

    /// Icons-mode label: wrapped to max lines, elided; returns the size actually used (cached).
    func iconsLabel(_ name: String, width: CGFloat, maxLines: Int) -> (label: NSAttributedString, size: CGSize) {
        let key = IconsLabelKey(text: name, width: width, maxLines: maxLines)
        if let hit = iconsLabelCache[key] { return hit }
        if iconsLabelCache.count > 5_000 { iconsLabelCache = [:] }
        let result = makeIconsLabel(name, width: width, maxLines: maxLines)
        iconsLabelCache[key] = result
        return result
    }

    private func makeIconsLabel(_ name: String, width: CGFloat, maxLines: Int) -> (label: NSAttributedString, size: CGSize) {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = .byWordWrapping
        p.lineBreakStrategy = .standard
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: p]
        let bounds = CGSize(width: width, height: 10000)
        let full = NSAttributedString(string: name, attributes: attrs)
        let maxH = CGFloat(maxLines) * lineHeight
        var r = full.boundingRect(with: bounds, options: [.usesLineFragmentOrigin])
        if r.height <= maxH + 1 { return (full, CGSize(width: ceil(r.width), height: ceil(r.height))) }
        // Elide: keep as many characters as fit, with the end of the name after an ellipsis (middle elision).
        let chars = Array(name)
        var lo = 1, hi = chars.count
        var best = NSAttributedString(string: "…", attributes: attrs)
        let tailCount = min(8, chars.count / 3)
        while lo <= hi {
            let mid = (lo + hi) / 2
            let a = NSAttributedString(string: String(chars.prefix(mid)) + "…" + String(chars.suffix(tailCount)), attributes: attrs)
            if a.boundingRect(with: bounds, options: [.usesLineFragmentOrigin]).height <= maxH + 1 { best = a; lo = mid + 1 } else { hi = mid - 1 }
        }
        r = best.boundingRect(with: bounds, options: [.usesLineFragmentOrigin])
        return (best, CGSize(width: ceil(r.width), height: ceil(r.height)))
    }

    // MARK: - Geometry per item

    func iconRect(_ i: Int) -> CGRect {
        let f = frames[i]
        let s = iconSize
        let pad = Self.pad
        switch mode {
        case .icons:
            if gallery {
                let width = min(max(0, f.width - 16), model.rows[i].item.isBrowsableFolder ? s : s * 1.5)
                return CGRect(x: f.midX - width / 2, y: f.minY + 8, width: width, height: s)
            }
            return CGRect(x: f.midX - s / 2, y: f.minY + 2 * pad, width: s, height: s)
        case .compact:
            return CGRect(x: f.minX + 2 * pad, y: f.midY - s / 2, width: s, height: s)
        case .details:
            let indent = CGFloat(model.rows[i].depth) * Self.indentPerLevel + expanderWidth
            return CGRect(
                x: f.minX + indent + (presentation.styled ? max(0, presentation.inset - expanderWidth) : pad), y: f.midY - s / 2, width: s, height: s)
        case .columns:
            return CGRect(x: f.minX + (presentation.styled ? presentation.nameGap : 6), y: f.midY - s / 2, width: s, height: s)
        }
    }

    var expanderWidth: CGFloat {
        (mode == .details && Settings.shared.detailsExpandableFolders && !model.isSearching)
            ? (presentation.styled ? min(16, max(14, presentation.inset)) : 18) : 0
    }

    var disclosureSize: CGFloat { min(16, expanderWidth - 2) }

    func expanderRect(_ i: Int) -> CGRect? {
        let item = model.rows[i].item
        guard expanderWidth > 0, item.isBrowsableFolder, !model.isKnownEmpty(item) else { return nil }
        let f = frames[i]
        let x = f.minX + CGFloat(model.rows[i].depth) * Self.indentPerLevel
        let size = disclosureSize
        return CGRect(x: x, y: f.midY - size / 2, width: size, height: size)
    }

    func nameTextRect(_ i: Int) -> CGRect {
        let f = frames[i]
        let ir = iconRect(i)
        switch mode {
        case .icons:
            let gap = gallery ? Self.pad + 10 : Self.pad
            return CGRect(
                x: f.minX + 2 * Self.pad, y: ir.maxY + gap, width: f.width - 4 * Self.pad,
                height: f.maxY - ir.maxY - gap)
        case .compact:
            return CGRect(x: ir.maxX + 6, y: f.minY, width: f.maxX - ir.maxX - 10, height: f.height)
        case .details:
            let nameW = columnWidths[.name] ?? 200
            let x = ir.maxX + presentation.nameGap
            return CGRect(x: x, y: f.minY, width: max(0, f.minX + nameW - x - 6), height: f.height)
        case .columns:
            let gap = presentation.styled ? presentation.nameGap : 6
            return CGRect(x: ir.maxX + gap, y: f.minY, width: max(0, f.maxX - Self.chevronWidth - 4 - ir.maxX - gap), height: f.height)
        }
    }

    /// The rounded "selection rect" (what gets highlighted) for an item, sized to the name as drawn.
    func highlightRect(_ i: Int) -> CGRect {
        let f = frames[i]
        let name = model.displayName(for: model.rows[i].item)
        switch mode {
        case .icons:
            let tr = nameTextRect(i)
            let size = iconsLabel(name, width: tr.width, maxLines: maxLabelLines).size
            let textW = max(size.width, gallery ? iconRect(i).width + 8 : iconSize) + 8
            let rolesH = CGFloat(model.props.roles(for: .icons).count) * lineHeight
            let h = (tr.minY - f.minY) + size.height + rolesH + 4
            let w = min(f.width - 4, max(iconSize + 12, textW))
            return CGRect(x: f.midX - w / 2, y: f.minY + 1, width: w, height: min(f.height - 2, h))
        case .compact:
            let tr = nameTextRect(i)
            let w = min(f.width - 2, (tr.minX - f.minX) + textWidth(name) + 8)
            return CGRect(x: f.minX + 1, y: f.minY + 1, width: w, height: f.height - 2)
        case .details:
            let ir = iconRect(i)
            if Settings.shared.detailsHighlightEntireRow {
                if presentation.styled {
                    // Tree controls stay outside the selection in both the expanded and collapsed states.
                    let start = expanderRect(i)?.maxX ?? f.minX
                    return CGRect(x: start, y: f.minY, width: max(0, f.maxX - start), height: f.height)
                }
                let x = ir.minX - 6
                return CGRect(x: x, y: f.minY + 1, width: f.maxX - x, height: f.height - 2)
            }
            let tr = nameTextRect(i)
            return CGRect(x: ir.minX - 2, y: f.minY + 1, width: tr.minX - ir.minX + textWidth(name) + 8, height: f.height - 2)
        case .columns:
            // Finder highlights the whole row of a column.
            return f.insetBy(dx: 0, dy: presentation.styled ? 2 : 0.5)
        }
    }

    func markerRect(_ i: Int) -> CGRect {
        let ir = iconRect(i)
        let s: CGFloat = mode == .icons ? (iconSize >= 128 ? 22 : (iconSize >= 48 ? 18 : 14)) : 14
        if mode == .icons { return CGRect(x: ir.minX, y: ir.minY, width: s, height: s) }
        return CGRect(x: ir.minX - 1, y: ir.midY - s / 2, width: s, height: s)
    }

    // MARK: - Hit testing

    func index(at p: CGPoint) -> Int? {
        let candidates = candidateIndexes(in: CGRect(origin: p, size: .zero).insetBy(dx: -1, dy: -1)).filter { !hiddenItems.contains($0) }
        switch mode {
        case .details where Settings.shared.detailsClickAnywhere:
            return candidates.first { frames[$0].insetBy(dx: -Self.sidePadding, dy: 0).contains(p) }
        case .details:
            // "Click on icon or name only": the rest of the row is background (rubber band starts there).
            return candidates.first { i in
                if expanderRect(i)?.insetBy(dx: -2, dy: -2).contains(p) == true { return true }
                let ir = iconRect(i), tr = nameTextRect(i)
                let tw = textWidth(model.displayName(for: model.rows[i].item))
                return CGRect(x: ir.minX - 2, y: frames[i].minY, width: tr.minX - ir.minX + tw + 6, height: frames[i].height).contains(p)
            }
        default:
            return candidates.first { highlightRect($0).contains(p) }
        }
    }

    /// Indexes of items whose cells intersect a rect: a binary search on the sorted axis (y, or x in Compact),
    /// then a scan while cells can still intersect.
    func candidateIndexes(in rect: CGRect) -> [Int] {
        guard !frames.isEmpty else { return [] }
        if iconsLayout != nil { return frames.indices.filter { frames[$0].intersects(rect) } }
        let horizontal = mode == .compact
        let rowSlack = mode == .details ? -Self.sidePadding : 0
        var lo = 0, hi = frames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            let end = horizontal ? frames[mid].maxX : frames[mid].maxY
            if end < (horizontal ? rect.minX : rect.minY) { lo = mid + 1 } else { hi = mid }
        }
        var out: [Int] = []
        var i = lo
        while i < frames.count && (horizontal ? frames[i].minX <= rect.maxX : frames[i].minY <= rect.maxY) {
            if frames[i].insetBy(dx: rowSlack, dy: 0).intersects(rect) { out.append(i) }
            i += 1
        }
        return out
    }

    func rect(for url: URL) -> CGRect? {
        guard let i = model.index(of: url), i < frames.count else { return nil }
        return highlightRect(i)
    }

    func iconScreenRect(for url: URL) -> CGRect? {
        guard let i = model.index(of: url), i < frames.count, let w = window else { return nil }
        return w.convertToScreen(convert(iconRect(i), to: nil))
    }
}

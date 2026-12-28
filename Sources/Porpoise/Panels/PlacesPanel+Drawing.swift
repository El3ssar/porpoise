import AppKit
import PorpoiseCore
import PorpoiseServices

/// Shared by location tabs and Places. Other icon themes keep their own artwork.
@MainActor enum LocationGlyph {
    private static let symbols = [
        "view-split-left-right": "rectangle.split.2x1", "list-add": "plus", "media-eject": "eject", "airdrop": "airdrop", "user-home": "house",
        "user-desktop": "macwindow",
        "folder-documents": "doc", "folder-download": "arrow.down.circle",
        "folder-pictures": "photo", "folder-music": "music.note", "folder-videos": "film", "view-list-icons": "square.grid.2x2",
        "folder": "folder", "folder-cloud": "cloud", "document-open-recent": "clock", "folder-open-recent": "clock.arrow.circlepath",
        "drive-harddisk": "internaldrive", "drive-removable-media-usb": "externaldrive", "user-trash": "trash",
        "user-trash-full": "trash.fill", "network-workgroup": "network", "folder-network": "network", "folder-remote": "network",
    ]

    static func draw(_ name: String, in rect: CGRect, pointSize: CGFloat, color: NSColor, alpha: CGFloat = 1) -> Bool {
        guard DesignStyle.current != nil, DesignStyle.option("sidebarIcons", "files") == "symbols" else { return false }
        let theme = Settings.shared.appearancePreferences.iconTheme
        guard theme == "Native macOS" || theme == Icons.nativeColourTheme else { return false }
        let symbol = DesignStyle.symbol(name, symbols[name] ?? "")
        guard !symbol.isEmpty, let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return false }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular).applying(.init(paletteColors: [color]))
        let image = glyph.withSymbolConfiguration(config) ?? glyph
        // Wide symbols must not intrude on text or the eject target.
        let scale = min(1, (rect.width + 6) / max(1, image.size.width), (rect.height + 6) / max(1, image.size.height))
        let width = image.size.width * scale, height = image.size.height * scale
        let target = CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
        return true
    }
}
extension PlacesPanel {
    // MARK: Capacity and trash state

    func refreshCapacities() {
        if let snapshot { capacities = snapshot.capacities; return }
        guard !capacityQueryRunning else { capacityQueryPending = true; return }
        // Cloud accounts report their quota themselves (no file system to ask).
        var quotas: [URL: StorageCapacity] = [:]
        for a in PlacesModel.shared.accounts {
            guard let used = a.quotaUsed, let total = a.quotaTotal, total > 0, let first = a.entries.first else { continue }
            quotas[first.url] = StorageCapacity(used: used, total: total)
        }
        let volumes = rows.compactMap { row -> URL? in
            if case .entry(let e) = row.kind, e.isVolume, e.url.isFileURL { return e.url } else { return nil }
        }
        guard !volumes.isEmpty else { capacities = quotas; return }
        capacityQueryRunning = true
        Self.capacityQueue.async { [weak self] in
            var result = quotas
            for u in volumes {
                result[u] = StorageCapacity.volume(at: u)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.capacities = self.snapshot?.capacities ?? result
                self.capacityQueryRunning = false
                self.needsDisplay = true
                if self.capacityQueryPending { self.capacityQueryPending = false; self.refreshCapacities() }
            }
        }
    }

    /// Re-lists the Trash only when its modification date changes (this runs while drawing).
    private func trashIsFull() -> Bool { snapshot?.trashIsFull ?? !TrashInfo.isEmpty }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        let ctx = NSGraphicsContext.current?.cgContext
        // While a section folds or unfolds, its rows are only visible below its (moving) header.
        var clipTop: CGFloat?
        if let f = foldSection, foldProgress < 1, let h = rows.indices.first(where: { header(at: $0) == f.sec }) { clipTop = rect(of: h).maxY }
        let belowHeader = { (top: CGFloat) in CGRect(x: 0, y: top, width: self.bounds.width, height: max(0, self.bounds.height - top)) }
        // Folding rows first, so the rows below draw over them as they slide in.
        for g in foldGhosts {
            guard case .entry(let e) = g.row.kind else { continue }
            let y = g.fromY + (g.toY - g.fromY) * foldProgress
            ctx?.saveGState()
            if let top = clipTop { ctx?.clip(to: belowHeader(top)) }
            ctx?.setAlpha(1 - foldProgress)
            drawEntry(e, index: -1, in: CGRect(x: 0, y: y, width: bounds.width, height: g.row.height))
            ctx?.restoreGState()
        }
        for i in rows.indices {
            let r = rect(of: i)
            guard r.intersects(dirty) else { continue }
            let a = animatedAlpha(i)
            let clipped: Bool = {
                guard let top = clipTop, let f = foldSection, case .entry(let e) = rows[i].kind else { return false }
                return e.section == f.sec && r.minY < top
            }()
            if a < 1 || clipped {
                ctx?.saveGState()
                if a < 1 { ctx?.setAlpha(a) }
                if clipped, let top = clipTop { ctx?.clip(to: belowHeader(top)) }
            }
            switch rows[i].kind {
            case .header(let sec): drawHeader(sec, index: i, in: r)
            case .entry(let e): drawEntry(e, index: i, in: r)
            }
            if a < 1 || clipped { ctx?.restoreGState() }
        }
        drawInsertionMarker()
    }

    /// Finder-style section header: small, semibold, secondary color.
    private func drawHeader(_ sec: PlaceSection, index i: Int, in r: CGRect) {
        let styled = DesignStyle.current != nil
        let hovered = headerHover == i
        let attrs: [NSAttributedString.Key: Any] = [
            .font: styled
                ? NSFontManager.shared.convert(Theme.boldFont, toSize: max(10, Theme.fontSize - 1))
                : NSFont.systemFont(ofSize: Tokens.FontSize.small, weight: .semibold),
            .foregroundColor: Theme.windowTextInactive,
        ]
        if let account = PlacesModel.shared.account(for: sec) {
            drawAccountHeader(account, in: r, attrs: attrs)
        } else {
            (sec.rawValue as NSString).draw(at: CGPoint(x: styled ? 13 : Metrics.iconX, y: styled ? r.midY - 7 : r.minY + 9), withAttributes: attrs)
        }
        // Fold chevron (Finder shows it on hover; folded sections always show theirs).
        let collapsed = self.collapsed.contains(sec)
        let turning = foldSection?.sec == sec && foldProgress < 1
        guard styled || hovered || collapsed || turning, let img = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) else {
            return
        }
        let conf = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(.init(paletteColors: [Theme.windowTextInactive.withAlphaComponent(styled ? 1 : hovered ? 0.85 : 0.5)]))
        let c = img.withSymbolConfiguration(conf) ?? img
        // Pointing right when folded, down when open; turning in between while animating.
        var open: CGFloat = collapsed ? 0 : 1
        if turning, let f = foldSection { open = f.folding ? 1 - foldProgress : foldProgress }
        let box = CGRect(x: r.maxX - 26, y: r.minY + 8, width: 12, height: 12)
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: box.midX, yBy: box.midY)
        t.rotate(byDegrees: 90 * open)
        t.concat()
        c.draw(
            in: CGRect(x: -c.size.width / 2, y: -c.size.height / 2, width: c.size.width, height: c.size.height), from: .zero,
            operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A cloud account's header: provider mark, name and picture, and a glyph only when something's wrong.
    private func drawAccountHeader(_ a: AccountSection, in r: CGRect, attrs: [NSAttributedString.Key: Any]) {
        let mark: CGFloat = 12
        BrandMarks.image(a.brand, size: mark)?.draw(
            in: CGRect(x: Metrics.iconX, y: r.minY + 8, width: mark, height: mark), from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: true, hints: nil)
        let avatar: CGFloat = 15
        let glyph = Self.statusGlyph(a.status)
        let tx = Metrics.iconX + mark + 6
        // Room for the picture, the glyph and the fold chevron on the right.
        let reserve: CGFloat = 26 + avatar + 6 + (glyph == nil ? 0 : 18)
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        var a2 = attrs
        a2[.paragraphStyle] = p
        let title = a.title as NSString
        let width = min(ceil(title.size(withAttributes: a2).width), max(0, r.maxX - reserve - tx))
        title.draw(in: CGRect(x: tx, y: r.minY + 9, width: width, height: 15), withAttributes: a2)
        var x = tx + width + 6
        BrandMarks.avatar(a.avatar, name: a.displayName, email: a.email, size: avatar).draw(
            in: CGRect(x: x, y: r.minY + 7, width: avatar, height: avatar), from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: true, hints: nil)
        x += avatar + 5
        glyph?.draw(
            in: CGRect(x: x, y: r.minY + 8, width: 13, height: 13), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
            hints: nil)
    }

    /// Trouble only: offline (cloud with a slash) or the sign-in needs renewing (yellow triangle). Nothing when healthy.
    static func statusGlyph(_ s: AccountSection.Status) -> NSImage? {
        let (name, color): (String, NSColor)
        switch s {
        case .ok: return nil
        case .offline: (name, color) = ("icloud.slash", Theme.windowTextInactive)
        case .signInNeeded: (name, color) = ("exclamationmark.triangle.fill", .systemYellow)
        }
        let conf = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium).applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(conf)
    }

    private func drawEntry(_ e: PlaceEntry, index i: Int, in r: CGRect) {
        let current = isCurrent(e)
        let styled = DesignStyle.current != nil
        let active = styled && current && window?.isKeyWindow != false
        let emphasized = active && DesignStyle.option("selection", "solid") != "outline"
        drawBackground(current: current, emphasized: active, index: i, in: r)
        let iconSize = CGFloat(Settings.shared.placesIconSize)
        let alpha: CGFloat = e.hidden ? 0.45 : 1
        let iy = e.isVolume ? r.minY + (rowHeight - iconSize) / 2 + 1 : r.midY - iconSize / 2
        let iconRect = CGRect(x: Metrics.iconX, y: iy, width: iconSize, height: iconSize)
        if e.section == .tags,
            let c = (snapshot?.tagColors[e.title] ?? FinderTags.standard.first(where: { $0.name == e.title })?.color).flatMap(FinderTags.color)
        {
            c.setFill()
            NSBezierPath(ovalIn: iconRect.insetBy(dx: iconSize * 0.2, dy: iconSize * 0.2)).fill()
        } else {
            let name = e.icon == "user-trash" && trashIsFull() ? "user-trash-full" : e.icon
            let solid = styled ? emphasized : current && hasKeyFocus
            if !LocationGlyph.draw(
                name, in: iconRect, pointSize: max(10, iconSize - 1),
                color: emphasized ? Theme.selectionText : isFooter ? Theme.windowText : Theme.accent, alpha: alpha),
                let img = Icons.shared.image(
                    name, size: iconSize, selected: styled || Tokens.isNative ? solid : current, folder: e.url.isFileURL && !e.isVolume,
                    symbols: false)
            {
                if styled && name == "airdrop" && !solid && DesignStyle.option("sidebarIcons", "files") == "symbols"
                    && ["Native macOS", Icons.nativeColourTheme].contains(Settings.shared.presentationPreferences.iconTheme)
                {
                    drawTinted(img, in: iconRect, color: Theme.accent, alpha: alpha)
                } else if Tokens.isNative && current && !solid {
                    drawTinted(img, in: iconRect, color: Theme.accent, alpha: alpha)
                } else {
                    img.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
                }
            }
        }

        let tx = Metrics.iconX + iconSize + Metrics.iconTextGap
        let ejectW: CGFloat = e.isEjectable || isFooter ? Metrics.ejectTextReserve : 0
        let lh = Theme.font.ascender - Theme.font.descender
        let ty = e.isVolume ? r.minY + (rowHeight - lh) / 2 - 1 : r.midY - lh / 2 - 1
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: styled && current ? Theme.boldFont : Theme.font,
            .foregroundColor: (emphasized || Tokens.isNative && current && hasKeyFocus ? Theme.selectionText : Theme.windowText).withAlphaComponent(
                alpha),
            .paragraphStyle: p,
        ]
        let title = e.hidden ? e.title + " (hidden)" : e.title
        (title as NSString).draw(in: CGRect(x: tx, y: ty, width: r.width - tx - 14 - ejectW, height: lh + 3), withAttributes: attrs)

        if e.isVolume, !styled || e.isEjectable || capacities[e.url]?.severity != .normal, let c = capacities[e.url], c.total > 0 {
            let showsSummary = styled && e.isEjectable
            let bar = CGRect(
                x: tx, y: showsSummary ? r.minY + rowHeight + 1 : ty + lh + 4, width: max(0, r.width - tx - (showsSummary ? 21 : 16 + ejectW)),
                height: showsSummary ? 5 : 3)
            if emphasized {
                Theme.viewBackground.setFill()
                let track = bar.insetBy(dx: -1, dy: -1)
                NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
            }
            CapacityBar.draw(fraction: c.fraction, in: bar)
            if showsSummary {
                let summary = "\(FileFormat.size(c.free)) free of \(FileFormat.size(c.total))"
                (summary as NSString).draw(
                    in: CGRect(x: tx, y: bar.maxY + 7, width: max(0, r.width - tx - 8), height: Theme.fontSize + 2),
                    withAttributes: [
                        .font: Theme.smallFont, .foregroundColor: emphasized ? Theme.selectionText : Theme.windowTextInactive, .paragraphStyle: p,
                    ])
            }
        }
        if e.isEjectable {
            let s = Metrics.ejectIconSize
            let target = CGRect(x: r.maxX - (styled ? 32 : Metrics.ejectIconRightOffset), y: r.minY + (rowHeight - s) / 2, width: s, height: s)
            if LocationGlyph.draw(
                "media-eject", in: target, pointSize: Tokens.FontSize.small, color: emphasized ? Theme.selectionText : Theme.windowTextInactive)
            {
                return
            }
            guard let img = Icons.shared.image("media-eject", size: s, symbols: false) else { return }
            img.draw(
                in: target,
                from: .zero, operation: .sourceOver, fraction: hover == i ? 1 : 0.55, respectFlipped: true, hints: nil)
        }
    }

    /// The current place's glyph in one colour (the accent), like Finder's sidebar.
    private func drawTinted(_ image: NSImage, in rect: CGRect, color: NSColor, alpha: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
        color.setFill()
        rect.fill(using: .sourceAtop)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    /// Rounded, inset highlight like a Mac sidebar: current place, drop target or hover. The native theme's current
    /// place is the accent at 18% (grey in a window that isn't key), solid when the sidebar has the keyboard.
    private func drawBackground(current: Bool, emphasized: Bool, index i: Int, in r: CGRect) {
        let styled = DesignStyle.current != nil
        let pill = r.insetBy(dx: Metrics.pillInset, dy: styled ? 2 : 1)
        guard pill.width > 0 else { return }
        let radius = min(pill.height / 2, DesignStyle.metric("sidebarSelectionRadius", Metrics.pillRadius))
        if emphasized {
            DesignStyle.drawSelection(in: pill, radius: radius)
            if hasKeyFocus || dropIndex == i {
                let inner = pill.insetBy(dx: 2, dy: 2)
                (DesignStyle.option("selection", "solid") == "outline" ? Theme.windowText : Theme.selectionText).setStroke()
                NSBezierPath(roundedRect: inner, xRadius: max(0, radius - 2), yRadius: max(0, radius - 2)).stroke()
            }
            return
        }
        let fill: NSColor
        if styled && current && dropIndex != i {
            fill = Tokens.unemphasizedSelection
        } else if Tokens.isNative, current, !hasKeyFocus, dropIndex != i {
            fill = window?.isKeyWindow == false ? Tokens.unemphasizedSelection : Theme.accent.withAlphaComponent(0.18)
        } else if current && hasKeyFocus {
            fill = Theme.selection
        } else if current || dropIndex == i {
            fill = Theme.selection.withAlphaComponent(window?.isKeyWindow == false ? 0.35 : 0.62)
        } else if hover == i {
            fill = Theme.windowText.withAlphaComponent(0.07)
        } else {
            return
        }
        fill.setFill()
        NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius).fill()
    }

    /// The line where a dragged folder or place would be inserted; also at the end of a section.
    private func drawInsertionMarker() {
        if let sy = sectionInsertY {
            Theme.selectionAlternate.setFill()
            NSBezierPath(roundedRect: CGRect(x: 12, y: sy - 1, width: bounds.width - 24, height: 2), xRadius: 1, yRadius: 1).fill()
            return
        }
        guard let ins = dropInsertBefore else { return }
        let y: CGFloat
        if entry(at: ins) != nil {
            y = rows[ins].y
        } else if entry(at: ins - 1) != nil {
            y = rows[ins - 1].y + rows[ins - 1].height
        } else if entry(at: ins + 1) != nil {
            y = rows[ins + 1].y
        } else {
            return
        }
        Theme.selectionAlternate.setFill()
        NSBezierPath(roundedRect: CGRect(x: 12, y: y - 1, width: bounds.width - 24, height: 2), xRadius: 1, yRadius: 1).fill()
    }
}

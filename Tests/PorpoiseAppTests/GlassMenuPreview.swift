import AppKit

@testable import Porpoise

/// AppKit tracks popup menus in a separate window. Exercise the real menu items and AppKit's public
/// menu cells without taking focus or invoking actions. This component preview cannot verify tracking
/// or the system popup's background, placement and shadow.
@MainActor enum GlassMenuPreview {
    static func attach(_ menu: NSMenu, to view: NSView, at point: CGPoint, expanded: String? = nil) {
        let inset = Tokens.Space.s
        let entries = menu.items.filter { !$0.isHidden && !$0.isAlternate }
        let cells = entries.map { item -> NSMenuItemCell in
            let cell = NSMenuItemCell(textCell: item.title)
            cell.menuItem = item
            cell.font = NSFont.menuFont(ofSize: 0)
            cell.isEnabled = item.isEnabled
            cell.calcSize()
            return cell
        }
        let textWidth = entries.map { ($0.title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width }.max() ?? 0
        let customWidth = entries.compactMap { $0.view?.frame.width }.max() ?? 0
        let width = min(view.bounds.width, max(customWidth + 2 * inset, textWidth + 76, (cells.map { $0.cellSize.width }.max() ?? 0) + inset * 4))
        let heights = zip(entries, cells).map { item, cell in
            item.isSeparatorItem ? inset : max(item.view?.frame.height ?? 0, cell.cellSize.height + inset, 28)
        }
        let height = heights.reduce(inset * 2, +)
        let x = max(0, min(point.x, view.bounds.width - width))
        let top = max(0, min(point.y, view.bounds.height - height))
        let y = view.isFlipped ? top : view.bounds.height - top - height
        let box = NSVisualEffectView(frame: NSRect(x: x, y: y, width: width, height: height))
        box.blendingMode = .withinWindow
        box.material = .menu
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = Tokens.Radius.sheet
        box.layer?.masksToBounds = true
        view.addSubview(box)
        var offset = inset
        for (index, item) in entries.enumerated() {
            let cell = cells[index], h = heights[index]
            let row = NSControl(frame: NSRect(x: inset, y: height - offset - h, width: width - 2 * inset, height: h))
            if let custom = item.view {
                custom.setFrameOrigin(row.frame.origin)
                box.addSubview(custom)
                offset += h
                continue
            }
            row.cell = cell
            box.addSubview(row)
            // NSMenuItemCell reserves its title column only when inside the system's tracking window.
            if !item.isSeparatorItem {
                let text = NSTextField(labelWithString: item.title)
                text.font = cell.font
                text.textColor = item.isEnabled ? .labelColor : .disabledControlTextColor
                text.frame = CGRect(
                    x: row.frame.minX + 48, y: row.frame.midY - text.intrinsicContentSize.height / 2, width: max(0, row.frame.width - 62),
                    height: text.intrinsicContentSize.height)
                box.addSubview(text)
            }
            if let expanded, item.title == expanded, let submenu = item.submenu {
                cell.isHighlighted = true
                attach(submenu, to: view, at: CGPoint(x: x + width + Tokens.Space.xs, y: top + offset - inset))
            }
            offset += h
        }
    }
}

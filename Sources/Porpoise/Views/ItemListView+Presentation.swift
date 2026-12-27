import AppKit
import PorpoiseCore
import PorpoiseServices

/// The row renderer and hit testing share this snapshot. No theme lookups inside the per-file layout loop.
@MainActor struct ItemPresentation {
    let styled = DesignStyle.current != nil
    let adaptive = DesignStyle.option("detailColumns", "standard") == "adaptive"
    let striped = DesignStyle.option("rows", "striped") == "striped"
    let outline = DesignStyle.option("selection", "solid") == "outline"
    let radius = DesignStyle.metric("rowRadius", Tokens.Radius.row)
    let compactWidth = DesignStyle.metric("compactListWidth", 600)
    let inset = DesignStyle.metric("rowInset", 14)
    let nameGap = DesignStyle.metric("nameGap", 6)
    let density = DesignStyle.metric("density", 1)
    let rowHeight = DesignStyle.metric("rowHeight", 0)
    let splitRowHeight = DesignStyle.metric("splitRowHeight", 0)
    let iconWidth = DesignStyle.metric("rowIconSize", 0)
    let columnHeight = DesignStyle.metric("columnHeight", 0)
    let columnIcon = DesignStyle.metric("columnIconSize", 0)
    let compactIconWidth = DesignStyle.metric("splitRowIconSize", 0)
    let dateWidth = DesignStyle.metric("dateWidth", ItemRole.modificationTime.defaultColumnWidth)
    let sizeWidth = DesignStyle.metric("sizeWidth", ItemRole.size.defaultColumnWidth)
    let kindWidth = DesignStyle.metric("kindWidth", ItemRole.type.defaultColumnWidth)
    let heading: NSFont
    let label: NSFont
    let selectedLabel: NSFont
    let metadata: NSFont

    init() {
        let titleFont = DesignStyle.font(size: DesignStyle.metric("headerTextSize", Theme.fontSize))
        let weighted = titleFont.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.medium.rawValue]])
        heading = DesignStyle.current == nil ? Theme.font : NSFont(descriptor: weighted, size: titleFont.pointSize) ?? titleFont
        let custom = !Settings.shared.labelFontName.isEmpty || Settings.shared.labelFontSize != 13
        if DesignStyle.current == nil || custom {
            label = Settings.shared.labelFont
            selectedLabel = label
            metadata = label
        } else {
            let base = Theme.font
            label = NSFontManager.shared.convert(base, toSize: DesignStyle.metric("rowTextSize", base.pointSize))
            let traits = label.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue]])
            selectedLabel = NSFont(descriptor: traits, size: label.pointSize) ?? label
            metadata = NSFontManager.shared.convert(base, toSize: DesignStyle.metric("metadataSize", base.pointSize))
        }
    }

    /// The compact presentation drops Kind first. Persisted column widths and manually selected roles take precedence.
    func widths(compact: Bool) -> [ItemRole: CGFloat] {
        let size = compact ? (sizeWidth * 0.79).rounded() : sizeWidth
        let date = compact ? (dateWidth * 0.66).rounded() : dateWidth
        return [.size: size, .modificationTime: date, .type: kindWidth]
    }

    func height(compact: Bool, icon: CGFloat, line: CGFloat, padding: CGFloat) -> CGFloat {
        let content = max(icon, line, ceil(metadata.ascender - metadata.descender + metadata.leading))
        let target = compact ? splitRowHeight : rowHeight
        return max(content + padding * 2, (target * density).rounded() + 2 * (padding - CGFloat(ViewDensity.normal.padding)))
    }
}

extension ItemListView {
    func columnTitle(for role: ItemRole) -> String {
        guard adaptiveDetails else { return role.title }
        switch role {
        case .modificationTime: return "Date Modified"
        case .type: return "Kind"
        default: return role.title
        }
    }
}

import AppKit
import PorpoiseCore
import PorpoiseServices
import QuickLookThumbnailing

/// Shared floating surface for ongoing jobs and their decisions.
final class TransferSurface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        guard DesignStyle.current != nil, !DesignStyle.opaque, DesignStyle.option("material", "opaque") == "frost",
            let base = Theme.panelBackground.usingColorSpace(.sRGB),
            let top = base.blended(withFraction: effectiveAppearance.isDark ? 0.12 : 0.38, of: Theme.viewBackground),
            let bottom = base.blended(withFraction: 0.16, of: Theme.windowBackground),
            let gradient = NSGradient(starting: top, ending: bottom)
        else { Theme.panelBackground.setFill(); bounds.fill(); return }
        gradient.draw(in: bounds, angle: -58)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        Theme.whenChanged(self) { [weak self] in self?.needsDisplay = true }
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Never materialize remote content or derive a path from worker-supplied progress text.
final class TransferThumbnail: NSImageView {
    private var request: QLThumbnailGenerator.Request?
    func show(_ item: FileItem?, fallback: NSImage?, size: CGFloat, cachedOnly: Bool = false) {
        if let request { QLThumbnailGenerator.shared.cancel(request) }
        request = nil
        image = fallback
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = Tokens.Radius.small
        imageScaling = .scaleProportionallyUpOrDown
        guard let item, item.url.isFileURL, !item.isSymlink, Thumbnails.wantsPreview(item),
            let epoch = FileOperationsController.shareReadGeneration(item.url)
        else { return }
        if let preview = Thumbnails.shared.cachedPreview(for: item, near: size) {
            image = preview
            return
        }
        // Only the explicit side-by-side comparison may ask Quick Look for new work.
        guard !cachedOnly else { return }
        let url = item.url
        let query = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: 2, representationTypes: .thumbnail)
        request = query
        QLThumbnailGenerator.shared.generateBestRepresentation(for: query) { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self, self.request === query, let result, FileOperationsController.shareReadGeneration(url) == epoch else { return }
                self.image = result.nsImage
                self.request = nil
            }
        }
    }

    deinit { if let request { QLThumbnailGenerator.shared.cancel(request) } }
}

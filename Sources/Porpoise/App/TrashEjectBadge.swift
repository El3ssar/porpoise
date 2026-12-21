import AppKit
import PorpoiseServices

/// The Dock turns its Trash into Eject only while Finder drags a disk. While a disk Porpoise can eject is dragged, its
/// own Eject symbol sits on the Trash instead: a click-through window over the Trash tile, which it finds through
/// Accessibility once and then follows at every display refresh (the Dock magnifies and slides). Drops pass through to
/// the Dock, which ejects as before. Without the Accessibility permission, the dragged picture carries the badge instead.
@MainActor final class TrashEjectBadge: NSObject {
    static let shared = TrashEjectBadge()

    /// Porpoise's blue Eject symbol: the app icon's gradient, shine and sea, outlined in white for any Dock.
    static let image: NSImage = {
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="256" height="256" viewBox="0 0 256 256"><defs>
            <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#6aaef5"/><stop offset="1" stop-color="#2d6cc9"/></linearGradient>
            <linearGradient id="shine" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#ffffff" stop-opacity=".45"/><stop offset=".5" stop-color="#ffffff" stop-opacity="0"/></linearGradient>
            <linearGradient id="deep" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2a62b8"/><stop offset="1" stop-color="#173f86"/></linearGradient>
            <filter id="sh" x="-30%" y="-30%" width="160%" height="160%"><feDropShadow dx="0" dy="6" stdDeviation="7" flood-color="#0b2f66" flood-opacity=".45"/></filter>
            <clipPath id="glyph"><path d="M 128 34 Q 137 34 143 42 L 216 136 Q 225 148 210 150 L 46 150 Q 31 148 40 136 L 113 42 Q 119 34 128 34 Z"/>
            <rect x="40" y="172" width="176" height="40" rx="14"/></clipPath></defs>
            <g filter="url(#sh)"><path d="M 128 34 Q 137 34 143 42 L 216 136 Q 225 148 210 150 L 46 150 Q 31 148 40 136 L 113 42 Q 119 34 128 34 Z" fill="url(#bg)"/>
            <rect x="40" y="172" width="176" height="40" rx="14" fill="url(#bg)"/></g>
            <g clip-path="url(#glyph)"><rect x="0" y="0" width="256" height="256" fill="url(#shine)"/>
            <path d="M 0 122 A 130 130 0 0 0 70 126 A 340 340 0 0 1 186 126 A 130 130 0 0 0 256 122 L 256 256 L 0 256 Z" fill="url(#deep)" fill-opacity=".45"/></g>
            <g fill="none" stroke="#ffffff" stroke-opacity=".7" stroke-width="3"><path d="M 128 34 Q 137 34 143 42 L 216 136 Q 225 148 210 150 L 46 150 Q 31 148 40 136 L 113 42 Q 119 34 128 34 Z"/>
            <rect x="40" y="172" width="176" height="40" rx="14"/></g></svg>
            """
        return NSImage(data: Data(svg.utf8)) ?? NSImage()
    }()

    /// The share of the Trash tile the symbol covers, centred on it.
    nonisolated static let scale: CGFloat = 0.55

    /// Porpoise may read the Dock's Trash (System Settings › Privacy & Security › Accessibility).
    static var canFollowTrash: Bool { AXIsProcessTrusted() }

    /// Asks macOS for the permission, which shows its own prompt the first time.
    static func requestPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// Where the symbol goes for a Trash tile in Accessibility's coordinates (origin at the top left of the main
    /// display): in AppKit's screen coordinates, or nil while the Trash isn't on any display (a hidden Dock).
    nonisolated static func badgeFrame(trash: CGRect, mainHeight: CGFloat, screens: [CGRect]) -> NSRect? {
        guard trash.width > 0, trash.height > 0 else { return nil }
        let side = min(trash.width, trash.height) * scale
        let frame = NSRect(x: trash.midX - side / 2, y: mainHeight - trash.midY - side / 2, width: side, height: side)
        return screens.contains { $0.contains(frame) } ? frame : nil
    }

    /// A dragged disk's picture with the symbol in its lower right corner (without the permission).
    static func badged(_ icon: NSImage, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            icon.draw(in: rect)
            let side = rect.width * 0.5
            image.draw(in: NSRect(x: rect.maxX - side, y: rect.minY, width: side, height: side))
            return true
        }
    }

    private var window: NSPanel?
    private var link: CADisplayLink?
    private var trash: AXUIElement?

    /// A drag of ejectable disks started. Nothing happens without the permission or with the setting off.
    func show() {
        guard Settings.shared.desktopEjectBadge, Self.canFollowTrash, link == nil, let screen = NSScreen.screens.first else { return }
        let window = self.window ?? makeWindow()
        self.window = window
        let link = screen.displayLink(target: self, selector: #selector(follow(_:)))
        // Drags run the event-tracking run loop mode.
        link.add(to: .main, forMode: .common)
        self.link = link
        follow(link)
    }

    func hide() {
        link?.invalidate()
        link = nil
        trash = nil
        window?.orderOut(nil)
    }

    var isShown: Bool { window?.isVisible == true }

    private func makeWindow() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = NSImageView(image: Self.image)
        view.imageScaling = .scaleProportionallyUpOrDown
        panel.contentView = view
        return panel
    }

    @objc private func follow(_ link: CADisplayLink) {
        guard let window, let frame = trashFrame(),
            let badge = Self.badgeFrame(trash: frame, mainHeight: NSScreen.screens.first?.frame.height ?? 0, screens: NSScreen.screens.map(\.frame))
        else {
            window?.orderOut(nil)
            return
        }
        if window.frame != badge { window.setFrame(badge, display: false) }
        if !window.isVisible { window.orderFrontRegardless() }
    }

    /// Found once per drag, then only its position and size are read (a few microseconds).
    private func trashFrame() -> CGRect? {
        func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
            var result: AnyObject?
            return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
        }
        if trash == nil, let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let app = AXUIElementCreateApplication(dock.processIdentifier)
            for list in value(app, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                for item in value(list, kAXChildrenAttribute) as? [AXUIElement] ?? []
                where value(item, kAXSubroleAttribute) as? String == "AXTrashDockItem" {
                    trash = item
                }
            }
        }
        guard let trash, let position = value(trash, kAXPositionAttribute), let size = value(trash, kAXSizeAttribute),
            CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else {
            trash = nil
            return nil
        }
        var origin = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }
}

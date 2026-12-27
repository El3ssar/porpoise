import AVKit
import AppKit
import ImageIO
import PorpoiseCore
import PorpoiseServices
import Quartz

/// An app-owned material shell. Public Quick Look content stays inset and cannot replace the glass root.
final class SpacePreviewPanel: NSPanel, NSWindowDelegate, MaterialBackedWindow {
    let material = TintedMaterialView(material: .hudWindow)
    let code = CodePreviewView(frame: .zero)
    private let body = NSView()
    private let closePreview = NSButton(
        image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close Preview")!, target: nil, action: nil)
    private let photo = NSButton()
    private var photoTask: Task<Void, Never>?
    private var styled: Bool { DesignStyle.current != nil }
    private var quickLook: QLPreviewView?
    private let video = AVPlayerView()
    private let folderIcon = NSImageView()
    private let playback = CloudPlaybackSession()
    var localQuickLook: ((URL) -> Void)?
    private var shareEpoch: UInt64?
    let status = NSTextField(labelWithString: "")
    private let heading = NSTextField(labelWithString: "")
    private let indexLabel = NSTextField(labelWithString: "")
    private let previous = NSButton(title: "‹", target: nil, action: nil)
    private let next = NSButton(title: "›", target: nil, action: nil)
    private let openWith = NSButton(title: "Open With", target: nil, action: nil)
    private let share = NSButton(
        image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share")!, target: nil, action: nil)
    private let fullScreen = NSButton(
        image: NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Full Screen")!, target: nil, action: nil)
    private let source = PreviewSource.Session()
    private var generation = UUID()
    private var items: [FileItem] = []
    private(set) var itemIndex = 0
    private(set) var state = "empty"
    private let zoom = Animator(name: "preview.open")
    private var zoomTarget: NSRect?
    var onArrow: ((NSEvent) -> Void)?
    var onOpenWith: ((FileItem, URL) -> Void)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: DesignStyle.current == nil ? 860 : 890, height: DesignStyle.current == nil ? 600 : 652),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        hidesOnDeactivate = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        collectionBehavior = [.fullScreenPrimary]
        minSize = NSSize(width: 560, height: 360)
        delegate = self
        contentView = material
        material.state = .active
        material.addSubview(body)
        heading.font = Tokens.font(.headline)
        heading.lineBreakMode = .byTruncatingMiddle
        indexLabel.font = Tokens.font(.footnote, digits: true)
        indexLabel.alignment = .center
        indexLabel.textColor = .secondaryLabelColor
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        [heading, indexLabel, previous, next, openWith, share, fullScreen].forEach(material.addSubview)
        material.addSubview(closePreview)
        closePreview.target = self
        closePreview.action = #selector(closePanel)
        closePreview.isBordered = false
        closePreview.toolTip = "Close Preview"
        closePreview.setAccessibilityLabel("Close Preview")
        photo.isBordered = false
        photo.imagePosition = .imageOnly
        photo.imageScaling = .scaleProportionallyUpOrDown
        photo.target = self
        photo.action = #selector(openFullPreview)
        photo.toolTip = "Show Quick Look controls"
        photo.setAccessibilityLabel("Show Quick Look controls")
        photo.isHidden = true
        [photo, code, video, folderIcon, status].forEach(body.addSubview)
        folderIcon.imageScaling = .scaleProportionallyDown
        folderIcon.setAccessibilityLabel("Folder preview")
        folderIcon.isHidden = true
        video.controlsStyle = .floating
        code.isHidden = true; video.isHidden = true
        for (button, action) in [
            (previous, #selector(previousItem)), (next, #selector(nextItem)), (openWith, #selector(showOpenWith)),
            (share, #selector(shareItem)), (fullScreen, #selector(enterFullScreen)),
        ] {
            button.target = self; button.action = action; button.bezelStyle = .texturedRounded
        }
        previous.setAccessibilityLabel("Previous selected item")
        next.setAccessibilityLabel("Next selected item")
        code.onCompletion = { [weak self] success in
            guard let self else { return }
            self.state = success ? "code" : "quicklook"
            if !success, let url = self.currentLocal { self.showQuickLook(url) }
        }
        Theme.whenChanged(self) { [weak self] in
            self?.backgroundColor = .clear
            self?.heading.textColor = Theme.windowText
            self?.styleControls()
        }
    }

    @objc private func closePanel() { close() }

    private func styleControls() {
        let custom = styled
        closePreview.isHidden = !custom
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(type)?.isHidden = custom
        }
        heading.font = custom ? DesignStyle.font(size: 14, weight: .semibold) : Tokens.font(.headline)
        heading.alignment = custom ? .center : .natural
        previous.title = custom ? "" : "‹"
        next.title = custom ? "" : "›"
        for (button, name, size) in [
            (previous, "chevron.left", 13), (next, "chevron.right", 13),
            (fullScreen, "arrow.up.left.and.arrow.down.right", 13), (share, "square.and.arrow.up", 15),
        ] {
            button.isBordered = !custom
            button.contentTintColor = custom ? Theme.windowText : nil
            if !custom && (button === previous || button === next) {
                button.image = nil
                button.imagePosition = .noImage
            } else {
                button.imagePosition = .imageOnly
                button.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
                    .init(pointSize: CGFloat(size), weight: .medium))
            }
        }
        fullScreen.setAccessibilityLabel("Full Screen")
        share.setAccessibilityLabel("Share")
        closePreview.contentTintColor = Theme.windowTextInactive
        openWith.bezelStyle = custom ? .rounded : .texturedRounded
        material.material = custom ? .popover : .hudWindow
        material.layer?.cornerRadius = custom ? 20 : 0
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = custom
        body.wantsLayer = true
        body.layer?.cornerRadius = custom ? 12 : 0
        body.layer?.cornerCurve = .continuous
        body.layer?.masksToBounds = custom
        layoutContent()
    }

    private var currentLocal: URL?
    required init?(coder: NSCoder) { fatalError() }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        layoutContent()
    }

    private func layoutContent() {
        let r = material.bounds
        let custom = styled
        body.frame =
            custom
            ? NSRect(x: 11, y: 12, width: max(0, r.width - 22), height: max(0, r.height - 69))
            : NSRect(x: 18, y: 18, width: max(0, r.width - 36), height: max(0, r.height - 86))
        for view in body.subviews { view.frame = body.bounds }
        status.frame = NSRect(x: 12, y: body.bounds.midY - 14, width: max(0, body.bounds.width - 24), height: 28)
        indexLabel.isHidden = custom && (items.count < 2 || r.width < 740)
        if custom {
            let y = r.height - 28
            closePreview.frame = CGRect(x: 11, y: y - 14, width: 30, height: 28)
            fullScreen.frame = CGRect(x: 41, y: y - 14, width: 30, height: 28)
            previous.frame = CGRect(x: 88, y: y - 14, width: 30, height: 28)
            next.frame = CGRect(x: 121, y: y - 14, width: 30, height: 28)
            indexLabel.frame = CGRect(x: 154, y: y - 9, width: 74, height: 18)
            let inset: CGFloat = indexLabel.isHidden ? 187 : 234
            heading.frame = CGRect(x: inset, y: y - 10, width: max(0, r.width - 2 * inset), height: 20)
            share.frame = CGRect(x: r.width - 177, y: y - 15, width: 34, height: 30)
            openWith.frame = CGRect(x: r.width - 132, y: y - 15, width: 113, height: 30)
            return
        }
        let y = r.height - 61
        previous.frame = NSRect(x: 18, y: y, width: 28, height: 26)
        indexLabel.frame = NSRect(x: 48, y: y + 4, width: 66, height: 18)
        next.frame = NSRect(x: 116, y: y, width: 28, height: 26)
        heading.frame = NSRect(x: 156, y: y + 4, width: max(0, r.width - 388), height: 20)
        openWith.frame = NSRect(x: r.width - 220, y: y, width: 104, height: 26)
        share.frame = NSRect(x: r.width - 106, y: y, width: 38, height: 26)
        fullScreen.frame = NSRect(x: r.width - 58, y: y, width: 38, height: 26)
    }

    private weak var browser: RootView?
    private let focusShade = SheetShade()

    func setPreviewOwner(_ parent: NSWindow) {
        browser = parent.contentView as? RootView
        if isKeyWindow { refreshFocusShade() }
    }

    private func refreshFocusShade() {
        focusShade.removeFromSuperview()
        guard let browser, styled else { return }
        focusShade.role = .previewScrim
        focusShade.show(on: browser)
    }

    func windowDidBecomeKey(_ notification: Notification) { refreshFocusShade() }
    func windowDidResignKey(_ notification: Notification) { focusShade.removeFromSuperview() }

    func windowDidResize(_ notification: Notification) { layoutContent() }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if event.keyCode == 53 || event.keyCode == 49 { close(); return }
            if [123, 124, 125, 126].contains(event.keyCode) { onArrow?(event); return }
        }
        super.sendEvent(event)
    }

    func setPreviewItems(_ items: [FileItem]) {
        guard !items.isEmpty else { close(); return }
        let changed = self.items.map(\.url) != items.map(\.url)
        let old = self.items[safe: itemIndex]
        self.items = items
        if changed { itemIndex = 0 }
        let current = items[safe: itemIndex]
        let modified = old?.modificationDate != current?.modificationDate || old?.size != current?.size
        let epoch = current.flatMap { FileOperationsController.shareReadGeneration($0.url) }
        if changed || modified || state == "empty" || epoch != shareEpoch || epoch == nil {
            shareEpoch = epoch
            loadCurrent()
        }
    }

    func show(_ items: [FileItem], relativeTo parent: NSWindow, source: NSRect = .zero) {
        guard !items.isEmpty else { close(); return }
        setPreviewOwner(parent)
        setPreviewItems(items)
        if !isVisible {
            let target = NSRect(
                x: parent.frame.midX - frame.width / 2, y: parent.frame.midY - frame.height / 2, width: frame.width, height: frame.height)
            let animated = !source.isEmpty && !Animator.reducesMotion()
            let scale = animated ? max(source.width / target.width, source.height / target.height) : 1
            let start =
                animated
                ? NSRect(
                    x: source.midX - target.width * scale / 2, y: source.midY - target.height * scale / 2,
                    width: target.width * scale, height: target.height * scale) : target
            zoomTarget = animated ? target : nil
            setFrame(start, display: false)
            alphaValue = animated ? 0 : 1
            makeKeyAndOrderFront(nil)
            if animated {
                zoom.run(
                    duration: Motion.previewZoom,
                    step: { [weak self] p in
                        self?.setFrame(
                            NSRect(
                                x: start.minX + (target.minX - start.minX) * p,
                                y: start.minY + (target.minY - start.minY) * p,
                                width: start.width + (target.width - start.width) * p,
                                height: start.height + (target.height - start.height) * p), display: true)
                        self?.alphaValue = p
                    },
                    completion: { [weak self] in
                        self?.alphaValue = 1; self?.zoomTarget = nil
                    })
            }
        }
        layoutContent()
    }

    @objc private func previousItem() { move(-1) }
    @objc private func nextItem() { move(1) }
    func move(_ delta: Int) {
        let index = min(max(0, itemIndex + delta), max(0, items.count - 1))
        guard index != itemIndex else { return }
        itemIndex = index; loadCurrent()
    }

    private func clearContent() {
        generation = UUID()
        photoTask?.cancel()
        photoTask = nil
        photo.image = nil
        photo.isHidden = true
        code.cancel(); code.isHidden = true
        playback.stop(); video.player = nil; video.isHidden = true
        folderIcon.image = nil; folderIcon.isHidden = true
        quickLook?.previewItem = nil; quickLook?.close(); quickLook?.removeFromSuperview(); quickLook = nil
        currentLocal = nil
        source.cancel()
    }

    private func showOfflineShare() {
        clearContent()
        shareEpoch = nil
        status.stringValue = "This share is offline."
        status.isHidden = false
        state = "offline"
        share.isEnabled = false
        openWith.isEnabled = false
    }

    private func loadCurrent() {
        guard let item = items[safe: itemIndex] else { return clearContent() }
        // A disconnected item is still part of the selection. Keep the next reachable item navigable.
        title = item.name; heading.stringValue = item.name
        heading.toolTip = item.name
        layoutContent()
        indexLabel.stringValue = "\(itemIndex + 1) of \(items.count)"
        previous.isEnabled = itemIndex > 0; next.isEnabled = itemIndex + 1 < items.count
        guard let epoch = FileOperationsController.shareReadGeneration(item.url) else { return showOfflineShare() }
        clearContent()
        shareEpoch = epoch
        share.isEnabled = SharingPreparation.supports([item.url])
        openWith.isEnabled = item.url.isFileURL || !item.isDirectory
        status.stringValue = "Loading preview…"; status.isHidden = false
        state = "loading"
        let id = generation
        // A folder preview must not recursively download/extract its children just to show an icon.
        if item.isDirectory, !item.url.isFileURL {
            folderIcon.image = Icons.shared.image("folder", size: 128)
            folderIcon.isHidden = false; status.isHidden = true; state = "folder"
            return
        }
        if let cloud = RemoteFS.provider(for: item.url) as? CloudFileProvider, item.utType?.conforms(to: .audiovisualContent) == true {
            video.isHidden = false
            playback.onPlayer = { [weak self] player, _ in
                guard let self, self.generation == id else { return }
                self.video.player = player; player.play()
            }
            playback.onStatus = { [weak self] state in
                guard let self, self.generation == id else { return }
                switch state {
                case .loading: self.status.stringValue = "Loading preview…"
                case .buffering: self.status.stringValue = "Buffering…"
                case .ready: self.status.stringValue = ""; self.state = "media"
                case .unavailable: self.status.stringValue = "Playback unavailable"; self.state = "unavailable"
                }
            }
            playback.start { try await cloud.playback(item.url) }
            return
        }
        source.load(item.url) { [weak self] result in
            guard let self, self.generation == id else { return }
            guard self.availableItem != nil else { return self.showOfflineShare() }
            switch result {
            case .success(let local): self.present(local, item: item)
            case .failure: self.status.stringValue = "Preview unavailable"; self.state = "unavailable"
            }
        }
    }

    private func present(_ local: URL, item: FileItem) {
        currentLocal = local
        status.isHidden = true
        if CodePreviewView.supports(item) {
            quickLook?.isHidden = true
            code.isHidden = false
            code.load(local, filename: item.name, materializeDataless: true)
        } else if styled, localQuickLook == nil, item.url.isFileURL, !item.isSymlink,
            shareEpoch == 0, ["png", "jpg", "jpeg"].contains(item.fileExtension.lowercased())
        {
            loadPhoto(local)
        } else {
            showQuickLook(local)
        }
    }

    /// Keep a still image edge to edge. Use system Quick Look for animation, other formats
    /// and on activation of the picture, where all its native controls remain available.
    private func loadPhoto(_ local: URL) {
        let request = generation
        status.isHidden = false
        photoTask = Task { [weak self] in
            let image = await Self.readPhoto(local)
            guard !Task.isCancelled, let self, self.generation == request else { return }
            self.photoTask = nil
            guard self.availableItem != nil else { return self.showOfflineShare() }
            guard let image else { return self.showQuickLook(local) }
            self.photo.image = NSImage(cgImage: image, size: .zero)
            self.photo.isHidden = false
            self.status.isHidden = true
            self.state = "photo"
        }
    }

    nonisolated private static func readPhoto(_ url: URL) async -> CGImage? {
        var info = stat()
        guard !Task.isCancelled, FileOperationsController.shareReadGeneration(url) == 0,
            lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            CGImageSourceGetCount(source) == 1, !Task.isCancelled
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2560,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
    }

    @objc private func openFullPreview() {
        guard let currentLocal, availableItem != nil else { return showOfflineShare() }
        photo.isHidden = true
        photo.image = nil
        showQuickLook(currentLocal)
    }

    private func showQuickLook(_ local: URL) {
        code.isHidden = true
        guard let shareEpoch, FileOperationsController.shareReadGeneration(local) == shareEpoch,
            FileOperationsController.allowsShareRead(local, kind: "quickLook")
        else { return showOfflineShare() }
        if let localQuickLook { localQuickLook(local); state = "quicklook"; return }
        if quickLook == nil {
            guard let view = QLPreviewView(frame: body.bounds, style: .normal) else {
                status.isHidden = false; status.stringValue = "Preview unavailable"; state = "unavailable"
                return
            }
            view.shouldCloseWithWindow = false
            view.autoresizingMask = [.width, .height]
            body.addSubview(view, positioned: .below, relativeTo: status)
            quickLook = view
        }
        quickLook?.isHidden = false
        quickLook?.previewItem = local as NSURL
        state = "quicklook"  // Public API exposes assignment, not a ready callback.
    }

    @objc private func enterFullScreen() { toggleFullScreen(nil) }
    private var availableItem: FileItem? {
        guard let item = items[safe: itemIndex], let shareEpoch,
            FileOperationsController.shareReadGeneration(item.url) == shareEpoch
        else { return nil }
        return item
    }

    @objc private func shareItem() {
        guard let item = availableItem else { return }
        SharingCoordinator.shared.share([item.url], mode: .picker, from: share)
    }
    @objc private func showOpenWith() {
        guard let item = availableItem else { return }
        let menu = NSMenu()
        let applications = item.utType.map { NSWorkspace.shared.urlsForApplications(toOpen: $0) } ?? []
        for app in applications.prefix(20) {
            let entry = NSMenuItem(title: MainWindowController.appName(app), action: #selector(openInApplication(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = (generation, app)
            menu.addItem(entry)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let other = NSMenuItem(title: "Other Application…", action: #selector(chooseApplication(_:)), keyEquivalent: "")
        other.target = self; other.representedObject = generation
        menu.addItem(other)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: openWith)
    }
    @objc private func chooseApplication(_ sender: NSMenuItem) {
        let request = generation
        guard (sender.representedObject as? UUID) == request, availableItem != nil else { return }
        let chooser = NSOpenPanel()
        chooser.allowedContentTypes = [.application]
        chooser.directoryURL = URL(fileURLWithPath: "/Applications")
        chooser.prompt = "Open"
        chooser.beginSheetModal(for: self) { [weak self] response in
            guard response == .OK, let app = chooser.url, let self,
                self.generation == request, let item = self.availableItem
            else { return }
            self.onOpenWith?(item, app)
        }
    }

    @objc private func openInApplication(_ sender: NSMenuItem) {
        guard let (request, app) = sender.representedObject as? (UUID, URL),
            request == generation, let item = availableItem
        else { return }
        onOpenWith?(item, app)
    }

    func windowWillClose(_ notification: Notification) {
        focusShade.removeFromSuperview(); browser = nil
        zoom.stop(); alphaValue = 1
        if let zoomTarget { setFrame(zoomTarget, display: false) }
        zoomTarget = nil
        clearContent(); items = []; state = "empty"
    }
}

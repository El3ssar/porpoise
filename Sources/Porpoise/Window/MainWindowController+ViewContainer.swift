import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices
import Quartz

// MARK: - ViewContainerDelegate

extension MainWindowController {
    func containerDidBecomeActive(_ c: ViewContainer) {
        guard tabs.indices.contains(current) else { return }
        if tab.secondary === c && !tab.activeIsSecondary {
            tab.setActive(secondary: true); syncToActiveView()
        } else if tab.primary === c && tab.activeIsSecondary {
            tab.setActive(secondary: false); syncToActiveView()
        }
        AppDelegate.shared.sessionChanged()
    }

    func containerDidChangeURL(_ c: ViewContainer) {
        if c === view { spacePreview?.close() }
        linkedNavigationChanged(c)
        AppDelegate.shared.sessionChanged()
        if c === view || tab.containers.contains(where: { $0 === c }) {
            syncToActiveView()
        } else if allContainers.contains(where: { $0 === c }) {
            updateTabBar()
        }  // a background tab's title
    }

    func containerAirDropPeer(_ c: ViewContainer) -> ViewContainer? {
        tabs.first(where: { $0.containers.contains(where: { $0 === c }) })?.containers.first(where: { $0 !== c })
    }
    func container(_ c: ViewContainer, shareWithAirDrop urls: [URL], from anchor: NSView) {
        SharingCoordinator.shared.share(urls, mode: .airDrop, from: anchor)
    }
    func containerSelectionChanged(_ c: ViewContainer) {
        guard tabs.indices.contains(current) else { return }
        for pane in tab.containers where pane.showsAirDrop { pane.refreshAirDropSelection() }
        if c === view {
            toolbar.updateSharingAvailability(in: self)
            if showInformation { information.show(hovered: nil, container: c) }
            refreshQuickLook()
        }
    }

    func container(_ c: ViewContainer, open items: [FileItem], inNewTab: Bool) {
        guard items.allSatisfy({ FileOperationsController.allowsShareRead($0.url) }) else {
            c.messageBar.show("Reconnect the original network share to open these items.", error: true)
            c.needsLayout = true
            return
        }
        // Finder aliases open their original (a folder alias browses into it).
        let items = items.compactMap { it -> FileItem? in
            guard Self.isAlias(it), let target = Self.resolvedTarget(of: it) else { return it }
            guard FileOperationsController.allowsShareRead(target) else { return nil }
            return FileItem.load(target) ?? it
        }
        guard !items.isEmpty else { return }
        // Finder Smart Folders open as live Spotlight results.
        if items.count == 1, items[0].url.pathExtension == "savedSearch",
            let u = URL(string: "smart://" + (items[0].url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""))
        {
            if inNewTab { addTab(url: u) } else { c.setURL(u) }
            return
        }
        // Never open the writable extraction cache as a browser destination.
        if Settings.shared.browseArchives, items.count == 1, items[0].url.isFileURL, ArchiveBrowser.isArchive(items[0]) {
            let archive = items[0]
            if let location = ArchiveBrowser.location(for: archive) {
                if inNewTab { addTab(url: location); return }
                c.setURL(location)
                c.messageBar.show("Browsing “\(archive.name)”. Archives are read-only; files are extracted when opened or copied.", error: false)
                c.needsLayout = true
                return
            }
            if inNewTab { openFiles(items); return }  // Preserve the existing fallback for uncommon formats.
            // The archive provider uses the same libarchive reader as the legacy fallback.
            // It lists off-main, cancels on navigation and refuses all mutations.
            c.setURL(ArchiveLocation(archive: archive.url).url)
            c.messageBar.show("Browsing “\(archive.name)” read-only. Extract files to edit them.", error: false)
            c.needsLayout = true
            return
        }
        let folders = items.filter(\.isBrowsableFolder)
        let files = items.filter { !$0.isBrowsableFolder }
        guard LocalFileOpening.confirmMultiple(count: items.count) else { return }
        if folders.count == 1 && files.isEmpty && !inNewTab {
            c.setURL(folders[0].url)
        } else {
            for f in folders { addTab(url: f.url, select: false) }
        }
        if !files.isEmpty { openFiles(files) }
    }

    func openFiles(_ items: [FileItem]) {
        Task { [weak self] in
            for item in items {
                guard let self else { return }
                if AccountActions.openWebDocument(item.url) { continue }
                if !item.url.isFileURL { RemoteOpener.open(item); continue }
                await withCheckedContinuation { continuation in
                    self.localFileOpening.open(item, window: self.window) { continuation.resume() }
                }
            }
        }
    }

    func container(_ c: ViewContainer, menuFor item: FileItem?) -> NSMenu? { contextMenu(for: item, in: c) }

    func container(_ c: ViewContainer, drop urls: [URL], onto folder: URL, operation: NSDragOperation) {
        FileOperationsController.shared.handleDrop(urls, onto: folder, operation: operation, in: c.list)
    }

    func container(_ c: ViewContainer, rename item: FileItem, to name: String) { rename(item, to: name, in: c) }

    func container(_ c: ViewContainer, middleClicked item: FileItem) {
        if item.isBrowsableFolder {
            addTab(url: item.url, select: false)
        } else if AccountActions.openWebDocument(item.url) {
            return
        } else if !item.url.isFileURL {
            RemoteOpener.open(item)
        } else {
            // Application choice follows the executable policy, just as opening from the file list does.
            localFileOpening.open(item, secondApplication: true, window: window) {}
        }
    }

    /// Moves every view that shows something on `volume` to the home folder, so the volume can be ejected.
    /// An archive's contents were extracted for pane `c`, sent somewhere `asked` times then: it goes there, unless it
    /// was sent elsewhere meanwhile; then it stays, and can open the contents from its message bar.
    static func extracted(_ result: Result<URL, Error>, archive: String, in c: ViewContainer, asked: Int) {
        guard c.navigations == asked else {
            if case .success(let dir) = result {
                c.messageBar.show("The contents of “\(archive)” are ready.", error: false, action: "Open") { [weak c] in c?.setURL(dir) }
                c.needsLayout = true
            }
            return
        }
        switch result {
        case .success(let dir):
            c.setURL(dir)
            c.messageBar.show("Browsing the contents of “\(archive)”. This is a read-only copy; changes are not saved to the archive.", error: false)
        case .failure(let e): c.messageBar.show(e.localizedDescription, error: true)
        }
        c.needsLayout = true
    }

    /// Sends every pane showing `volume` home. Returns how to put them back where they were if the eject fails.
    @discardableResult
    static func leaveVolume(_ volume: URL) -> VolumeLeave {
        let root = volume.standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let home = FileManager.default.homeDirectoryForCurrentUser
        var left = VolumeLeave()
        for w in AppDelegate.shared.windows {
            for t in w.tabs {
                for c in [t.primary, t.secondary].compactMap({ $0 }) where c.url.isFileURL {
                    let p = c.url.standardizedFileURL.path
                    guard p == root || p.hasPrefix(prefix) else { continue }
                    let was = c.url
                    c.setURL(home)
                    left.panes.append((VolumeLeave.Weak(c), was, c.navigations))
                }
            }
        }
        return left
    }

    func containerQuickLook(_ c: ViewContainer) { quickLook(nil) }
    func containerSearchVisibilityChanged(_ c: ViewContainer) {
        guard c === view else { return }
        toolbar.search.isToggled = !c.searchBar.isHidden
        toolbar.needsLayout = true
        toolbar.layoutSubtreeIfNeeded()
    }

    func rename(_ item: FileItem, to name: String, in c: ViewContainer) {
        if PlacesModel.isCloud(item.url) { renameCloud(item, to: name, in: c); return }
        let navigation = c.navigations
        itemRenaming.rename(item, to: name, showingHidden: c.model.props.showHidden, window: window) { [weak c] renamed in
            guard let c, c.navigations == navigation else { return }
            if let renamed { c.pendingSelect = renamed }
            c.reload()
        }
    }
}

/// The panes an eject sent home, and where they were.
struct VolumeLeave {
    struct Weak { weak var pane: ViewContainer?; init(_ p: ViewContainer) { pane = p } }
    var panes: [(pane: Weak, url: URL, navigations: Int)] = []

    /// The eject failed: each pane still at home (not sent anywhere since) goes back, as Back would take it (its
    /// history gains nothing).
    @MainActor func putBack() {
        for (w, url, n) in panes {
            guard let c = w.pane, c.navigations == n else { continue }
            if c.history.backList.first.map({ $0.standardizedFileURL == url.standardizedFileURL }) == true {
                c.goBack()
            } else {
                c.setURL(url, addToHistory: false)
            }
        }
    }
}

import AppKit
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

/// Provide model data only. The real panel computes layout, selection, capacity bars, and folded state.
@MainActor func preparePlaces(_ wc: MainWindowController, expanded: Bool = false) throws {
    try #require(Settings.isTesting)
    let japan = wc.view.url
    let pictures = japan.deletingLastPathComponent()
    let home = pictures.deletingLastPathComponent()
    let favorites = PlaceSection(rawValue: "Favorites"), locations = PlaceSection(rawValue: "Locations")
    func place(_ name: String, _ symbol: String, _ section: PlaceSection = .places, _ url: URL? = nil) -> PlaceEntry {
        PlaceEntry(title: name, url: url ?? home.appendingPathComponent(name), icon: symbol, section: section)
    }
    var places = [
        place("Recents", "document-open-recent", .places, PlacesModel.recentFilesURL), place("Home", "user-home", .places, home),
        place("Desktop", "user-desktop"), place("Downloads", "folder-download"), place("Documents", "folder-documents"),
        place("Pictures", "folder-pictures"),
    ]
    if expanded {
        places += [
            place("Applications", "view-list-icons", .places, AppLibrary.location), place("AirDrop", "airdrop", .places, PlacesModel.airDropURL),
        ]
    }
    places.append(place("Trash", "user-trash"))
    let bookmarks = ["Japan", "Fieldwork", "Prints"].map { place($0, "folder", favorites, pictures.appendingPathComponent($0)) }
    var drive = place("Studio SSD", "drive-removable-media-usb", locations)
    drive.isVolume = true; drive.isEjectable = true
    let devices = [place("iCloud Drive", "folder-cloud", locations), place("Macintosh HD", "drive-harddisk", locations), drive]
    let tags = ["Approved", "Review"].map { place($0, "tag", .tags) }
    wc.places.snapshot = .init(
        sections: [(.places, places), (favorites, bookmarks), (locations, devices), (.tags, tags)], collapsed: expanded ? [.tags] : [],
        capacities: [drive.url: StorageCapacity(free: 412_000_000_000, total: 1_000_000_000_000)], tagColors: ["Approved": 2, "Review": 7])
    wc.places.currentURL = japan
}

@MainActor func captureSidebar(_ dark: Bool, _ wc: MainWindowController) async throws {
    try #require(Settings.isTesting)
    let window = try #require(wc.window)
    let japan = wc.view.url, home = japan.deletingLastPathComponent().deletingLastPathComponent(), root = home.deletingLastPathComponent()
    try #require(
        japan.lastPathComponent == "Japan" && home.lastPathComponent == "Home"
            && root.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"))
    try preparePlaces(wc, expanded: true)
    try GlassCapture.save(window, scene: 8, dark: dark)
    let scratch = try Scratch()
    defer { withExtendedLifetime(scratch) {} }
    // Browse the source images first so the shelf can reuse existing previews. It must not
    // initiate background reads of its own for remote or disconnected items.
    let photos = wc.view.model.items.filter { ["Cedar.png", "Coast.png"].contains($0.url.lastPathComponent) }
    for photo in photos { _ = Thumbnails.shared.thumbnail(for: photo, size: 22) }
    for _ in 0..<80 {
        if photos.allSatisfy({ Thumbnails.shared.cachedPreview(for: $0, near: 22) != nil }) { break }
        try await Task.sleep(for: .milliseconds(25))
    }
    let store = ShelfStore(file: scratch.path("shelf.json"))
    _ = store.add(["Cedar.png", "Coast.png", "Series.pdf", "Print notes.md"].map { japan.appendingPathComponent($0) })
    wc.shelf = ShelfPanel(frame: .zero, store: store)
    wc.showShelf = true
    wc.rebuildPanels()
    window.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(180))
    try GlassCapture.save(window, scene: 12, dark: dark)
    let prior = Settings.shared.homeURL, limit = Settings.shared.foldersLimitToHome
    defer { wc.folders.currentURL = nil; Settings.shared.homeURL = prior; Settings.shared.foldersLimitToHome = limit }
    for folder in [
        "Home/Desktop", "Home/Documents/Reports", "Home/Downloads", "Home/Music", "Home/Pictures/Fieldwork/Archive",
        "Home/Pictures/Japan/Originals/Camera", "Home/Pictures/Japan/References", "Home/Pictures/Japan/Sketches", "Home/Pictures/Prints",
        "Home/Public", "Studio SSD/Files",
    ] {
        _ = try scratch.folder("tree/" + folder)
    }
    Settings.shared.homeURL = root
    Settings.shared.foldersLimitToHome = true
    wc.showShelf = false
    wc.showFolders = true
    wc.folders.watchesDisk = false
    wc.rebuildPanels()
    window.layoutIfNeeded()
    wc.folders.currentURL = nil
    Settings.shared.homeURL = scratch.path("tree")
    wc.folders.currentURL = scratch.path("tree/Home/Pictures/Japan")
    let scroll = try #require(wc.folders.subviews.compactMap { $0 as? NSScrollView }.first)
    let tree = try #require(scroll.documentView as? NSOutlineView)
    for _ in 0..<100 {
        if tree.selectedRow >= 0, let item = tree.item(atRow: tree.selectedRow) as? FoldersPanel.Node, item.name == "Japan" {
            tree.expandItem(item)
            if item.shownChildren?.count == 3 { break }
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(tree.selectedRow >= 0)
    wc.tab.navigators[0].places = [PlaceEntry(title: "Pictures", url: japan.deletingLastPathComponent(), icon: "folder-pictures", section: .places)]
    try GlassCapture.save(window, scene: 36, dark: dark)
}

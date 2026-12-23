import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseCore
@testable import PorpoiseServices

@Suite(.isolatedSettings) struct SettingsTests {
    let s = Settings.shared

    @Test func defaultsWhenNothingIsStored() {
        #expect(!s.allowCommandLineControl)
        #expect(!s.desktopModeEnabled && s.desktopShowMenuBarIcon && !s.desktopMonochromeMenuBarIcon)
        #expect(!s.desktopActivateOnClick && !s.desktopFoldersInTabs && !s.desktopOpenMaximized)
        #expect(s.startup == .lastSession)
        #expect(s.showGitStatus)
        #expect(s.homeURL.path == FileManager.default.homeDirectoryForCurrentUser.path)
        #expect(s.appLibraryView && s.closeButtonsOnTabs && s.confirmDelete && s.showAllExtensions)
        #expect(!s.showFullPathInTitle && !s.confirmTrash && !s.rememberPerFolder && !s.hideBackupFiles)
        #expect(s.tabStyle == .autoSize && s.closeSplitChoice == .active && s.statusBarMode == .fullWidth)
        #expect(s.executableAction == .ask && s.doubleClickBackground == .selectAll)
        #expect(s.sortingChoice == .natural && s.folderSizeMode == .itemCount && s.dateStyle == .relative)
        #expect(s.permissionStyle == .symbolic)
        #expect(s.previewMaxSizeMiB == 100 && s.folderSizeDepth == 10 && s.iconsMaxLines == 3 && s.placesIconSize == 16)
        #expect(s.labelFontName == "" && s.labelFontSize == 13.0)
    }

    @Test func byteUnitsPersistNotifyAndReset() {
        #expect(!s.binaryUnits)
        let decimal = FileFormat.size(1_500_000, units: .decimal)
        #expect(FileFormat.size(1_500_000) == decimal)
        var keys: [String] = []
        let token = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: nil) { n in
            if let key = n.object as? String { keys.append(key) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        s.binaryUnits = true
        #expect(keys == ["binaryUnits"])
        #expect(Settings.store.object(forKey: "binaryUnits") as? Bool == true)
        #expect(FileFormat.size(1_500_000) == "1.4 MiB")
        #expect(FileFormat.speed(1_500_000) == "1.4 MiB/s")
        #expect(FileFormat.byteLimitTitle(1 << 30) == "1 GiB")
        #expect(CloudCommands.cacheLimits.first?.title == "1 GiB")
        s.binaryUnits = false
        #expect(FileFormat.size(1_500_000) == decimal)
        #expect(CloudCommands.cacheLimits.first?.title == FileFormat.byteLimitTitle(1 << 30))
        Settings.store.set(true, forKey: "binaryUnits")
        #expect(s.binaryUnits && FileFormat.size(1_500_000) == "1.4 MiB")
        s.resetAll()
        #expect(!s.binaryUnits && FileFormat.size(1_500_000) == decimal)
        Settings.store.set("invalid", forKey: "binaryUnits")
        #expect(!s.binaryUnits && FileFormat.size(1_500_000) == decimal)
    }

    @Test func everyKindOfValueRoundTrips() {
        s.showFullPathInTitle = true
        s.previewMaxSizeMiB = 0
        s.labelFontSize = 15.5
        s.labelFontName = "Menlo"
        s.sortingChoice = .caseSensitive
        s.homeURL = URL(fileURLWithPath: "/tmp/elsewhere")
        #expect(s.showFullPathInTitle && s.previewMaxSizeMiB == 0 && s.labelFontSize == 15.5 && s.labelFontName == "Menlo")
        #expect(s.sortingChoice == .caseSensitive)
        #expect(s.homeURL.path == "/tmp/elsewhere")
        // What lands on disk: plain values, enums by raw value, the home folder as a path.
        #expect(Settings.store.object(forKey: "fullPathTitle") as? Bool == true)
        #expect(Settings.store.string(forKey: "sorting") == "caseSensitive")
        #expect(Settings.store.string(forKey: "homeURL") == "/tmp/elsewhere")
    }

    @Test func writesAnnounceTheKey() {
        var keys: [String] = []
        let token = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: nil) { n in
            if let k = n.object as? String { keys.append(k) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        s.dateStyle = .absolute
        s.setContextMenu(.duplicate, false)
        #expect(keys == ["dateStyle", "ctx.duplicate"])
    }

    /// A value of the wrong type or an enum case a later version dropped reads as the default, not as a crash.
    @Test func unreadableStoredValuesFallBackToDefaults() {
        Settings.store.set("not a bool", forKey: "confirmDelete")
        Settings.store.set("sideways", forKey: "statusBar2")
        Settings.store.set(7, forKey: "sorting")
        #expect(s.confirmDelete)
        #expect(s.statusBarMode == .fullWidth)
        #expect(s.sortingChoice == .natural)
    }

    @Test func contextMenuEntries() {
        #expect(!s.contextMenuShows(.deleteAlongsideTrash) && !s.contextMenuShows(.copyMoveTo))
        #expect(s.contextMenuShows(.share) && s.contextMenuShows(.quickLook))
        s.setContextMenu(.share, false)
        s.setContextMenu(.copyMoveTo, true)
        #expect(!s.contextMenuShows(.share) && s.contextMenuShows(.copyMoveTo))
        #expect(ContextMenuEntry.allCases.allSatisfy { !$0.title.isEmpty })
    }

    @Test func restoreDefaultsKeepsWhatTheAppRemembers() {
        s.confirmTrash = true
        s.tabStyle = .fullWidth
        s.setContextMenu(.share, false)
        var p = ViewProperties(); p.mode = .details
        ViewStyleStore().save(p, for: URL(fileURLWithPath: "/tmp"))
        Settings.store.set(["/tmp"], forKey: "recentLocations")
        Settings.store.set(300.0, forKey: PanelSize.sidebarWidth.rawValue)

        s.resetAll()

        #expect(!s.confirmTrash && s.tabStyle == .autoSize && s.contextMenuShows(.share))
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp")) == ViewProperties())
        #expect(Settings.store.stringArray(forKey: "recentLocations") == ["/tmp"])
        #expect(Settings.store.double(forKey: PanelSize.sidebarWidth.rawValue) == 300)
    }

    // MARK: View properties

    @Test func commonStyleIsSharedByEveryFolder() {
        var p = ViewProperties(); p.mode = .compact; p.sortRole = .size
        ViewStyleStore().save(p, for: URL(fileURLWithPath: "/tmp/a"))
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp/b")) == p)
        #expect(Settings.store.dictionary(forKey: "folderProps") == nil)
    }

    @Test func perFolderStylesAreKeptApart() {
        s.rememberPerFolder = true
        var a = ViewProperties(); a.mode = .details
        var b = ViewProperties(); b.showHidden = true
        ViewStyleStore().save(a, for: URL(fileURLWithPath: "/tmp/a"))
        ViewStyleStore().save(b, for: URL(fileURLWithPath: "/tmp/b"))
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp/a")) == a)
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp/b")) == b)
        // A folder never saved: the common style.
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp/c")) == ViewProperties())
        // Special folders have their own defaults until saved.
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        #expect(ViewStyleStore().style(for: downloads).sortRole == .modificationTime)
    }

    @Test func remoteFolderIdentityIncludesServerAccountPortSchemeAndNamespace() throws {
        s.rememberPerFolder = true
        let locations = [
            "sftp://alice@server-a.invalid/folder/", "sftp://alice@server-b.invalid/folder/",
            "sftp://bob@server-a.invalid/folder/", "sftp://alice@server-a.invalid:2222/folder/",
            "smb://alice@server-a.invalid/folder/", "file:///folder/",
            "gdrive://00000000-0000-0000-0000-000000000001/my-drive/",
            "gdrive://00000000-0000-0000-0000-000000000002/my-drive/",
            "dropbox://00000000-0000-0000-0000-000000000001/id%3Aopaque%2Fid?namespace=home",
            "dropbox://00000000-0000-0000-0000-000000000001/id%3Aopaque%2Fid?namespace=team",
        ].map { URL(string: $0)! }
        for (index, url) in locations.enumerated() {
            var p = ViewProperties(); p.setIconSize(CGFloat(30 + index), for: .icons)
            ViewStyleStore().save(p, for: url)
        }
        for (index, url) in locations.enumerated() {
            #expect(ViewStyleStore().style(for: url).iconSize(for: .icons) == CGFloat(30 + index))
        }
        // A location-bar password never enters preferences and does not change folder identity.
        var p = ViewProperties(); p.mode = .compact
        ViewStyleStore().save(p, for: URL(string: "sftp://alice:fixture-secret@server-a.invalid/folder/")!)
        #expect(ViewStyleStore().style(for: locations[0]) == p)
        let keys = try #require(Settings.store.dictionary(forKey: "folderProps")).keys
        #expect(!keys.contains { $0.contains("fixture-secret") })
        #expect(keys.contains(locations[5].path))  // existing local path keys remain compatible
    }

    @Test func remotePathsDoNotInheritLocalSpecialFolderDefaults() {
        s.rememberPerFolder = true
        var components = URLComponents(); components.scheme = "sftp"; components.host = "fixture.invalid"
        components.path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
        #expect(ViewStyleStore().style(for: components.url!) == ViewProperties())
    }

    @Test func restoreDefaultsUsesTheSameLocationPolicy() {
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let remote = URL(string: "sftp://fixture.invalid/folder/")!
        var saved = ViewProperties(); saved.mode = .compact; saved.showHidden = true
        ViewStyleStore().save(saved, for: downloads)
        #expect(ViewStyleStore().style(for: downloads, restoringDefaults: true) == ViewProperties())
        s.rememberPerFolder = true
        ViewStyleStore().save(saved, for: downloads); ViewStyleStore().save(saved, for: remote)
        #expect(ViewStyleStore().style(for: downloads, restoringDefaults: true) == ViewProperties.defaults(for: downloads))
        #expect(ViewStyleStore().style(for: remote, restoringDefaults: true) == ViewProperties())
        #expect(ViewStyleStore().style(for: remote) == saved)
    }

    @Test func damagedStoredStyleFallsBackToTheDefaults() {
        Settings.store.set(Data("{oops".utf8), forKey: "viewProps")
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp")) == ViewProperties())
        s.rememberPerFolder = true
        Settings.store.set(["/tmp": Data("[]".utf8)], forKey: "folderProps")
        #expect(ViewStyleStore().style(for: URL(fileURLWithPath: "/tmp")) == ViewProperties())
    }

    // MARK: Panel sizes

    @Test func panelSizesUseDefaultsAndStayWithinLimits() {
        #expect(PanelSize.sidebarWidth.saved(in: 1000) == 160)
        #expect(PanelSize.informationWidth.saved(in: 1000) == 280)
        #expect(PanelSize.terminalHeight.saved(in: 1000) == 220)
        // A window too narrow for the default share: the panel's share, but never under its minimum.
        #expect(PanelSize.sidebarWidth.saved(in: 300) == 135)
        #expect(PanelSize.sidebarWidth.saved(in: 100) == 120)

        PanelSize.sidebarWidth.save(200, in: 1000)
        #expect(PanelSize.sidebarWidth.saved(in: 1000) == 200)
        // Too small, too big or without a window: not kept.
        PanelSize.sidebarWidth.save(50, in: 1000)
        PanelSize.sidebarWidth.save(900, in: 1000)
        PanelSize.sidebarWidth.save(200, in: 0)
        #expect(PanelSize.sidebarWidth.saved(in: 1000) == 200)
        // A remembered size too big for a smaller window gives way.
        #expect(PanelSize.sidebarWidth.saved(in: 400) == 160)
    }

    @Test func fittedSizesLeaveRoomForTheFiles() {
        #expect(PanelSize.informationWidth.fitted(in: 1000, divider: 1) == 280)
        // 500 points: the files keep 280, the panel gets the rest down to its minimum.
        #expect(PanelSize.informationWidth.fitted(in: 500, divider: 0) == 220)
        #expect(PanelSize.informationWidth.fitted(in: 300, divider: 0) == 135)
        #expect(PanelSize.terminalHeight.fitted(in: 300, divider: 0) == 150)
    }

    @Test func dividerRanges() {
        #expect(PanelSize.sidebarWidth.dividerRange(in: 1000, divider: 1) == 120...450)
        // Panels after the files: the divider sits at the files' extent.
        #expect(PanelSize.informationWidth.dividerRange(in: 1000, divider: 1) == 549...799)
        #expect(PanelSize.terminalHeight.dividerRange(in: 600, divider: 0) == 180...520)
    }

    // MARK: Recent locations

    @Test func recentLocationsKeepTheLatestFortyOnce() {
        let recent = RecentLocations()
        for i in 0..<45 { recent.visit(URL(fileURLWithPath: "/tmp/\(i)")) }
        recent.visit(URL(fileURLWithPath: "/tmp/10"))
        recent.visit(URL(string: "sftp://host/x")!)  // only local folders
        #expect(recent.urls.count == 40)
        #expect(recent.urls.first?.path == "/tmp/10" && recent.urls[1].path == "/tmp/44")
        #expect(recent.urls.filter { $0.path == "/tmp/10" }.count == 1)
        #expect(RecentLocations().urls == recent.urls)  // read back from the store
    }

    // MARK: Migration from the old name

    @Test func migrationCopiesOldSettingsAndPlacesOnce() throws {
        let scratch = try Scratch()
        // The old app's settings file. A domain named by a path is read from that file; it is only read here, so
        // nothing is written outside the throwaway folder.
        let oldSettings: [String: Any] = ["fullPathTitle": true, "sorting": "details", "NSWindow Frame Main": "{{0, 0}, {10, 10}}"]
        try PropertyListSerialization.data(fromPropertyList: oldSettings, format: .binary, options: 0)
            .write(to: scratch.path("old-defaults.plist"))
        let oldDomain = scratch.path("old-defaults").path
        Settings.store.set("natural", forKey: "sorting")  // already set here: stays
        let oldPlaces = try scratch.file("Dolphin/places.json", "[old]")
        let newPlaces = scratch.path("Porpoise/places.json")

        Migration.run(from: oldDomain, into: Settings.store, oldPlaces: oldPlaces, newPlaces: newPlaces)

        #expect(Settings.store.bool(forKey: "fullPathTitle"))
        #expect(Settings.store.string(forKey: "sorting") == "natural")
        #expect(Settings.store.object(forKey: "NSWindow Frame Main") == nil)
        #expect(scratch.read("Porpoise/places.json") == "[old]")

        // Once only: later changes to the old app's settings are not copied again.
        Settings.store.removeObject(forKey: "fullPathTitle")
        try Data("[newer]".utf8).write(to: oldPlaces)
        try FileManager.default.removeItem(at: newPlaces)
        Migration.run(from: oldDomain, into: Settings.store, oldPlaces: oldPlaces, newPlaces: newPlaces)
        #expect(Settings.store.object(forKey: "fullPathTitle") == nil)
        #expect(!FileManager.default.fileExists(atPath: newPlaces.path))
    }

    @Test func migrationRetriesFailedCopyAndPreservesUnknownKeys() throws {
        let scratch = try Scratch()
        let old = try scratch.file("old.json", "[old]")
        let blocker = try scratch.file("blocked", "occupied")
        let destination = scratch.path("blocked/places.json")
        let store = Settings.store
        store.set(true, forKey: "compare.unknown")
        store.set(true, forKey: "sync.unknown")
        Migration.run()
        #expect(store.bool(forKey: "compare.unknown") && store.bool(forKey: "sync.unknown"))
        try PropertyListSerialization.data(fromPropertyList: ["oldFlag": true], format: .binary, options: 0)
            .write(to: scratch.path("prior.plist"))
        func attempt() {
            Migration.run(from: scratch.path("prior").path, into: store, oldPlaces: old, newPlaces: destination)
        }
        attempt()
        #expect(!store.bool(forKey: "migratedFromDolphin"))
        #expect(store.bool(forKey: "oldFlag"))
        store.removeObject(forKey: "oldFlag")
        try FileManager.default.removeItem(at: blocker)
        attempt()
        #expect(store.bool(forKey: "migratedFromDolphin"))
        #expect(store.object(forKey: "oldFlag") == nil)
        #expect(scratch.read("blocked/places.json") == "[old]")
    }

    @Test func migrationNeverReplacesExistingPlaces() throws {
        let scratch = try Scratch()
        let oldPlaces = try scratch.file("Dolphin/places.json", "[old]")
        let newPlaces = try scratch.file("Porpoise/places.json", "[mine]")
        Migration.run(from: scratch.path("missing").path, into: Settings.store, oldPlaces: oldPlaces, newPlaces: newPlaces)
        #expect(scratch.read("Porpoise/places.json") == "[mine]")
        #expect(Settings.store.bool(forKey: "migratedFromDolphin"))
    }

    @Test func migrationIsSkippedInTestInstances() {
        Migration.run()
        #expect(Settings.store.object(forKey: "migratedFromDolphin") == nil)
    }
}

/// The raw values are what users' settings files hold: renaming a case loses everyone's choice.
@Suite struct StoredRawValueTests {
    @Test func settingsEnums() {
        #expect(StatusBarMode.allCases.map(\.rawValue) == ["small", "fullWidth", "disabled"])
        #expect(TabStyle.allCases.map(\.rawValue) == ["autoSize", "fixedSize", "fullWidth"])
        #expect(CloseSplitChoice.allCases.map(\.rawValue) == ["active", "inactive", "right"])
        #expect(FolderSizeMode.allCases.map(\.rawValue) == ["itemCount", "contentSize", "none"])
        #expect(DateStyle.allCases.map(\.rawValue) == ["relative", "absolute"])
        #expect(PermissionStyle.allCases.map(\.rawValue) == ["symbolic", "numeric", "combined"])
        #expect(StartupLocation.allCases.map(\.rawValue) == ["lastSession", "home"])
        #expect(ExecutableAction.allCases.map(\.rawValue) == ["ask", "open", "run"])
        #expect(
            BackgroundDoubleClick.allCases.map(\.rawValue)
                == ["nothing", "selectAll", "goUp", "newFolder", "toggleHidden", "openTerminal"])
        #expect(BackgroundDoubleClick.allCases.map(\.title).allSatisfy { !$0.isEmpty })
        #expect(
            ContextMenuEntry.allCases.map(\.rawValue) == [
                "addToPlaces", "copyLocation", "duplicate", "openInNewTab", "openInNewWindow", "openInSplit", "openTerminal",
                "otherView", "sortBy", "viewMode", "deleteAlongsideTrash", "copyMoveTo", "compress", "tags", "share",
                "quickLook",
            ])
        #expect(
            PanelSize.sidebarWidth.rawValue == "width.left" && PanelSize.informationWidth.rawValue == "width.right"
                && PanelSize.terminalHeight.rawValue == "height.terminal")
    }

    @Test func viewEnums() {
        #expect(ViewMode.allCases.map(\.rawValue) == ["icons", "compact", "details", "columns"])
        #expect(
            ItemRole.allCases.map(\.rawValue) == [
                "name", "size", "modificationTime", "creationTime", "accessTime", "type", "path", "extension_", "permissions",
                "owner", "group", "linkDestination", "tags", "sharedTime", "lastOpened",
            ])
        #expect(SortOrder.ascending.rawValue == "ascending" && SortOrder.descending.rawValue == "descending")
        #expect(SortingChoice.allCases.map(\.rawValue) == ["natural", "caseInsensitive", "caseSensitive"])
        #expect(FilterMode.allCases.map(\.rawValue) == ["plainText", "glob", "regex"])
        #expect(AppearanceChoice.allCases.map(\.rawValue) == ["system", "light", "dark"])
    }

    @Test func placesSections() {
        #expect(PlaceSection.allCases.map(\.rawValue) == ["Places", "Remote", "Recent", "Tags", "Devices", "Removable Devices"])
    }

    /// Every @Pref key, as found on users' disks.
    @Test func prefKeys() {
        let keys = Mirror(reflecting: Settings.shared).children.compactMap { ($0.value as? PrefKey)?.key }
        #expect(
            keys == [
                "showGitStatus", "allowCommandLineControl", "desktopModeEnabled", "desktopShowMenuBarIcon", "desktopMonochromeMenuBarIcon",
                "desktopEjectBadge", "desktopActivateOnClick",
                "desktopFoldersInTabs", "desktopOpenMaximized", "startup", "homeURL", "fullPathTitle", "appLibraryView", "appLibraryIconSize",
                "filterBar", "alwaysTabBar",
                "tabClose", "tabStyle",
                "tabsAtEnd", "closeSplit", "splitStartup", "singleWindow", "pvImages", "pvVideos", "pvDocs", "pvText", "pvFonts",
                "pvFolders", "pvMax", "pvRemote", "statusBar2", "statusBarShown", "zoomSlider2", "editableUrl", "fullPathUrl", "confirmTrash",
                "reviewAppLeftovers",
                "confirmDelete", "confirmEmptyTrash", "confirmCloseTabs", "confirmTerminal", "confirmOpenMany",
                "confirmRenameType", "confirmRenameHide", "confirmTerminals", "execAction", "appearance", "perFolder", "selectionMarker",
                "renameInline", "toolTips", "autoExpand", "dblClickBg2", "dynamicView", "browseArchives", "allExtensions",
                "hideBackup", "binaryUnits", "sorting", "folderDepth", "folderSize", "dateStyle", "permStyle", "elideMiddle", "labelWidth",
                "maxLines", "compactMax", "clickRow", "labelFont", "labelFontSize", "expandable", "entireRow", "infoPreview", "columnsShowPreview",
                "infoHover", "infoAutoPlay", "infoCondensed", "foldersHome", "foldersHidden", "termFollow", "placesIcon", "jobsConcurrency",
                "transferMBPerSecond", "transferRetries", "transferBackoffSeconds", "transferExclusions",
                "verifyCopies", "transferConflictRule", "transferCompareMethod", "shortcutKeySet",
            ])
    }
}

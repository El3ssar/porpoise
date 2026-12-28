import Foundation
import PorpoiseCore

/// Global settings, stored in UserDefaults (Dolphin's dolphinrc equivalent).
/// Keys and defaults are part of the users' saved settings: never change them.
public final class Settings {
    public static let shared = Settings()

    private init() {
        FileFormat.preferredSizeUnits = { Settings.store.object(forKey: "binaryUnits") as? Bool == true ? .binary : .decimal }
    }
    public static let changed = Notification.Name("PorpoiseSettingsChanged")
    /// Test instances set PORPOISE_DEFAULTS_SUITE to use a throwaway defaults domain (never a release: TestEnvironment).
    private static let testSuite = TestEnvironment.defaultsSuite.value()
    /// UserDefaults for everything the app stores. Tests may replace it (and set `isTesting`) before first use.
    nonisolated(unsafe) public static var store: UserDefaults = launchStore
    nonisolated(unsafe) static let launchStore: UserDefaults = {
        guard let result = resolveStore(requestedSuite: testSuite, openSuite: UserDefaults.init(suiteName:), standard: { .standard })
        else { fatalError("Requested preferences unavailable") }
        return result
    }()

    public static func resolveStore(requestedSuite: String?, openSuite: (String) -> UserDefaults?, standard: () -> UserDefaults) -> UserDefaults? {
        guard let requestedSuite else { return standard() }
        return requestedSuite.isEmpty ? nil : openSuite(requestedSuite)
    }
    /// A test run: nothing is written outside `store`, and the system (sounds, helper, Trash) is left alone.
    nonisolated(unsafe) public static var isTesting: Bool = testSuite != nil

    /// Where Porpoise keeps its data (~/Library/Application Support/Porpoise). A test instance gets a folder of its
    /// own instead, per settings suite (a relaunch finds it again): it never reads or writes the real one.
    public static var supportFolder: URL { folder(.applicationSupportDirectory, test: "Application Support") }
    /// The same for caches (~/Library/Caches/Porpoise).
    public static var cachesFolder: URL { folder(.cachesDirectory, test: "Caches") }

    private static func folder(_ kind: FileManager.SearchPathDirectory, test: String) -> URL {
        guard isTesting else { return FileManager.default.urls(for: kind, in: .userDomainMask)[0].appendingPathComponent("Porpoise") }
        let suite = (testSuite ?? "pid-\(getpid())").unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
        return FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-test-" + suite).appendingPathComponent(test)
    }
    private var d: UserDefaults { Settings.store }
    let customToolsLock = NSLock()
    // Retain the identity: an address alone can be reused after a replaced store is released.
    var customToolsCache: (store: UserDefaults, data: Data?, tools: [CustomTool])?
    let appearanceLock = NSLock()
    var presentationCache: (store: UserDefaults, value: AppearancePreferences)?
    var appearanceCache: (data: Data, value: AppearancePreferences)?

    private func get<T>(_ key: String, _ def: T) -> T { (d.object(forKey: key) as? T) ?? def }
    private func set(_ key: String, _ v: Any?) {
        d.set(v, forKey: key)
        SettingsChange.key(key).post()
    }

    /// Read-only local repository badges and branch information.
    @Pref("showGitStatus") public var showGitStatus: Bool = true
    @Pref("allowCommandLineControl") public var allowCommandLineControl = false

    /// Experimental and opt-in: the desktop surfaces exist only after the user enables them.
    @Pref("desktopModeEnabled") public var desktopModeEnabled = false
    @Pref("desktopShowMenuBarIcon") public var desktopShowMenuBarIcon = true
    @Pref("desktopMonochromeMenuBarIcon") public var desktopMonochromeMenuBarIcon = false
    /// While a disk is dragged, Porpoise's Eject symbol on the Dock's Trash (needs Accessibility).
    @Pref("desktopEjectBadge") public var desktopEjectBadge = true
    @Pref("desktopActivateOnClick") public var desktopActivateOnClick = false
    @Pref("desktopFoldersInTabs") public var desktopFoldersInTabs = false
    @Pref("desktopOpenMaximized") public var desktopOpenMaximized = false

    // Interface › Folders & Tabs
    @Pref("startup") public var startup: StartupLocation = .lastSession
    /// Stored as a path.
    @Pref("homeURL") private var homePath: String = FileManager.default.homeDirectoryForCurrentUser.path
    public var homeURL: URL {
        get { URL(fileURLWithPath: homePath) }
        set { homePath = newValue.path }
    }
    @Pref("fullPathTitle") public var showFullPathInTitle: Bool = false
    /// Applications as an app library (big icons, search) instead of a regular folder view.
    @Pref("appLibraryView") public var appLibraryView: Bool = true
    /// The app library's icon size (points), set by zooming it.
    @Pref("appLibraryIconSize") public var appLibraryIconSize: Double = 80
    @Pref("filterBar") public var showFilterBarOnStartup: Bool = false
    @Pref("alwaysTabBar") public var alwaysShowTabBar: Bool = false
    @Pref("tabClose") public var closeButtonsOnTabs: Bool = true
    @Pref("tabStyle") public var tabStyle: TabStyle = .autoSize
    @Pref("tabsAtEnd") public var openNewTabsAtEnd: Bool = false
    @Pref("closeSplit") public var closeSplitChoice: CloseSplitChoice = .active
    @Pref("splitStartup") public var splitViewOnStartup: Bool = false

    @Pref("singleWindow") public var singleWindow: Bool = false

    // Interface › Previews
    @Pref("pvImages") public var previewImages: Bool = true
    @Pref("pvVideos") public var previewVideos: Bool = true
    @Pref("pvDocs") public var previewDocuments: Bool = true
    @Pref("pvText") public var previewText: Bool = false
    @Pref("pvFonts") public var previewFonts: Bool = true
    @Pref("pvFolders") public var previewFolders: Bool = false
    /// Local files larger than this (MiB) get no preview; 0 = no limit.
    @Pref("pvMax") public var previewMaxSizeMiB: Int = 100
    @Pref("pvRemote") public var previewRemote: Bool = false

    // Interface › Status & Location bars
    @Pref("statusBar2") public var statusBarMode: StatusBarMode = .fullWidth
    /// The style View › Show Status Bar brings back (the one it had when hidden from the menu).
    @Pref("statusBarShown") public var statusBarShownMode: StatusBarMode = .fullWidth
    @Pref("zoomSlider2") public var showZoomSlider: Bool = true
    @Pref("editableUrl") public var editableLocation: Bool = false
    @Pref("fullPathUrl") public var showFullPathInLocation: Bool = false

    // Interface › Confirmations
    @Pref("confirmTrash") public var confirmTrash: Bool = false
    /// Moving an app to the Trash opens App Cleanup's review of its leftover files (off: Finder's plain Move to Trash).
    @Pref("reviewAppLeftovers") public var reviewAppLeftovers: Bool = false
    @Pref("confirmDelete") public var confirmDelete: Bool = true
    @Pref("confirmEmptyTrash") public var confirmEmptyTrash: Bool = true
    @Pref("confirmCloseTabs") public var confirmCloseTabs: Bool = true
    @Pref("confirmTerminal") public var confirmCloseTerminal: Bool = true
    @Pref("confirmOpenMany") public var confirmOpenMany: Bool = true
    @Pref("confirmRenameType") public var confirmRenameType: Bool = true
    @Pref("confirmRenameHide") public var confirmRenameHide: Bool = true
    @Pref("confirmTerminals") public var confirmManyTerminals: Bool = true
    /// Opening an executable file: ask, open in application, or run it.
    @Pref("execAction") public var executableAction: ExecutableAction = .ask

    // Interface › Appearance
    @Pref("appearance") public var appearance: AppearanceChoice = .system

    // View › General
    @Pref("perFolder") public var rememberPerFolder: Bool = false
    @Pref("selectionMarker") public var showSelectionMarker: Bool = true
    @Pref("renameInline") public var renameInline: Bool = true
    @Pref("toolTips") public var showToolTips: Bool = false
    @Pref("autoExpand") public var openFoldersDuringDrag: Bool = false
    @Pref("dblClickBg2") public var doubleClickBackground: BackgroundDoubleClick = .selectAll
    @Pref("dynamicView") public var dynamicView: Bool = false
    @Pref("browseArchives") public var browseArchives: Bool = false
    /// Off: names whose extension is hidden in Finder (Get Info › Hide extension) show without it.
    @Pref("allExtensions") public var showAllExtensions: Bool = true
    @Pref("hideBackup") public var hideBackupFiles: Bool = false

    @Pref("binaryUnits") public var binaryUnits: Bool = false

    // View › Content display
    @Pref("sorting") public var sortingChoice: SortingChoice = .natural
    @Pref("folderDepth") public var folderSizeDepth: Int = 10
    @Pref("folderSize") public var folderSizeMode: FolderSizeMode = .itemCount
    @Pref("dateStyle") public var dateStyle: DateStyle = .relative
    @Pref("permStyle") public var permissionStyle: PermissionStyle = .symbolic
    @Pref("elideMiddle") public var elideMiddle: Bool = true

    // View › Icons / Compact / Details
    @Pref("labelWidth") public var iconsLabelWidthIndex: Int = 1
    /// 0 = unlimited.
    @Pref("maxLines") public var iconsMaxLines: Int = 3
    /// Compact view maximum label width in average characters; 0 = unlimited.
    @Pref("compactMax") public var compactMaxWidth: Int = 0
    /// Details: open by clicking anywhere on the row (Dolphin default) or only on icon/name.
    @Pref("clickRow") public var detailsClickAnywhere: Bool = true
    /// Label font: empty = system font.
    @Pref("labelFont") public var labelFontName: String = ""
    @Pref("labelFontSize") public var labelFontSize: Double = 13.0
    @Pref("expandable") public var detailsExpandableFolders: Bool = true
    @Pref("entireRow") public var detailsHighlightEntireRow: Bool = true

    // Panels
    @Pref("infoPreview") public var infoShowPreview: Bool = true
    /// Column view: a selected file shows in a preview column after its own (Finder's "Show preview column").
    @Pref("columnsShowPreview") public var columnsShowPreview: Bool = true
    @Pref("infoHover") public var infoShowHovered: Bool = true
    @Pref("infoAutoPlay") public var infoAutoPlay: Bool = false
    @Pref("infoCondensed") public var infoCondensedDates: Bool = false
    @Pref("foldersHome") public var foldersLimitToHome: Bool = true
    @Pref("foldersHidden") public var foldersShowHidden: Bool = false
    @Pref("termFollow") public var terminalFollowsDirectory: Bool = true
    @Pref("placesIcon") public var placesIconSize: Int = 16

    // File operations
    /// Copies and moves running at once; more wait in the queue.
    @Pref("jobsConcurrency") public var jobsConcurrency: Int = 2
    @Pref("transferMBPerSecond") public var transferMBPerSecond: Int = 0
    @Pref("transferRetries") public var transferRetries: Int = 3
    @Pref("transferBackoffSeconds") public var transferBackoffSeconds: Double = 1
    @Pref("transferExclusions") public var transferExclusions: String = ""
    public var transferPolicy: TransferPolicy {
        TransferPolicy(
            bytesPerSecond: Int64(max(0, min(100_000, transferMBPerSecond))) * 1_000_000,
            retries: transferRetries, backoff: transferBackoffSeconds, exclusions: transferExclusions.components(separatedBy: ";"))
    }
    /// After copying, compare the copies with the originals (size and SHA-256).
    @Pref("verifyCopies") public var verifyCopies: Bool = false
    @Pref("transferConflictRule") public var transferConflictRule: TransferConflictRule = .ask
    @Pref("transferCompareMethod") public var transferCompareMethod: TransferCompareMethod = .sizeAndDate
    /// Settings › Shortcuts › Key set. Bindings the user changed apply on top of either set.
    @Pref("shortcutKeySet") public var shortcutKeySet: ShortcutKeySet = .mac

    public func contextMenuShows(_ e: ContextMenuEntry) -> Bool { get("ctx." + e.rawValue, e.defaultOn) }
    public func setContextMenu(_ e: ContextMenuEntry, _ on: Bool) { set("ctx." + e.rawValue, on) }

    /// Settings › Restore Defaults: every setting above, the context menu choices and the common view style.
    /// What the app remembers (session, Trash origins, recent places, panel sizes, per-folder view styles) stays.
    public func resetAll() {
        let prefKeys = Mirror(reflecting: self).children.compactMap { ($0.value as? PrefKey)?.key }
        let keys =
            prefKeys + ContextMenuEntry.allCases.map { "ctx." + $0.rawValue } + [
                "viewProps", "appearancePreferences", "batchRenamePresets", "keyboardShortcuts", "toolbarCommands", "fileDiff.defaultApp",
                "fileDiff.lastApp",
            ]
        keys.forEach(d.removeObject(forKey:))
        d.set(false, forKey: Migration.classicDefaultKey)
        appearanceLock.lock()
        presentationCache = nil
        appearanceLock.unlock()
        SettingsChange.all.post()
    }
}

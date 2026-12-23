import AppKit
import PorpoiseCore
import PorpoiseServices
import ServiceManagement
import UniformTypeIdentifiers

/// Standing in for Finder: default file browser (folders + "Show in Finder" requests) and privacy permissions.
enum SystemIntegration {
    static var bundleID: String { Bundle.main.bundleIdentifier ?? "app.porpoise.Porpoise" }

    // MARK: Default file browser

    @MainActor static let browser: BrowserIntegration = {
        let key = "browserRoleHistory"
        let coordinator = BrowserIntegration.Coordinator()
        let store = BrowserIntegration.Store(
            read: {
                guard let raw = Settings.store.object(forKey: key) else { return nil }
                guard let bytes = raw as? Data else { throw CocoaError(.fileReadCorruptFile) }
                return bytes
            }, write: { Settings.store.set($0, forKey: key) }, synchronize: { Settings.store.synchronize() })
        return BrowserIntegration(
            store: store, bundleID: bundleID, app: Bundle.main.bundleURL,
            read: { role in
                guard !Settings.isTesting else { throw CocoaError(.fileReadUnknown) }
                if role == .reveal {
                    guard synchronizeViewer() else { throw CocoaError(.fileReadUnknown) }
                    guard
                        let raw = CFPreferencesCopyValue(
                            "NSFileViewer" as CFString, kCFPreferencesAnyApplication,
                            kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                    else { return .unset }
                    guard let id = raw as? String, !id.isEmpty else { throw CocoaError(.fileReadUnknown) }
                    return .app(id, nil)
                }
                guard let url = NSWorkspace.shared.urlForApplication(toOpen: role == .folder ? UTType.folder : UTType.volume),
                    let id = Bundle(url: url)?.bundleIdentifier
                else { throw CocoaError(.fileReadUnknown) }
                return .app(id, url)
            },
            write: { role, choice in
                guard !Settings.isTesting else { throw CocoaError(.fileWriteUnknown) }
                if role == .reveal {
                    var value: CFString?
                    if case let .app(id, _) = choice { value = id as CFString }
                    CFPreferencesSetValue(
                        "NSFileViewer" as CFString, value, kCFPreferencesAnyApplication,
                        kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                    guard synchronizeViewer() else { throw CocoaError(.fileWriteUnknown) }
                } else {
                    guard case let .app(id, url?) = choice, Bundle(url: url)?.bundleIdentifier == id
                    else { throw CocoaError(.fileNoSuchFile) }
                    let type: UTType = role == .folder ? .folder : .volume
                    try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                        NSWorkspace.shared.setDefaultApplication(at: url, toOpen: type) { error in
                            if let error { reply.resume(throwing: error) } else { reply.resume(returning: ()) }
                        }
                    }
                }
            },
            confirm: { role, from, to in
                let alert = NSAlert()
                alert.messageText = "Change the " + role.rawValue + " handler?"
                let warning = coordinator.recovering ? "Ownership is unknown. Recover the previous choice?\n" : ""
                alert.informativeText = warning + "From " + from.description + "\nTo " + to.description
                alert.addButton(withTitle: "Change")
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            }, coordinator: coordinator)
    }()

    private static func synchronizeViewer() -> Bool {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    @MainActor static var fileViewer: String? {
        if case let .app(id, _) = browser.current(.reveal) { return id }
        return nil
    }
    @MainActor static var folderHandler: String? {
        if case let .app(id, _) = browser.current(.folder) { return id }
        return nil
    }
    @MainActor static var isDefaultBrowser: Bool { fileViewer == bundleID }
    @MainActor static var opensFolders: Bool { browser.current(.folder) == .app(bundleID, Bundle.main.bundleURL) }
    @MainActor static var opensDisks: Bool { browser.current(.volume) == .app(bundleID, Bundle.main.bundleURL) }
    @MainActor static func setDefaultBrowser(_ on: Bool, done: @escaping (Error?) -> Void) {
        setDefaultBrowser(on, using: browser, done: done)
    }

    @MainActor @discardableResult
    static func setDefaultBrowser(
        _ on: Bool, using browser: BrowserIntegration,
        done: @escaping (Error?) -> Void
    ) -> Task<Void, Never> {
        Task {
            var complete = true
            for role in BrowserIntegration.Role.allCases {
                if Task.isCancelled { break }
                if !on {
                    guard browser.current(role) != nil, !browser.isBusy else { complete = false; continue }
                    if !browser.canRestore(role) { continue }
                }
                let result = await browser.change(role, enable: on)
                if result != (on ? .applied : .restored) { complete = false }
            }
            done(complete && !Task.isCancelled ? nil : CocoaError(.fileWriteUnknown))
        }
    }

    /// Handles Finder's reveal Apple Events, which NSWorkspace sends to the NSFileViewer app.
    static func installRevealHandlers() {
        let m = NSAppleEventManager.shared()
        let h = RevealHandler.shared
        // 'misc'/'mvis' (make objects visible) and Finder's 'FNDR'/'show'.
        m.setEventHandler(
            h, andSelector: #selector(RevealHandler.handle(_:reply:)),
            forEventClass: AEEventClass(kAEMiscStandards), andEventID: AEEventID(kAEMakeObjectsVisible))
        m.setEventHandler(
            h, andSelector: #selector(RevealHandler.handle(_:reply:)),
            forEventClass: fourCC("FNDR"), andEventID: fourCC("show"))
    }

    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }

    final class RevealHandler: NSObject {
        static let shared = RevealHandler()
        /// Where the items go (the app's windows; replaced in tests).
        var reveal: ([URL]) -> Void = { AppDelegate.shared.reveal($0) }

        @objc func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
            let urls = Self.items(of: event)
            guard !urls.isEmpty else { return }
            reveal(urls)
        }

        /// The files of the event's direct object: one, or a list.
        static func items(of event: NSAppleEventDescriptor) -> [URL] {
            guard let direct = event.paramDescriptor(forKeyword: keyDirectObject) else { return [] }
            let n = direct.numberOfItems
            return n == 0 ? [direct.fileURLValue].compactMap { $0 } : (1...n).compactMap { direct.atIndex($0)?.fileURLValue }
        }
    }

    // MARK: Privacy permissions

    struct Permission {
        let title: String
        let anchor: String
        /// (granted?, explanation); nil = unknown.
        let status: () -> (Bool?, String)
        /// Button title and what it does (nil = just open System Settings).
        let request: (title: String, run: () -> Void)?
        /// Where it is in System Settings (default: the Privacy & Security list named by `anchor`).
        var open: (() -> Void)? = nil
    }

    static let permissions: [Permission] = [
        Permission(
            title: "Full Disk Access", anchor: "Privacy_AllFiles",
            status: {
                PrivacyAccess.hasFullDiskAccess
                    ? (true, "Allowed. Protected folders (Trash, Mail, other apps' data) can be shown.")
                    : (
                        false,
                        "Not allowed. Switch Porpoise on in the list (drag it in if it isn't there): it's needed for protected folders such as the Trash."
                    )
            }, request: nil),
        Permission(
            title: "App Management", anchor: "Privacy_AppBundles",
            status: {
                switch PrivacyAccess.appManagementState {
                case .allowed: return (true, "Allowed. Porpoise can update, move and delete other apps.")
                case .denied: return (false, "Not allowed. Click Allow…, then switch Porpoise on in the list that opens.")
                case .unknown: return (nil, "Lets Porpoise update, move and delete other apps. Click Allow…, then switch Porpoise on.")
                }
            }, request: ("Allow…", { requestAppManagement() })),
        Permission(
            title: "Administrator Actions", anchor: "",
            status: {
                guard PrivilegedHelper.isForThisUser else {
                    return (nil, "For administrators only. Porpoise asks for an administrator's name and password when an action needs it.")
                }
                guard PrivilegedHelper.isEnabled else {
                    return (false, "Not set up. Click Allow… to install Porpoise Helper (your administrator password, once).")
                }
                return PrivilegedHelper.hasFullDiskAccess == false
                    ? (false, "Installed. Click Allow…, then switch Porpoise Helper on under Full Disk Access.")
                    : (true, "Allowed. Porpoise asks for Touch ID or your password before it changes system-owned items (such as App Store apps).")
            },
            request: (
                "Allow…",
                {
                    HelperSetup.install { if PrivilegedHelper.isEnabled { openPrivacyPane("Privacy_AllFiles") } }
                }
            ), open: { openPrivacyPane("Privacy_AllFiles") }),
        Permission(
            title: "Local Network", anchor: "Privacy_LocalNetwork",
            status: {
                LocalNetworkAccess.shared.isAllowed
                    ? (true, "Allowed. File servers on your network appear under Network.")
                    : (nil, "Lets Porpoise list the file servers and shared folders on your network.")
            }, request: ("Allow…", { LocalNetworkAccess.shared.request { _ in } })),
    ]

    /// Everything Porpoise uses is available (each permission granted, the helper switched on).
    static var allPermissionsGranted: Bool {
        PrivacyAccess.hasFullDiskAccess && PrivacyAccess.appManagementState == .allowed && PrivilegedHelper.isEnabled
            && PrivilegedHelper.hasFullDiskAccess == true && LocalNetworkAccess.shared.isAllowed
    }

    // MARK: Asked for when first needed

    /// The permissions the welcome doesn't ask for: each is asked for, with a word on why, the first time an action
    /// needs it. (The helper is installed by the first action on a system-owned item: `FileOperationsController.authorize`.)
    enum FirstNeed {
        static let askedAppManagementKey = "askedAppManagement"
        /// The App Management state, and the check that finds it out (replaced in tests).
        static var appManagementState: () -> PrivacyAccess.AccessState = { PrivacyAccess.appManagementState }
        static var checkAppManagement: (@escaping () -> Void) -> Void = { done in checkAppManagementInBackground(then: done) }

        /// Moving, trashing or deleting an app needs App Management (macOS stops one app changing another).
        static func touchesApps(_ kind: FileOperationKind, _ sources: [URL]) -> Bool {
            [.move, .trash, .delete].contains(kind) && sources.contains { $0.isFileURL && $0.pathExtension == "app" }
        }

        /// The first time apps are moved or deleted while App Management isn't known to be on: checks it (macOS lists
        /// Porpoise, switched off, and says so), and calls `explain` if it's off. Once only: after that, Settings › System.
        static func appManagement(_ kind: FileOperationKind, _ sources: [URL], explain: @escaping () -> Void) {
            guard touchesApps(kind, sources), appManagementState() != .allowed,
                !Settings.store.bool(forKey: askedAppManagementKey)
            else { return }
            Settings.store.set(true, forKey: askedAppManagementKey)
            checkAppManagement { if appManagementState() == .denied { explain() } }
        }

        /// The first visit to Network (and each one while it's off): macOS asks whether Porpoise may look for servers;
        /// `denied` runs when the answer is no.
        static func localNetwork(denied: @escaping () -> Void) {
            guard !LocalNetworkAccess.shared.isAllowed else { return }
            LocalNetworkAccess.shared.request { allowed in if !allowed { denied() } }
        }
    }

    /// A harmless change to another app (an empty file, removed at once). macOS checks App Management on it:
    /// if Porpoise isn't allowed, it is added to the list (switched off) and macOS shows a notification.
    static func requestAppManagement(then done: (() -> Void)? = nil) { checkAppManagementInBackground(openSettingsIfDenied: true, then: done) }

    /// The App Management check, off the main thread: it scans /Applications and reads code signatures.
    /// Silent unless `openSettingsIfDenied`.
    static func checkAppManagementInBackground(openSettingsIfDenied: Bool = false, then done: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            checkAppManagement(openSettingsIfDenied: openSettingsIfDenied)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: PrivacyAccess.statusChanged, object: nil)
                done?()
            }
        }
    }

    static func checkAppManagement(openSettingsIfDenied: Bool) {
        let state = PrivacyAccess.checkAppManagement()
        guard openSettingsIfDenied else { return }
        if state == nil {
            DispatchQueue.main.async { openPrivacyPane("Privacy_AppBundles") }
        } else if state != .allowed {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { openPrivacyPane("Privacy_AppBundles") }
        }
    }

    static func openPrivacyPane(_ anchor: String) {
        // The Privacy & Security extension's URL (macOS 13+) opens the exact list, e.g. Full Disk Access.
        guard let u = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)") else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(u, configuration: config)
    }
}

import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

/// The first-run welcome is one sheet of two steps on the browser window (the first also offers the key set and the
/// default file browser), and the other permissions are asked for
/// when an action first needs them. These tests replace process-wide permission hooks and read/write Settings.store;
/// take the shared settings turn as well as serializing this suite's own tests.
@MainActor @Suite(.serialized, .isolatedSettings) struct OnboardingTests {
    private func withWelcome(granted: Bool, _ body: (OnboardingWindowController, NSWindow) throws -> Void) throws {
        let saved = (OnboardingWindowController.diskAccess, Settings.store.object(forKey: OnboardingWindowController.doneKey))
        let browser = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        browser.isReleasedWhenClosed = false
        OnboardingWindowController.diskAccess = { granted ? .ready : .off }
        defer {
            // The sheet first, then the window it's on.
            OnboardingWindowController.shared?.finish()
            browser.orderOut(nil)  // not close(): the last window closed would quit the test host
            OnboardingWindowController.diskAccess = saved.0
            Settings.store.set(saved.1, forKey: OnboardingWindowController.doneKey)
        }
        Settings.store.removeObject(forKey: OnboardingWindowController.doneKey)
        browser.orderFront(nil)
        OnboardingWindowController.show(on: browser)
        let welcome = try #require(OnboardingWindowController.shared)
        try body(welcome, browser)
    }

    /// What a click does (`performClick` runs the button's tracking loop, which ends the test host's run loop).
    private func click(_ b: NSButton) { NSApp.sendAction(b.action!, to: b.target, from: b) }

    private func texts(in view: NSView) -> [String] {
        view.subviews.flatMap { v in ((v as? NSTextField).map { [$0.stringValue] } ?? []) + texts(in: v) }
    }

    @Test func theWelcomeIsASheetOfTwoStepsWithBack() throws {
        #expect(OnboardingWindowController.Step.allCases.count <= 2)
        try withWelcome(granted: false) { welcome, browser in
            #expect(browser.attachedSheet === welcome.window)
            #expect(OnboardingWindowController.debugStep == "welcome")
            #expect(welcome.back.isHidden && welcome.primary.title == "Continue" && welcome.secondary.title == "Skip")
            click(welcome.primary)
            #expect(welcome.step == .fullDisk && !welcome.back.isHidden)
            #expect(welcome.primary.title == "Open System Settings" && !welcome.secondary.isHidden)
            click(welcome.back)
            #expect(welcome.step == .welcome && welcome.back.isHidden)
        }
    }

    /// The welcome step offers the key set and the default file browser; the permissions note names a real place.
    @Test func welcomeOffersTheKeySetAndTheDefaultBrowser() throws {
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        let saved = (OnboardingWindowController.setDefaultBrowser, OnboardingWindowController.isDefaultBrowser)
        var isDefault = false
        var asked: [Bool] = []
        OnboardingWindowController.isDefaultBrowser = { isDefault }
        OnboardingWindowController.setDefaultBrowser = { on, done in
            asked.append(on)
            isDefault = on
            done(nil)
        }
        defer { (OnboardingWindowController.setDefaultBrowser, OnboardingWindowController.isDefaultBrowser) = saved }
        Settings.shared.shortcutKeySet = .mac
        try withWelcome(granted: false) { welcome, _ in
            #expect(welcome.keySet.segmentCount == 2 && welcome.keySet.selectedSegment == 0)
            #expect(welcome.keySetHint.stringValue.contains("Return renames"))
            welcome.keySet.selectedSegment = 1
            welcome.keySetChanged(welcome.keySet)
            #expect(Settings.shared.shortcutKeySet == .dolphin && welcome.keySetHint.stringValue.contains("Return opens"))
            #expect(welcome.defaultBrowser.state == .off)
            welcome.defaultBrowser.state = .on
            welcome.defaultBrowserChanged(welcome.defaultBrowser)
            #expect(asked == [true] && welcome.defaultBrowser.state == .on)
            welcome.go(to: .fullDisk)
            let shown = texts(in: try #require(welcome.window?.contentView))
            #expect(shown.contains { $0.contains("Porpoise › Permissions") })
            #expect(!shown.contains { $0.contains("Settings › System") })
        }
        Settings.shared.shortcutKeySet = .mac
    }

    @Test func fileBrowserActionsIdentifyTheirRoleWhenReadIndividually() throws {
        _ = NSApplication.shared
        var readable = false
        let browser = BrowserIntegration(
            store: .init(read: { nil }, write: { _ in Issue.record("Unexpected write") }, synchronize: { true }),
            bundleID: "test.invalid", app: URL(fileURLWithPath: "/Test.app"),
            read: { _ in
                guard readable else { throw CocoaError(.fileReadUnknown) }
                return .unset
            }, write: { _, _ in Issue.record("Unexpected change") }, confirm: { _, _, _ in false }, coordinator: .init())
        let rows = BrowserIntegration.Role.allCases.map { BrowserIntegration.Row(browser, $0) }
        let labels = rows.compactMap { $0.button.accessibilityLabel() }
        #expect(Set(labels).count == 3 && labels.allSatisfy { $0.contains("Retry") })
        readable = true
        for row in rows {
            click(row.button)
            #expect(row.button.accessibilityLabel()?.contains("Use Porpoise") == true)
            #expect(row.button.accessibilityHelp() == row.label.stringValue)
        }
    }

    @Test func accessChangesKeepAnAccurateChoiceWithoutBlockingSetup() throws {
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        try withWelcome(granted: false) { welcome, browser in
            let content = try #require(welcome.window?.contentView)
            #expect(content.bounds.height <= browser.frame.height)
            content.layoutSubtreeIfNeeded()
            @MainActor func actions(_ view: NSView) -> [NSView] {
                if view.identifier?.rawValue.hasPrefix("browser-action-") == true { return [view] }
                return view.subviews.flatMap(actions)
            }
            let buttons = actions(content)
            #expect(buttons.count == 3)
            for button in buttons {
                let frame = button.convert(button.bounds, to: content)
                #expect(frame.minY >= OnboardingWindowController.pagesBottom && frame.height > 0)
                #expect(content.bounds.contains(frame))
            }
            welcome.go(to: .fullDisk)
            #expect(texts(in: content).contains("Full Disk Access is off."))
            #expect(welcome.secondary.title == "Not Now" && !welcome.secondary.isHidden)
            OnboardingWindowController.diskAccess = { .helperOff }
            welcome.checkAccess()
            #expect(texts(in: content).contains("Porpoise has access. Porpoise Helper is off."))
            #expect(welcome.primary.title == "Open System Settings" && !welcome.secondary.isHidden)
            OnboardingWindowController.diskAccess = { .helperUnknown }
            welcome.checkAccess()
            #expect(texts(in: content).contains("Porpoise has access. Helper access is unknown."))
            OnboardingWindowController.diskAccess = { .ready }
            welcome.checkAccess()
            #expect(texts(in: content).contains("Full Disk Access is on."))
            #expect(welcome.secondary.isHidden)
            OnboardingWindowController.diskAccess = { .off }
            welcome.checkAccess()
            #expect(texts(in: content).contains("Full Disk Access is off."))
            #expect(welcome.primary.title == "Open System Settings" && !welcome.secondary.isHidden)
        }
    }

    @Test func compactWelcomeKeepsPermissionChecksAndLetsUsersSkip() throws {
        Settings.shared.updateAppearance { $0.themeName = DesignTheme.glass.name }
        let original = OnboardingWindowController.isDefaultBrowser
        OnboardingWindowController.isDefaultBrowser = { false }
        defer { OnboardingWindowController.isDefaultBrowser = original }
        try withWelcome(granted: false) { welcome, _ in
            let content = try #require(welcome.window?.contentView)
            #expect(content.bounds.size == NSSize(width: 600, height: 498))
            #expect(welcome.keySet.isDescendant(of: content))
            #expect(!welcome.defaultBrowser.isDescendant(of: content))
            #expect(welcome.primary.title == "Continue" && welcome.secondary.title == "Skip")
            click(welcome.primary)
            #expect(welcome.primary.title == "Open System Settings" && welcome.secondary.title == "Skip")
            for access in [OnboardingWindowController.Access.helperOff, .helperUnknown, .ready, .off] {
                OnboardingWindowController.diskAccess = { access }
                welcome.checkAccess()
                #expect(welcome.secondary.isHidden == (access == .ready))
                #expect(welcome.primary.title == (access == .ready ? "Start Using Porpoise" : "Open System Settings"))
            }
            click(welcome.back)
            #expect(welcome.keySet.isDescendant(of: content))
        }
    }

    @Test func compactStepAndRevealStateAreAccessibleAndWideLabelsFit() throws {
        var mono = DesignTheme.glass
        mono.name = "Monospace test"
        mono.options["font"] = "monospaced"
        mono.metrics["fontSize"] = 18
        Settings.shared.updateAppearance {
            $0.designThemes = [mono]; $0.themeName = mono.name
        }
        let original = OnboardingWindowController.isDefaultBrowser
        var reveal = false
        OnboardingWindowController.isDefaultBrowser = { reveal }
        defer { OnboardingWindowController.isDefaultBrowser = original }
        try withWelcome(granted: false) { welcome, _ in
            let content = try #require(welcome.window?.contentView)
            @MainActor func visible(_ view: NSView) -> [NSView] {
                if view.isHidden { return [] }
                return [view] + view.subviews.flatMap(visible)
            }
            #expect(visible(content).contains { $0.accessibilityLabel()?.contains("Step 1 of 2") == true })
            let roles = try #require(visible(content).first { $0.identifier?.rawValue == "onboarding-browser-roles" })
            #expect((roles.accessibilityValue() as? NSNumber)?.boolValue == false)
            reveal = true
            welcome.checkAccess()
            #expect((roles.accessibilityValue() as? NSNumber)?.boolValue == true)
            click(welcome.primary)
            #expect(visible(content).contains { $0.accessibilityLabel()?.contains("Step 2 of 2") == true })
            #expect(welcome.primary.compactTextSize.width > 179)
            for button in [welcome.primary, welcome.secondary, welcome.back] {
                #expect(button.compactTextSize.width + 2 * Tokens.Space.m <= button.frame.width)
                #expect(content.bounds.contains(button.frame))
            }
            #expect(welcome.secondary.frame.maxX < welcome.primary.frame.minX)
            #expect(welcome.back.frame.maxX < welcome.secondary.frame.minX)
        }
    }

    @Test func grantedFullDiskAccessCollapsesToOneLine() throws {
        try withWelcome(granted: true) { welcome, _ in
            welcome.go(to: .fullDisk)
            let shown = texts(in: try #require(welcome.window?.contentView))
            #expect(shown.contains("Full Disk Access is on."))
            #expect(!shown.contains { $0.hasPrefix("Click") || $0.hasPrefix("Switch on") })
            #expect(welcome.primary.title == "Start Using Porpoise" && welcome.secondary.isHidden)
        }
    }

    @Test func skippingClosesWithoutAWarningAndIsntAskedAgain() throws {
        try withWelcome(granted: false) { welcome, browser in
            click(welcome.secondary)
            #expect(browser.attachedSheet == nil)
            #expect(OnboardingWindowController.shared == nil && OnboardingWindowController.debugStep == "none")
            #expect(Settings.store.bool(forKey: OnboardingWindowController.doneKey))
        }
    }

    /// The pager dots read at 3:1 at least on the window background, light and dark; the current one is a capsule.
    @Test func pagerDotsAreVisible() throws {
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        Theme.lookChanged()
        func luminance(_ c: NSColor) -> CGFloat {
            let c = c.usingColorSpace(.sRGB)!
            func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            var ratio: CGFloat = 0
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let bg = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)!
                let dot = OnboardingWindowController.dotColor.usingColorSpace(.sRGB)!
                // The dot's alpha over the background.
                let a = dot.alphaComponent
                let shown = NSColor(
                    srgbRed: dot.redComponent * a + bg.redComponent * (1 - a), green: dot.greenComponent * a + bg.greenComponent * (1 - a),
                    blue: dot.blueComponent * a + bg.blueComponent * (1 - a), alpha: 1)
                let (l1, l2) = (luminance(shown), luminance(bg))
                ratio = (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
            }
            #expect(ratio >= 3, "\(name.rawValue): \(ratio)")
        }
        try withWelcome(granted: false) { welcome, _ in
            let widths = welcome.dots.arrangedSubviews.map(\.frame.width)
            #expect(widths.count == 2 && widths[0] == 16 && widths[1] == 8)
        }
    }

    @Test func appManagementIsAskedTheFirstTimeAnAppIsMoved() {
        let saved = (
            SystemIntegration.FirstNeed.appManagementState, SystemIntegration.FirstNeed.checkAppManagement,
            Settings.store.object(forKey: SystemIntegration.FirstNeed.askedAppManagementKey)
        )
        defer {
            SystemIntegration.FirstNeed.appManagementState = saved.0
            SystemIntegration.FirstNeed.checkAppManagement = saved.1
            Settings.store.set(saved.2, forKey: SystemIntegration.FirstNeed.askedAppManagementKey)
        }
        var state = PrivacyAccess.AccessState.unknown
        var checks = 0, explained = 0
        SystemIntegration.FirstNeed.appManagementState = { state }
        SystemIntegration.FirstNeed.checkAppManagement = { done in
            checks += 1
            state = .denied
            done()
        }
        Settings.store.removeObject(forKey: SystemIntegration.FirstNeed.askedAppManagementKey)
        let app = URL(fileURLWithPath: "/Applications/Some.app"), doc = URL(fileURLWithPath: "/tmp/notes.txt")
        // Copies, and anything that isn't an app, need nothing.
        SystemIntegration.FirstNeed.appManagement(.copy, [app]) { explained += 1 }
        SystemIntegration.FirstNeed.appManagement(.move, [doc]) { explained += 1 }
        #expect(checks == 0 && explained == 0)
        #expect(!SystemIntegration.FirstNeed.touchesApps(.move, [URL(string: "sftp://host/Some.app")!]))
        // The first app moved: checked, and explained since it's off.
        SystemIntegration.FirstNeed.appManagement(.move, [doc, app]) { explained += 1 }
        #expect(checks == 1 && explained == 1)
        // Only once.
        SystemIntegration.FirstNeed.appManagement(.trash, [app]) { explained += 1 }
        #expect(checks == 1 && explained == 1)
        // Already allowed: never asked.
        Settings.store.removeObject(forKey: SystemIntegration.FirstNeed.askedAppManagementKey)
        state = .allowed
        SystemIntegration.FirstNeed.appManagement(.delete, [app]) { explained += 1 }
        #expect(checks == 1 && explained == 1)
    }

    @Test func boxRegistrationEnablesConnectWithoutDisplayingOrPersistingTheSecretInSettings() throws {
        _ = NSApplication.shared
        try #require(CredentialStores.isIsolated)
        Settings.store.removeObject(forKey: "boxClientID")
        let currentID = UUID().uuidString
        defer { try? BoxApplicationSecret.remove(clientID: currentID) }
        let old = CloudAccounts.shared.backend
        defer { CloudAccounts.shared.backend = old }
        let box = DemoCloudBackend()
        var installations = 0
        CloudAccounts.shared.backend = AppDelegate.productionCloudBackend(catalog: { CloudProviderDescriptor.catalog }) { provider in
            if provider == .box { installations += 1; return box }
            return DemoCloudBackend()
        }
        let picker = ConnectSheet(open: { _ in Issue.record("Unexpected navigation") })
        defer { picker.close(nil) }
        func tiles(_ view: NSView) -> [ConnectTile] { ((view as? ConnectTile).map { [$0] } ?? []) + view.subviews.flatMap(tiles) }
        func boxTile() throws -> ConnectTile? {
            picker.show(.pick)
            return tiles(try #require(picker.window?.contentView)).first { $0.identifier?.rawValue == "tile-box" }
        }
        #expect(try boxTile() == nil)
        let editor = BoxRegistrationEditor()
        editor.client.stringValue = currentID
        #expect(throws: CloudOAuthError.self) { try editor.apply(.alertFirstButtonReturn) { false } }
        #expect(!CloudProvider.box.descriptor.canConnectInProduction && installations == 0)
        editor.secret.stringValue = "synthetic"
        try editor.apply(.alertFirstButtonReturn) { false }
        #expect(editor.secret.stringValue.isEmpty)
        #expect(Settings.store.object(forKey: "boxClientSecret") == nil)
        #expect(Settings.store.string(forKey: "boxClientID") == currentID)
        let again = BoxRegistrationEditor()
        #expect(!again.client.isEditable && again.secret.stringValue.isEmpty)
        again.secret.stringValue = "discard"
        try again.apply(.alertSecondButtonReturn) { false }
        #expect(again.secret.stringValue.isEmpty && BoxConfiguration.selected().clientSecret == "synthetic")
        let tile = try #require(try boxTile())
        #expect(tile.accessibilityLabel() == "Box" && tile.isAccessibilityElement())
        try #require(tile.accessibilityPerformPress())
        #expect(picker.page == .waiting(.box) && installations == 1 && box.isSigningIn)
        #expect(throws: CloudConnectionError.busy) { try again.apply(.alertThirdButtonReturn) { true } }
        #expect(CloudProvider.box.descriptor.canConnectInProduction)
        picker.close(nil)
        try again.apply(.alertThirdButtonReturn) { false }
        #expect(try boxTile() == nil)
        #expect(!CloudProvider.box.descriptor.canConnectInProduction && box.browserRequests.count == 1)
    }

    @Test func oneDriveRegistrationChangesThePickerAndRoutingWithoutRestart() throws {
        _ = NSApplication.shared
        Settings.store.removeObject(forKey: "oneDriveClientID")
        Settings.store.set("fixture", forKey: "dropboxAppKey")
        let old = CloudAccounts.shared.backend
        defer { CloudAccounts.shared.backend = old }
        let oneDrive = DemoCloudBackend()
        var created = [CloudProvider]()
        let backend = AppDelegate.productionCloudBackend(catalog: { CloudProviderDescriptor.catalog }) { provider in
            created.append(provider)
            return provider == .oneDrive ? oneDrive : DemoCloudBackend()
        }
        CloudAccounts.shared.backend = backend
        let sheet = ConnectSheet(open: { _ in Issue.record("Unexpected navigation") })
        defer { sheet.close(nil) }
        let limit = "OneDrive requires a client ID in Settings."
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func picker() throws -> NSView {
            sheet.show(.pick)
            return try #require(sheet.window?.contentView)
        }
        let unavailable = try picker()
        #expect(texts(in: unavailable).contains(limit))
        #expect(!views(unavailable).contains { $0.identifier?.rawValue == "tile-oneDrive" })
        #expect(created == [.googleDrive, .dropbox])
        let form = FormBuilder()
        AccountsSettingsPage.build(form)
        let show = try #require(views(form.stack).compactMap { $0 as? NSButton }.first { $0.title == "Show Sign-in Configuration" })
        click(show)
        let row = try #require(form.stack.arrangedSubviews.first { texts(in: $0).contains("OneDrive application (client) ID:") })
        let field = try #require(views(row).compactMap { $0 as? ClosureTextField }.first)
        #expect(field.isEditable && field.isEnabled && !field.isHiddenOrHasHiddenAncestor)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = form.view
        form.view.layoutSubtreeIfNeeded()
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(" fixture-client ", replacementRange: NSRange(location: 0, length: 0))
        try #require(field.sendAction(field.action, to: field.target))
        #expect(Settings.store.string(forKey: "oneDriveClientID") == "fixture-client")
        let ready = try picker()
        #expect(!texts(in: ready).contains(limit))
        let tile = try #require(views(ready).compactMap { $0 as? ConnectTile }.first { $0.identifier?.rawValue == "tile-oneDrive" })
        #expect(tile.accessibilityLabel() == "OneDrive" && tile.isAccessibilityElement())
        try #require(tile.accessibilityPerformPress())
        #expect(sheet.page == .waiting(.oneDrive))
        #expect(oneDrive.isSigningIn && oneDrive.browserRequests.count == 1)
        #expect(created == [.googleDrive, .dropbox, .oneDrive])
        let account = CloudAccount(id: "fixture", provider: .oneDrive, email: "sample@example.test", displayName: "Sample")
        oneDrive.finishSignIn(account)
        #expect(sheet.page == .connected(account.id))
        #expect(CloudAccounts.shared.availableRows(account.id) == [.myDrive])
        Settings.store.removeObject(forKey: "oneDriveClientID")
        #expect(backend.backends[.oneDrive] == nil)
        #expect(texts(in: try picker()).contains(limit))
        #expect(oneDrive.browserRequests.count == 1)
    }

    /// Connect (DS-9): tiles fit every name, six across, and each missing service has one explanation.
    @Test func connectTilesFitTheirNamesAndExplainMissingServices() throws {
        let titles = ConnectSheet.ServerKind.allCases.map(\.title) + CloudProvider.allCases.map(\.title)
        for t in titles {
            let width = (t as NSString).size(withAttributes: [.font: ConnectTile.titleFont]).width
            #expect(width <= ConnectTile.size.width - 8, "\(t): \(width)")
        }
        #expect(ConnectTile.size.width == 100)
        let browser = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        browser.isReleasedWhenClosed = false
        browser.orderFront(nil)
        let sheet = ConnectSheet.run(window: browser) { _ in }
        defer {
            sheet.close(nil)
            browser.orderOut(nil)  // not close(): the last window closed would quit the test host
        }
        let content = try #require(sheet.window?.contentView)
        func tiles(_ v: NSView) -> [ConnectTile] { ((v as? ConnectTile).map { [$0] } ?? []) + v.subviews.flatMap(tiles) }
        #expect(tiles(content).allSatisfy { $0.isAccessibilityElement() && $0.accessibilityRole() == .button })
        let ids = Set(tiles(content).compactMap { $0.identifier?.rawValue })
        let labels = texts(in: content)
        #expect(labels.contains { $0.contains("read, create, edit and delete files across your Drive") })
        for provider in CloudProvider.allCases {
            let enabled = provider.descriptor.canConnectInProduction
            #expect(ids.contains("tile-" + provider.rawValue) == enabled)
            if let reason = provider.descriptor.connectionLimit {
                #expect(labels.filter { $0 == reason }.count == 1)
            }
        }
        #expect(content.frame.width >= ConnectTile.rowWidth(ConnectSheet.ServerKind.allCases.count) + 2 * Tokens.Space.xl)
        // UI-5: the page sits on the sheet's 20-pt margins.
        content.layoutSubtreeIfNeeded()
        let page = try #require(content.subviews.first)
        let f = page.frame
        for (edge, value) in [
            ("left", f.minX), ("right", content.bounds.width - f.maxX), ("top", content.bounds.height - f.maxY), ("bottom", f.minY),
        ] {
            #expect(abs(value - Tokens.Space.xl) < 0.5, "\(edge) margin \(value)")
        }
    }
}

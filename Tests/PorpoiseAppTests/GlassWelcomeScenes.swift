import AppKit
import PorpoiseServices
import Testing

@testable import Porpoise

/// The command-line test host has a generic executable icon. Supply the packaged artwork without changing the app or the Dock.
@MainActor func captureWelcome(_ dark: Bool) async throws {
    try #require(Settings.isTesting)
    typealias Welcome = OnboardingWindowController
    let access = Welcome.diskAccess
    let browser = Welcome.isDefaultBrowser
    let shortcuts = Settings.shared.shortcutKeySet
    defer {
        Welcome.diskAccess = access
        Welcome.isDefaultBrowser = browser
        Settings.shared.shortcutKeySet = shortcuts
    }
    Welcome.diskAccess = { .off }
    Welcome.isDefaultBrowser = { false }
    Settings.shared.shortcutKeySet = .mac
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let icon = try #require(NSImage(contentsOf: root.appendingPathComponent("Resources/Helper/Porpoise Helper.app/Contents/Resources/AppIcon.icns")))
    let owner = Welcome(applicationIcon: icon)
    let window = try #require(owner.window)
    defer { window.orderOut(nil) }
    for (scene, step) in [(14, Welcome.Step.welcome), (15, .fullDisk)] {
        owner.go(to: step)
        window.layoutIfNeeded()
        try GlassCapture.save(window, scene: scene, dark: dark)
    }
}

import AppKit
import PorpoiseServices

#if PORPOISE_TEST_HOOKS
// The dedicated prototype bundle is isolated even when opened from Finder, before any settings or migration.
if let prototype = TestEnvironment.prototype(Bundle.main.bundleIdentifier) {
    guard setenv("PORPOISE_DEFAULTS_SUITE", prototype.suite, 1) == 0,
        setenv("PORPOISE_BRIDGE", prototype.bridge, 1) == 0,
        TestEnvironment.defaultsSuite.value() == prototype.suite
    else { exit(1) }
}
#endif

// Desktop Mode's watcher: puts the desktop settings back if this app ends without doing so (DesktopSettingsGuard).
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == DesktopSettingsGuard.sentinelArgument {
    guard CommandLine.arguments.count == 5, let parent = pid_t(CommandLine.arguments[2]),
        let activation = UUID(uuidString: CommandLine.arguments[4])
    else { exit(1) }
    DesktopSettingsGuard.runSentinel(parent: parent, suite: CommandLine.arguments[3], activation: activation)
}

// ssh calls the app back as its password/confirmation prompt (SSH_ASKPASS).
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--askpass" {
    AskPass.runHelper(prompt: CommandLine.arguments.dropFirst(2).joined(separator: " "))
}

Migration.run()

// Porpoise reopens its own windows (SessionState); they aren't restorable by AppKit. Without this, a crash soon after
// a launch made the next launch stop at AppKit's "reopen windows?" alert, before any window, the bridge included.
Settings.store.register(defaults: ["ApplePersistenceIgnoreState": true])

let app = NSApplication.shared
app.delegate = AppDelegate.shared
app.setActivationPolicy(.regular)
app.run()

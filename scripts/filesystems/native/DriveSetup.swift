import AppKit
import FSKit
import ServiceManagement

// The operating system owns extension approval. Show the actual registered
// extensions, including an independently installed copy with a matching ID.
@main
struct DriveSetup {
    static let directory = "/Applications/Porpoise Drivers/"
    static let expected = [
        ("NTFS", "Volisle", "top.qisw.volisle.filesystem"),
        ("ext4", "ExtBridge", "de.nexami.ExtBridge.FSModule"),
    ]

    static func running(_ format: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["print", "system/app.porpoise.native.drives." + format.lowercased()]
        let output = Pipe()
        task.standardOutput = output
        do {
            try task.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            return task.terminationStatus == 0
                && String(decoding: data, as: UTF8.self)
                    .split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "state = running" }
        } catch { return false }
    }

    @MainActor static func uninstall() {
        let confirm = NSAlert()
        confirm.messageText = "Remove Porpoise and both drive services?"
        confirm.informativeText =
            "Quit Porpoise, eject and disconnect external drives, then remove drive-service from Full Disk Access. Independently installed drivers will be left alone."
        confirm.addButton(withTitle: "Cancel")
        confirm.addButton(withTitle: "Remove Porpoise")
        guard confirm.runModal() == .alertSecondButtonReturn else { return }
        var error: NSDictionary?
        let command = #"do shell script "/Library/PrivilegedHelperTools/app.porpoise.native.drives/remove-porpoise" with administrator privileges"#
        let success = NSAppleScript(source: command)?.executeAndReturnError(&error) != nil && error == nil
        let result = NSAlert()
        let keptApp = FileManager.default.fileExists(atPath: "/Applications/Porpoise.app")
        let removed = keptApp ? "Drive support was removed. The changed Porpoise app was kept." : "Porpoise was removed"
        result.messageText = success ? removed : "Removal could not be confirmed"
        result.informativeText =
            success
            ? "Remove drive-service from Full Disk Access if still listed." : "Check that drives are disconnected and the installation is intact."
        result.runModal()
    }

    // ExtBridge creates its per-user defaults only on first launch. Let the
    // signed app do this itself, without changing any existing preferences.
    @MainActor
    static func initializeProvider() async -> Bool {
        let url = URL(fileURLWithPath: directory + "ExtBridge.app")
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = [
            "--verify", "--strict", "--deep", "--arch", "arm64",
            #"-R=anchor apple generic and cdhash H"9c4e465ace25a41abdd4b058b5894317abcf2faf""#, url.path,
        ]
        do {
            try verify.run()
            verify.waitUntilExit()
            guard verify.terminationStatus == 0, url.resolvingSymlinksInPath().path == url.path,
                let id = Bundle(url: url)?.bundleIdentifier,
                NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
            else { return false }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true
            config.arguments = ["--login"]
            config.createsNewApplicationInstance = true
            let instance = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            guard instance.bundleURL?.path == url.path else { return false }
            for _ in 0..<100 {
                if instance.isFinishedLaunching { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let launched = instance.isFinishedLaunching
            // Launch completion does not prove that first-run preferences were saved.
            if launched { try? await Task.sleep(for: .seconds(6)) }
            guard instance.terminate() else { return false }
            for _ in 0..<50 {
                if instance.isTerminated { return launched }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch { return false }
        return false
    }

    @MainActor
    static func main() async {
        guard getuid() >= 501, geteuid() == getuid() else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let pause = "/private/var/db/app.porpoise.drives.paused"
        if FileManager.default.fileExists(atPath: pause) {
            app.activate(ignoringOtherApps: true)
            let question = NSAlert()
            question.messageText = "Automatic mounting is paused"
            question.informativeText =
                "Resume to mount supported NTFS and ext4 drives read/write on their next connection, even with Porpoise closed."
            question.addButton(withTitle: "Keep Paused")
            question.addButton(withTitle: "Resume…")
            if question.runModal() == .alertSecondButtonReturn {
                let command = #"do shell script "/bin/rm -f /private/var/db/app.porpoise.drives.paused" with administrator privileges"#
                var error: NSDictionary?
                _ = NSAppleScript(source: command)?.executeAndReturnError(&error)
            }
        }
        for (_, name, _) in expected {
            let url = URL(fileURLWithPath: directory + name + ".app")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            LSRegisterURL(url as CFURL, true)
        }
        // LaunchServices may return before FSKit has enumerated the bundles.
        for _ in 0..<10 {
            if let registered = try? await FSClient.shared.installedExtensions,
                expected.allSatisfy({ item in registered.contains { $0.bundleIdentifier == item.2 } })
            {
                break
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        let initialize = CommandLine.arguments.count == 1 || CommandLine.arguments.dropFirst().elementsEqual(["--initialize-provider"])
        var initialized = true
        if initialize { initialized = await initializeProvider() }
        for _ in 0..<12 {
            var ready = true
            var lines: [String] = []
            do {
                let extensions = try await FSClient.shared.installedExtensions
                for (format, name, identifier) in expected {
                    let matches = extensions.filter { $0.bundleIdentifier == identifier }
                    let path = directory + name + ".app/Contents/Extensions/" + name + "FS.appex"
                    let status: String
                    if matches.isEmpty {
                        // FSKit may omit another developer's module even when
                        // PluginKit lists its exact installed path.
                        status =
                            FileManager.default.fileExists(atPath: path)
                            ? "Installed. Check General → Login Items → By Category → File System Extensions."
                            : "Extension missing"
                    } else if matches.count != 1 || matches[0].url.resolvingSymlinksInPath().path != path {
                        status = "Another installation detected"
                    } else if matches[0].isEnabled {
                        lines.append("\(format) (\(name)) — Enabled")
                        continue
                    } else {
                        status = "Needs approval"
                    }
                    ready = false
                    lines.append("\(format) (\(name)) — \(status)")
                }
            } catch {
                ready = false
                lines = ["Could not read the file system extension settings."]
            }
            for (format, _, _) in expected where !running(format) {
                lines.append("\(format) background service unavailable.")
                ready = false
            }
            if !initialized {
                lines.append("Could not confirm ext4 initialization. Disconnect drives and reopen Porpoise Drive Setup.")
            } else if initialize {
                lines.append("Eject in Finder before disconnecting a drive.")
            }
            app.activate(ignoringOtherApps: true)
            let panel = NSAlert()
            let paused = FileManager.default.fileExists(atPath: pause)
            panel.messageText = ready ? "Both file system extensions are enabled" : "Set up Porpoise drive support"
            if paused {
                panel.messageText = "Automatic mounting is paused"
                lines.append("Reopen Porpoise Drive Setup to resume.")
            }
            panel.informativeText =
                lines.joined(separator: "\n")
                + "\n\nWhen enabled and unpaused, supported USB drives mount read/write even with Porpoise closed. Both drivers can lose recent saves after a sync error. Keep backups.\n\nAllow removable volume access for drive-service. If macOS only offers Full Disk Access, add /Library/PrivilegedHelperTools/app.porpoise.native.drives/drive-service there. After an upgrade you may need to remove and re-add it."
            if ready {
                panel.addButton(withTitle: "Done")
                panel.addButton(withTitle: "Uninstall Porpoise…")
                if panel.runModal() == .alertSecondButtonReturn { uninstall() }
                return
            }
            panel.addButton(withTitle: "Open File System Extensions")
            panel.addButton(withTitle: "Check Again")
            panel.addButton(withTitle: "Close")
            panel.addButton(withTitle: "Uninstall Porpoise…")
            switch panel.runModal() {
            case .alertFirstButtonReturn:
                #if compiler(>=6.4)
                if #available(macOS 27, *), FSClient.shared.openFileSystemExtensionsSettings() {
                    break
                }
                #endif
                SMAppService.openSystemSettingsLoginItems()
            case .alertSecondButtonReturn: continue
            case NSApplication.ModalResponse(rawValue: 1003): uninstall(); return
            default: return
            }
            try? await Task.sleep(for: .seconds(2))
            for _ in 0..<240 {
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.systempreferences" { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}

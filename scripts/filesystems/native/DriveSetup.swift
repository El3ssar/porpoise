import AppKit
import FSKit
import ServiceManagement

// The operating system owns extension approval. Show the actual registered
// extensions, including an independently installed copy with a matching ID.
#if !ACCESS_TEST
@main
#endif
struct DriveSetup {
    static let servicePath = "/Library/PrivilegedHelperTools/app.porpoise.native.drives/drive-service"

    enum Access: String {
        case unknown, checking, denied, verified, unconfirmed, offline
        var message: String {
            switch self {
            case .unknown: return "Access not yet verified"
            case .checking: return "Checking drive…"
            case .denied: return "macOS denied drive-service access"
            case .verified: return "Verified local read/write mount"
            case .unconfirmed: return "Mount not confirmed. The drive may be busy or unsupported."
            case .offline: return "Background service unavailable"
            }
        }
    }

    static func decode(_ text: String, pid: Int32, user: uid_t, now: UInt64) -> Access {
        let parts = text.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 4, pid > 0, Int32(parts[0]) == pid, uid_t(parts[1]) == user,
            let stamp = UInt64(parts[2]), stamp <= now, now - stamp <= 900 * NSEC_PER_SEC,
            let result = Access(rawValue: String(parts[3]))
        else { return .unknown }
        return result
    }

    static func access(_ format: String) -> Access {
        guard let pid = servicePID(format) else { return .offline }
        let path = "/private/var/run/app.porpoise.native.drives." + format.lowercased() + ".access"
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == 0, st.st_mode & S_IFMT == S_IFREG,
            st.st_mode & 0o022 == 0, st.st_size > 0, st.st_size <= 128
        else { return .unknown }
        var data = [UInt8](repeating: 0, count: Int(st.st_size))
        guard read(fd, &data, data.count) == data.count else { return .unknown }
        return decode(String(decoding: data, as: UTF8.self), pid: pid, user: getuid(), now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
    }

    static func verified(_ states: [Access]) -> Bool {
        states.count == expected.count && states.contains(.verified) && states.allSatisfy { $0 == .verified || $0 == .unknown }
    }

    // No test drive is expected during installation. A quiet update does not
    // imply that a mount has been verified, and never grants a permission.
    static func quietUpgrade(ready: Bool, states: [Access]) -> Bool {
        ready && states.count == expected.count && !states.contains(.denied) && !states.contains(.offline)
    }

    static func registered(_ format: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/app.porpoise.native.drives/registration")
        task.arguments = [format]
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch { return false }
    }

    @MainActor static func permissions() {
        let prompt = NSAlert()
        prompt.messageText = "Allow the background service to access USB drives"
        prompt.informativeText = """
            In Privacy & Security → Files & Folders, expand drive-service and turn on Removable Volumes. Permission for Porpoise alone does not cover this service.

            If drive-service is missing, Full Disk Access is a broader alternative. It allows access to other protected files too. Choose it only if you agree. Click +, press ⇧⌘G and paste this path, then enable drive-service. After an update, remove and re-add any old entry.

            """
        let field = NSTextField(labelWithString: servicePath)
        field.isSelectable = true
        field.cell?.wraps = true
        field.lineBreakMode = .byCharWrapping
        field.maximumNumberOfLines = 3
        field.frame = NSRect(x: 0, y: 0, width: 380, height: 44)
        prompt.accessoryView = field
        prompt.addButton(withTitle: "Open Files & Folders")
        prompt.addButton(withTitle: "Copy Path & Open Full Disk Access")
        prompt.addButton(withTitle: "Back")
        let page: String
        switch prompt.runModal() {
        case .alertFirstButtonReturn: page = "Privacy_FilesAndFolders"
        case .alertSecondButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(servicePath, forType: .string)
            page = "Privacy_AllFiles"
        default: return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + page) {
            NSWorkspace.shared.open(url)
        }
    }

    static let directory = "/Applications/Porpoise Drivers/"
    static let expected = [
        ("NTFS", "Volisle", "top.qisw.volisle.filesystem"),
        ("ext4", "ExtBridge", "de.nexami.ExtBridge.FSModule"),
    ]

    static func servicePID(_ format: String) -> Int32? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["print", "system/app.porpoise.native.drives." + format.lowercased()]
        let output = Pipe()
        task.standardOutput = output
        do {
            try task.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return nil }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard lines.contains("state = running"), lines.contains("program = " + servicePath),
                let pid = lines.first(where: { $0.hasPrefix("pid = ") })
            else { return nil }
            return Int32(pid.dropFirst(6))
        } catch { return nil }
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
        var upgrading = CommandLine.arguments.dropFirst().elementsEqual(["--upgrade"])
        let pause = "/private/var/db/app.porpoise.drives.paused"
        if FileManager.default.fileExists(atPath: pause) {
            if upgrading { return }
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
        var retries = 3
        while true {
            let states = expected.map { access($0.0) }
            var ready = true
            var lines: [String] = []
            do {
                let extensions = try await FSClient.shared.installedExtensions
                for (index, item) in expected.enumerated() {
                    let (format, name, identifier) = item
                    let matches = extensions.filter { $0.bundleIdentifier == identifier }
                    let path = directory + name + ".app/Contents/Extensions/" + name + "FS.appex"
                    let status: String
                    if matches.isEmpty {
                        // FSKit may omit another developer's module even when
                        // PluginKit lists its exact installed path.
                        if registered(format) {
                            let detail = states[index] == .verified ? "Verified by mount" : "Registered. Check File System Extensions."
                            lines.append("\(format) (\(name)) — \(detail)")
                            continue
                        }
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
            lines.append("")
            lines.append("Drive-service checks in the last 15 minutes")
            for (item, state) in zip(expected, states) {
                lines.append("\(item.0) — \(state.message)")
            }
            if !initialized {
                lines.append("Could not confirm ext4 initialization. Disconnect drives and reopen Drive Setup.")
            }
            let paused = FileManager.default.fileExists(atPath: pause)
            if upgrading {
                if paused || quietUpgrade(ready: ready, states: states) { return }
                // Give launchd and extension registration time to settle on an update.
                if retries > 0 && !states.contains(.denied) {
                    retries -= 1
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                // A manual recheck after an actionable problem always shows the result.
                upgrading = false
            }
            let confirmed = ready && initialized && !paused && verified(states)
            app.activate(ignoringOtherApps: true)
            let panel = NSAlert()
            if paused {
                panel.messageText = "Automatic mounting is paused"
                lines.append("Reopen Drive Setup to resume.")
            } else if states.contains(.denied) {
                panel.messageText = "Drive access was denied"
            } else if states.contains(.offline) {
                panel.messageText = "Drive service unavailable"
            } else if !ready {
                panel.messageText = "Check file system extensions"
            } else if confirmed {
                let tested = zip(expected, states).compactMap { $1 == .verified ? $0.0 : nil }.joined(separator: " and ")
                panel.messageText = "\(tested) drive access verified"
            } else {
                panel.messageText = "Drive access has not been verified"
            }
            if !paused && states.contains(.offline) {
                lines.append("Restart your Mac and check again in Tools → Automatic Drive Mounting.")
            } else if !paused && !confirmed {
                lines.append(
                    """

                    Enable both file system extensions and choose Drive Access. Connect a spare NTFS or ext4 USB test drive with no important data, then click Check Again, even if Finder shows nothing. Large drives can take several minutes. If access is still denied, eject and disconnect drives and restart your Mac.
                    """)
            }
            lines.append(
                """

                Supported drives mount read/write even with Porpoise closed. Keep backups. Both drivers can lose recent saves after a sync error. Eject before disconnecting.
                """)
            panel.informativeText = lines.joined(separator: "\n")
            if confirmed {
                panel.addButton(withTitle: "Done")
                panel.addButton(withTitle: "Check Again")
                panel.addButton(withTitle: "Uninstall Porpoise…")
                switch panel.runModal() {
                case .alertSecondButtonReturn: continue
                case .alertThirdButtonReturn: uninstall(); return
                default: return
                }
            }
            panel.addButton(withTitle: "Drive Access…")
            panel.addButton(withTitle: "Check Again")
            panel.addButton(withTitle: "Close")
            panel.addButton(withTitle: "Uninstall Porpoise…")
            panel.addButton(withTitle: "Open File System Extensions")
            switch panel.runModal() {
            case .alertFirstButtonReturn: permissions()
            case NSApplication.ModalResponse(rawValue: 1004):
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

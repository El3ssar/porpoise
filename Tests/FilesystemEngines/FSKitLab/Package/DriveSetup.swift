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

    // Diagnostics only. A running process never implies write approval.
    static func serviceStatus(_ format: String) async -> String {
        // launchd retains the previous failure while a new mount is active.
        // Prefer live, user-bound proof over historical exit status.
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/app.porpoise.lab.drives/drive-service")
        check.arguments = ["check", format.lowercased()]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        do {
            try check.run()
            check.waitUntilExit()
            if check.terminationReason == .exit && check.terminationStatus == 0 {
                return "Local read/write test volume verified."
            }
        } catch { return "Could not check the installed drive service." }

        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["print", "system/app.porpoise.lab.drives." + format.lowercased()]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return "Could not verify the background service." }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            switch lines.first(where: { $0.hasPrefix("last exit code = ") }) {
            case "last exit code = 5", "last exit code = 6", "last exit code = 7", "last exit code = 10":
                return format == "NTFS"
                    ? "Disk identity changed after read-only access ended. Check the disk before reconnecting."
                    : "Disk identity changed. Check the disk before reconnecting."
            case "last exit code = 13", "last exit code = 14", "last exit code = 15":
                return "Ejection unconfirmed. Keep the disk connected and check Finder."
            case "last exit code = 11", "last exit code = 12":
                return "The last mount could not be verified. Check the extension and eject the test disk."
            case "last exit code = 21":
                return "macOS denied the last drive access. Review drive-service in Privacy & Security, then reconnect the test disk."
            case "last exit code = 23":
                return "The disk failed verification after read-only access ended. Eject it and check the original image."
            case "last exit code = 19":
                return "macOS did not confirm unmount. Close files and check the disk in Finder."
            case "last exit code = 22":
                return "The service could not read the test disk. Check its connection."
            case "last exit code = 8":
                return "The test disk differs from the original image. Writes were refused."
            case "last exit code = 0", "last exit code = (never exited)", "last exit code = 1", "last exit code = 4":
                return lines.contains("state = running") ? "Background service running." : "Background service unavailable."
            default:
                return "Could not confirm the last service operation. Check the test disk."
            }
        } catch { return "Could not verify the background service." }
    }

    @MainActor
    static func main() async {
        guard getuid() >= 501, geteuid() == getuid() else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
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
                            ? "Installed. Confirm approval in System Settings."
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
            for (format, _, _) in expected {
                let status = await serviceStatus(format)
                lines.append("\(format) — \(status)")
            }
            app.activate(ignoringOtherApps: true)
            let panel = NSAlert()
            panel.messageText = ready ? "Both file system extensions are enabled" : "Set up Porpoise drive support"
            panel.informativeText =
                lines.joined(separator: "\n")
                + "\n\nUse only disposable virtual disks in this lab. Keep other drives disconnected. The drivers can write automatically and may lose recent saves after an error."
            if ready {
                panel.addButton(withTitle: "Done")
                panel.runModal()
                return
            }
            panel.addButton(withTitle: "Open File System Extensions")
            panel.addButton(withTitle: "Check Again")
            panel.addButton(withTitle: "Close")
            switch panel.runModal() {
            case .alertFirstButtonReturn:
                #if compiler(>=6.4)
                if #available(macOS 27, *), FSClient.shared.openFileSystemExtensionsSettings() {
                    break
                }
                #endif
                SMAppService.openSystemSettingsLoginItems()
            case .alertSecondButtonReturn: continue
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

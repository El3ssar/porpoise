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

    @MainActor
    static func main() async {
        guard getuid() >= 501, geteuid() == getuid() else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        for (_, name, _) in expected {
            let url = URL(fileURLWithPath: directory + name + ".app")
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            LSRegisterURL(url as CFURL, true)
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
                        status = "Not registered"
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

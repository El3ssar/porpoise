import AppKit
import CryptoKit

/// Standalone Sparkle installations can update the app, but their installer
/// helper may not be root-owned. Hand the bundled upgrade to macOS Installer.
@MainActor
enum DriveInstaller {
    nonisolated static var package: URL? { Bundle.main.url(forResource: "Porpoise", withExtension: "pkg") }

    static func offer() {
        guard let package else { return }
        let alert = NSAlert()
        alert.messageText = "Finish installing NTFS and ext4 support"
        alert.informativeText = """
            Eject and disconnect external drives, then save your work. Porpoise will quit and open the included installer. Approve the installation, then follow Porpoise Drive Setup.

            Supported USB drives will mount read/write even with Porpoise closed. Keep backups. Both drivers can lose recent saves after a sync error.
            """
        alert.addButton(withTitle: "Open Installer")
        alert.addButton(withTitle: "Later")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            // Installer replaces this app. Stage the signed bytes outside it.
            let data = try Data(contentsOf: package)
            guard let encoded = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
                let key = Data(base64Encoded: encoded),
                let signature = Data(
                    base64Encoded: try String(contentsOf: package.appendingPathExtension("sig"), encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)),
                try Curve25519.Signing.PublicKey(rawRepresentation: key).isValidSignature(signature, for: data)
            else { throw CocoaError(.fileReadCorruptFile) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let copy = folder.appendingPathComponent("Porpoise.pkg")
            try data.write(to: copy, options: .withoutOverwriting)
            let installer = URL(fileURLWithPath: "/System/Library/CoreServices/Installer.app")
            NSWorkspace.shared.open([copy], withApplicationAt: installer, configuration: .init()) { _, error in
                DispatchQueue.main.async {
                    if let error { NSApp.presentError(error) } else { NSApp.terminate(nil) }
                }
            }
        } catch { NSApp.presentError(error) }
    }
}

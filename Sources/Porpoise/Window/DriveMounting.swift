import AppKit

extension MainWindowController {
    @objc func showDriveMounting(_ sender: Any?) {
        guard let window else { return }
        if DriveInstaller.package != nil {
            DriveInstaller.offer()
            return
        }
        let setup = URL(fileURLWithPath: "/Applications/Porpoise Drive Setup.app")
        let service = "/Library/PrivilegedHelperTools/app.porpoise.native.drives/drive-service"
        let files = FileManager.default
        if files.isExecutableFile(atPath: service), files.fileExists(atPath: setup.path) {
            NSWorkspace.shared.openApplication(at: setup, configuration: .init()) { _, error in
                if let error {
                    DispatchQueue.main.async { NSApp.presentError(error) }
                }
            }
            return
        }
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil)
        alert.messageText = "Porpoise Drive Setup is unavailable"
        alert.informativeText =
            "Eject and disconnect external drives, then install Porpoise.pkg to add NTFS and ext4 support. An older drive service may still be running."
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }
}

import AppKit

extension MainWindowController {
    @objc func showDriveMounting(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil)
        let marker = "/private/var/db/app.porpoise.drives.paused"
        let files = FileManager.default
        let installed = files.isExecutableFile(atPath: "/Library/PrivilegedHelperTools/app.porpoise.drives/drive-service")
        let paused = files.fileExists(atPath: marker)
        alert.messageText = "NTFS and ext4 mounting is awaiting verification"
        let status: String
        if !installed {
            status =
                "Porpoise could not verify the installed service. An older service may still be running and writing to USB drives even if its files are missing or inaccessible. Keep important drives disconnected until you verify the service."
        } else if paused {
            status =
                "A pause marker is present. Previously mounted drives remain connected. An older service may ignore the marker and still write to USB drives. Keep important drives disconnected until the service is verified."
        } else {
            status =
                "An older installed service may still write to USB drives even when Porpoise is closed. Keep important drives disconnected until you verify the installed service."
        }
        alert.informativeText = """
            This build does not mount NTFS or ext4 drives. Checking an ext4 header alone cannot guarantee safe access without journal replay.

            \(status)
            """
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }
}

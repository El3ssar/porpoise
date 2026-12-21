#if PORPOISE_TEST_HOOKS
import AppKit
import PorpoiseServices

extension MainWindowController {
    @objc func mountImageCopy(_ sender: Any?) {
        guard let window else { return }
        let pick = NSOpenPanel()
        pick.title = "Mount Image Copy"
        pick.message = "Choose a trusted, raw NTFS or ext4 image. This experimental driver writes to a new copy. Use test data only."
        pick.prompt = "Choose Image"
        pick.resolvesAliases = false
        pick.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let source = pick.url else { return }
            let save = NSOpenPanel()
            save.canChooseDirectories = true
            save.canChooseFiles = false
            save.canCreateDirectories = true
            save.prompt = "Copy and Mount"
            save.message = "Choose local storage for Working.img. Eject Files before using the copy. ext4 writes are not journaled."
            save.beginSheetModal(for: window) { result in
                guard result == .OK, let folder = save.url, let self else { return }
                FilesystemImageSession(owner: self).start(source, in: folder)
            }
        }
    }
}

@MainActor
final class FilesystemImageSession {
    nonisolated private static let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
    nonisolated static var available: Bool {
        [FilesystemImage.Format.ntfs, .ext4].allSatisfy {
            FileManager.default.isExecutableFile(atPath: helpers.appendingPathComponent($0.executable).path)
        }
    }

    private weak var owner: MainWindowController?
    init(owner: MainWindowController) { self.owner = owner }

    func start(_ source: URL, in destination: URL) {
        owner?.view.statusBar.showMessage("Copying \(source.lastPathComponent)…")
        Task {
            do {
                let image = try await Task.detached(priority: .userInitiated) {
                    try FilesystemImage.prepare(source: source, destination: destination)
                }.value
                guard owner?.window?.isVisible == true else { return }
                let driver = Process()
                driver.executableURL = Self.helpers.appendingPathComponent(image.format.executable)
                driver.arguments = image.arguments
                driver.currentDirectoryURL = image.copy.deletingLastPathComponent()
                driver.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_CTYPE": "en_US.UTF-8"]
                driver.standardInput = FileHandle.nullDevice
                driver.standardOutput = FileHandle.nullDevice
                driver.standardError = FileHandle.nullDevice
                try driver.run()
                owner?.view.statusBar.showMessage("Mounting \(image.format.rawValue) copy…")
                try await observe(driver, image)
            } catch {
                owner?.reportError(error.localizedDescription)
            }
        }
    }

    private func observe(_ driver: Process, _ image: FilesystemImage) async throws {
        var opened = false
        var waiting = 0
        while driver.isRunning {
            try await Task.sleep(nanoseconds: opened ? 1_000_000_000 : 200_000_000)
            guard !opened, driver.isRunning else { continue }
            let mounted = await Task.detached {
                FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [])?
                    .contains { $0.standardizedFileURL.path == image.mountPoint.standardizedFileURL.path } == true
            }.value
            if mounted && driver.isRunning {
                opened = true
                owner?.addTab(url: image.mountPoint)
                owner?.view.statusBar.showMessage("Experimental \(image.format.rawValue) copy. Eject before using Working.img.")
            } else {
                waiting += 1
                if waiting == 75 {
                    owner?.reportError("Still waiting for the local mount at \(image.mountPoint.path).")
                }
            }
        }
        if !opened || driver.terminationStatus != 0 {
            owner?.reportError("The driver stopped. Original unchanged. Check the copy before reuse at \(image.copy.path).")
        } else {
            owner?.view.statusBar.showMessage("Image closed. Copy saved at \(image.copy.path)")
        }
    }
}
#endif

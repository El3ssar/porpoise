import AppKit
import Darwin
import FSKit

@main struct Owner {
    @MainActor static func main() {
        guard is_virtual_mac() == 1 else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = "Porpoise Lab"
            do {
                let extensions = try await FSClient.shared.installedExtensions
                let matches = extensions.filter { $0.bundleIdentifier == "app.porpoise.drivelab.module" }
                let expected = Bundle.main.bundleURL.appendingPathComponent("Contents/Extensions/PorpoiseLabModule.appex")
                if matches.count == 1, let module = matches.first,
                    module.url.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path {
                    alert.informativeText = module.isEnabled ? "This probe is enabled. Check the guest log for actual disk recognition." : "This probe is disabled."
                } else {
                    alert.informativeText = "FSKit has not identified this exact probe as the sole registered copy."
                }
            } catch {
                alert.informativeText = "FSKit could not report extension status."
            }
            app.activate()
            alert.runModal()
            app.terminate(nil)
        }
        app.run()
    }
}

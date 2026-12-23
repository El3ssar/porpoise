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
                if matches.isEmpty {
                    alert.informativeText = "FSKit returned no matching module."
                } else if matches.count > 1 {
                    alert.informativeText = "FSKit returned multiple matching modules."
                } else if let module = matches.first {
                    let same = module.url.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path
                    let state = module.isEnabled ? "enabled" : "disabled"
                    let location = same ? "this bundle" : "a different location"
                    alert.informativeText = "FSKit reports one matching module, \(state), at \(location)."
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

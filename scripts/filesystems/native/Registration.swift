import Foundation
import FSKit

@main
struct Registration {
    static func main() async {
        guard getuid() >= 501, getuid() == geteuid(), CommandLine.arguments.count == 2 else { exit(1) }
        let windows = CommandLine.arguments[1] == "NTFS"
        let name = windows ? "Volisle" : "ExtBridge"
        let identifier = windows ? "top.qisw.volisle.filesystem" : "de.nexami.ExtBridge.FSModule"
        let path = "/Applications/Porpoise Drivers/\(name).app/Contents/Extensions/\(name)FS.appex"
        if let extensions = try? await FSClient.shared.installedExtensions {
            let matches = extensions.filter { $0.bundleIdentifier == identifier }
            if !matches.isEmpty {
                guard matches.count == 1, matches[0].isEnabled,
                    matches[0].url.resolvingSymlinksInPath().path == path else { exit(1) }
                return
            }
        }
        // FSKit can hide modules from other developers. Require exactly one
        // enabled registration at the pinned location in this user's domain.
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        task.arguments = ["-m", "-A", "-D", "-v", "-i", identifier]
        task.standardOutput = pipe
        do {
            try task.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .filter { $0.contains(identifier) }
            guard task.terminationStatus == 0, lines.count == 1, lines[0].hasPrefix("+"),
                let start = lines[0].firstIndex(of: "/"),
                lines[0][start...].trimmingCharacters(in: .whitespaces) == path else { exit(1) }
        } catch { exit(1) }
    }
}

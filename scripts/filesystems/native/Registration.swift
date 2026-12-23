import Foundation
import FSKit

#if !REGISTRATION_TEST
@main
#endif
struct Registration {
    // A blank election means the OS default. It is not proof of approval.
    // Reject ignored, superseded, debugger, unknown and duplicate entries.
    static func registered(_ output: String, identifier: String, path: String) -> Bool {
        let lines = output.split(separator: "\n").filter { $0.contains(identifier) }
        guard lines.count == 1, let slash = lines[0].firstIndex(of: "/") else { return false }
        let line = lines[0]
        var prefix = line[..<slash].trimmingCharacters(in: .whitespaces)
        if prefix.hasPrefix("+") { prefix = prefix.dropFirst().trimmingCharacters(in: .whitespaces) }
        return prefix.hasPrefix(identifier + "(") &&
            line[slash...].trimmingCharacters(in: .whitespaces) == path
    }

    #if !REGISTRATION_TEST
    static func main() async {
        guard getuid() >= 501, getuid() == geteuid(), CommandLine.arguments.count == 2 else { exit(1) }
        guard ["NTFS", "ext4"].contains(CommandLine.arguments[1]) else { exit(1) }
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
        // eligible registration at the pinned location in this user's domain.
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        task.arguments = ["-m", "-A", "-D", "-v", "-i", identifier]
        task.standardOutput = pipe
        do {
            try task.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                registered(String(decoding: data, as: UTF8.self), identifier: identifier, path: path)
            else { exit(1) }
        } catch { exit(1) }
    }
    #endif
}

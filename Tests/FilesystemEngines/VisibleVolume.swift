import Foundation

// A separate client using the same volume discovery API as a Mac GUI app.
let expected = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
let manager = FileManager.default
let deadline = Date().addingTimeInterval(5)
repeat {
    let volumes = manager.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes)
    if volumes?.contains(where: { $0.standardizedFileURL.path == expected.path }) == true,
        manager.isWritableFile(atPath: expected.path)
    {
        if CommandLine.arguments.count == 3 {
            let source = URL(fileURLWithPath: CommandLine.arguments[2])
            let target = expected.appendingPathComponent("Foundation document.bin")
            do {
                try Data("previous version".utf8).write(to: target)
                try Data(contentsOf: source).write(to: target, options: .atomic)
            } catch {
                fputs("Atomic save failed: \(error)\n", stderr)
                exit(2)
            }
        }
        exit(0)
    }
    Thread.sleep(forTimeInterval: 0.1)
} while Date() < deadline
fputs("No visible writable volume at \(expected.path)\n", stderr)
exit(1)

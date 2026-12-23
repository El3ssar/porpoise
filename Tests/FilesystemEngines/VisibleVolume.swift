import Foundation

func flag(_ value: Bool?) -> String { value.map { $0 ? "yes" : "no" } ?? "unknown" }
let readOnly = ProcessInfo.processInfo.environment["PORPOISE_REQUIRE_RO"] == "1"
guard CommandLine.arguments.count == 2 || (!readOnly && CommandLine.arguments.count == 3) else {
    fputs("Expected a mount point and an optional writable-test payload.\n", stderr)
    exit(64)
}

// Keep discovery and native presentation separate. A visible mount can
// still be a remote volume to both Foundation and the kernel.
func reportVolume(_ url: URL) throws {
    let details = try url.resourceValues(forKeys: [
        .volumeIsInternalKey, .isHiddenKey, .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
        .volumeSupportsAdvisoryFileLockingKey, .volumeSupportsExtendedSecurityKey,
        .volumeSupportsRenamingKey, .volumeSupportsPersistentIDsKey,
    ])
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    var info = statfs()
    guard fstatfs(fd, &info) == 0 else { throw POSIXError(.EIO) }
    let kernelLocal = info.f_flags & UInt32(MNT_LOCAL) != 0
    var root = stat()
    guard fstat(fd, &root) == 0 else { throw POSIXError(.EIO) }
    let hidden = root.st_flags & UInt32(UF_HIDDEN) != 0
    let noBrowse = info.f_flags & UInt32(MNT_DONTBROWSE) != 0
    if readOnly,
        info.f_flags & UInt32(MNT_RDONLY) == 0
    {
        fputs("Read-only verification failed.\n", stderr)
        exit(4)
    }
    let restricted = UInt32(MNT_NODEV | MNT_NOSUID | MNT_NOEXEC)
    let protectedMount = info.f_flags & restricted == restricted
    let fields = [
        "kernelLocal=\(flag(kernelLocal))", "foundationLocal=\(flag(details.volumeIsLocal))",
        "ejectable=\(flag(details.volumeIsEjectable))", "removable=\(flag(details.volumeIsRemovable))",
        "internal=\(flag(details.volumeIsInternal))", "noBrowse=\(flag(noBrowse))",
        "hiddenFlag=\(flag(hidden))", "foundationHidden=\(flag(details.isHidden))",
        "locking=\(flag(details.volumeSupportsAdvisoryFileLocking))",
        "acl=\(flag(details.volumeSupportsExtendedSecurity))", "rename=\(flag(details.volumeSupportsRenaming))",
        "nodevNosuidNoexec=\(flag(protectedMount))",
        "nodev=\(flag(info.f_flags & UInt32(MNT_NODEV) != 0))",
        "nosuid=\(flag(info.f_flags & UInt32(MNT_NOSUID) != 0))",
        "noexec=\(flag(info.f_flags & UInt32(MNT_NOEXEC) != 0))",
        "persistentIDs=\(flag(details.volumeSupportsPersistentIDs))",
    ]
    fputs("Guest volume capabilities " + fields.joined(separator: " ") + "\n", stderr)
    if hidden || noBrowse || details.isHidden == true {
        fputs("Hidden volume root. Refusing client writes.\n", stderr)
        exit(5)
    }
    if ProcessInfo.processInfo.environment["PORPOISE_REQUIRE_LOCAL"] == "1",
        !kernelLocal || details.volumeIsLocal != true || details.volumeIsEjectable != true
            || details.volumeIsRemovable != true || !protectedMount
    {
        fputs("Local removable volume or mount restrictions missing. Refusing client writes.\n", stderr)
        exit(3)
    }
}

// A separate client using the same volume discovery API as a Mac GUI app.
let expected = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
let manager = FileManager.default
func listed(_ options: FileManager.VolumeEnumerationOptions) -> Bool? {
    manager.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: options)?
        .contains { $0.standardizedFileURL.path == expected.path }
}
let deadline = Date().addingTimeInterval(5)
repeat {
    if listed(.skipHiddenVolumes) == true,
        readOnly || manager.isWritableFile(atPath: expected.path)
    {
        try reportVolume(expected)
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
// Diagnose discovery separately from access. A hidden mount must never
// become eligible for the write test just because its path is accessible.
let mounted = listed([])
let visible = listed(.skipHiddenVolumes)
fputs("Discovery timed out: mounted=\(flag(mounted)) visible=\(flag(visible))\n", stderr)
if mounted == true {
    fputs("Writable=\(flag(manager.isWritableFile(atPath: expected.path)))\n", stderr)
    try reportVolume(expected)
}
exit(1)

import Darwin
import Foundation
import PorpoiseFileSystem
import PorpoiseTestSupport
import Testing

/// In a disposable VirtualMac only, set PORPOISE_GUEST_COPY to fat32, exfat, ntfs or ext4.
/// USB cases require the existing GuestUSB fixture and FSKitLab service. Never accept a path.
@Suite(.serialized)
struct ForeignCopyBenchmarkTests {
    private static let requested = ProcessInfo.processInfo.environment["PORPOISE_GUEST_COPY"]
    private let fm = FileManager.default

    private func volume(_ root: URL, type: String, device: String? = nil) throws {
        var fs = statfs()
        guard statfs(root.path, &fs) == 0,
            fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL),
            withUnsafeBytes(of: fs.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual(type.utf8) })
        else { throw POSIXError(.ENODEV) }
        if let device {
            guard withUnsafeBytes(of: fs.f_mntfromname, { $0.prefix { $0 != 0 }.elementsEqual(("/dev/" + device).utf8) })
            else { throw POSIXError(.ESTALE) }
        }
    }

    private func approvedUSB(_ kind: String) throws -> String {
        let task = Process(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/app.porpoise.lab.drives/drive-service")
        task.arguments = ["check", kind]
        task.standardOutput = output
        try task.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, let text = String(data: bytes, encoding: .utf8),
            text.wholeMatch(of: try Regex(#"disk[0-9]+s1\n"#)) != nil
        else { throw POSIXError(.EPERM) }
        return String(text.dropLast())
    }

    @Test(.enabled(if: requested != nil))
    func guestRoundTrip() throws {
        var model = [CChar](repeating: 0, count: 128)
        var size = model.count
        guard let kind = Self.requested, getuid() >= 501, getuid() == geteuid(),
            sysctlbyname("hw.model", &model, &size, nil, 0) == 0, String(cString: model).hasPrefix("VirtualMac")
        else { throw POSIXError(.EPERM) }
        let scratch = try Scratch(physical: true)
        try volume(scratch.url, type: "apfs")
        switch kind {
        case "fat32", "exfat":
            let fat = kind == "fat32"
            let disk = try DiskImage(name: "PPCOPY", megabytes: 512, fileSystem: fat ? "MS-DOS FAT32" : "ExFAT", in: scratch)
            try exercise(scratch, root: disk.volume, label: kind, large: 128 << 20, count: 1000, remount: { try disk.remount() }) {
                try volume(disk.volume, type: fat ? "msdos" : "exfat")
            }
        case "ntfs", "ext4":
            let windows = kind == "ntfs"
            let root = URL(fileURLWithPath: windows ? "/Volumes/PorpoiseWindows" : "/Volumes/PorpoiseExt", isDirectory: true)
            let device = try approvedUSB(kind)
            let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.ENODEV) }
            defer { close(fd) }
            try exercise(scratch, root: root, label: kind, large: 8 << 20, count: 128, remount: nil) {
                var pinned = stat(), live = stat()
                guard try approvedUSB(kind) == device, fstat(fd, &pinned) == 0, lstat(root.path, &live) == 0,
                    pinned.st_dev == live.st_dev, pinned.st_ino == live.st_ino
                else { throw POSIXError(.ESTALE) }
                try volume(root, type: windows ? "volisle" : "extbridge", device: device)
            }
        default: throw POSIXError(.EINVAL)
        }
    }

    @Test func localHarnessChecksBothDirectionsWithoutClaimingForeignResults() throws {
        let scratch = try Scratch()
        try exercise(scratch, root: scratch.folder("control"), label: nil, large: 65536, count: 12, remount: nil, validate: {})
    }

    private func exercise(
        _ scratch: Scratch, root: URL, label: String?, large: Int, count: Int,
        remount: (() throws -> Void)?, validate: () throws -> Void
    ) throws {
        try validate()
        let destination = root.appendingPathComponent("Copy-" + UUID().uuidString, isDirectory: true)
        guard mkdir(destination.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        // Keep outputs on the disposable fixture for independent verification.
        for (name, number, length) in [("small", count, 4096), ("large", 1, large)] {
            let from = try scratch.folder("input/" + name)
            let back = try scratch.folder("return/" + name)
            let files = (0..<number).map { from.appendingPathComponent("file-\($0)") }
            for (index, file) in files.enumerated() {
                let block = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 + index) })
                guard fm.createFile(atPath: file.path, contents: nil) else { throw POSIXError(.EIO) }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                for _ in 0..<(length / block.count) { try handle.write(contentsOf: block) }
                try handle.synchronize()
            }
            try validate()
            let remote = destination.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: remote, withIntermediateDirectories: false)
            let outbound = try copy(files, to: remote)
            try remount?()
            try validate()
            guard CopyVerification.verify(from, remote).ok else { throw POSIXError(.EIO) }
            let inbound = try copy(files.map { remote.appendingPathComponent($0.lastPathComponent) }, to: back)
            try validate()
            guard CopyVerification.verify(from, back).ok else { throw POSIXError(.EIO) }
            if let label {
                print("Verified \(label) files=\(number) bytes=\(number * length) remounted=\(remount != nil) write=\(outbound) read=\(inbound)")
            }
        }
    }

    private func copy(_ files: [URL], to folder: URL) throws -> (elapsedMS: Double, throughSyncMS: Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
        let job = FileJob(kind: .copy, sources: files, destinationFolder: folder)
        job.allowsClone = false
        _ = try job.run()
        let copied = elapsed()
        guard job.results.count == files.count, job.errors.isEmpty, job.denied.isEmpty, job.remainingSources.isEmpty
        else { throw POSIXError(.EIO) }
        for output in job.results {
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            try handle.synchronize()
        }
        return (copied, elapsed())
    }
}

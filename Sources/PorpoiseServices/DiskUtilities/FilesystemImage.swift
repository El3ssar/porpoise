#if PORPOISE_TEST_HOOKS
import Darwin
import Foundation

/// Local prototype. Only the private working copy is ever handed to a driver.
public struct FilesystemImage: Sendable {
    public enum Format: String, Sendable {
        case ntfs = "NTFS"
        case ext4 = "ext4"

        public var executable: String { self == .ntfs ? "ntfs-3g" : "fuse2fs" }

        static func identify(_ header: [UInt8]) throws -> Format {
            guard header.count >= 2048 else { throw Failure.unsupported }
            let ntfs = header[3..<11].elementsEqual("NTFS    ".utf8) && header[510] == 0x55 && header[511] == 0xaa
            let ext = header[1080] == 0x53 && header[1081] == 0xef
            guard ntfs != ext else { throw Failure.unsupported }
            if ntfs { return .ntfs }
            // ext superblock at 1024. Require extents and reject journal replay,
            // external journals, unchecked filesystems and pending orphan cleanup.
            guard header[1120] & 0x40 != 0 else { throw Failure.unsupported }
            guard header[1082] == 1, header[1083] == 0, header[1120] & 0x0c == 0,
                header[1256..<1260].allSatisfy({ $0 == 0 })
            else { throw Failure.unclean }
            return .ext4
        }
    }

    public enum Failure: LocalizedError {
        case unsupported, unclean, changed, nonLocal
        public var errorDescription: String? {
            switch self {
            case .unsupported: return "Choose a regular, raw, single-volume NTFS or ext4 image."
            case .unclean: return "This ext4 image needs checking or journal recovery on Linux."
            case .changed: return "The image changed while it was being copied."
            case .nonLocal: return "Choose an image and a working folder on local storage."
            }
        }
    }

    public let format: Format
    public let copy: URL
    public let mountPoint: URL
    public var arguments: [String] {
        let options = format == .ntfs ? ["-o", "no_detach,no_def_opts,norecover"] : ["-f", "-s", "-o", "fakeroot"]
        return [copy.path, mountPoint.path] + options
    }

    private static func check(_ success: Bool) throws {
        if !success { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    public static func prepare(source: URL, destination: URL) throws -> Self {
        guard source.isFileURL, destination.isFileURL,
            try source.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
            try destination.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw Failure.nonLocal }
        let input = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        try check(input >= 0)
        defer { close(input) }
        var original = stat()
        try check(fstat(input, &original) == 0)
        guard original.st_mode & S_IFMT == S_IFREG else { throw Failure.unsupported }
        var bytes = [UInt8](repeating: 0, count: 2048)
        guard pread(input, &bytes, 2048, 0) == 2048 else { throw Failure.unsupported }
        let format = try Format.identify(bytes)
        let folder = destination.resolvingSymlinksInPath().appendingPathComponent("Porpoise-\(format.rawValue)-\(UUID().uuidString)")
        let file = folder.appendingPathComponent("Working.img")
        let mount = folder.appendingPathComponent("Files")
        try check(mkdir(folder.path, 0o700) == 0)
        var complete = false
        defer {
            if !complete {
                unlink(file.path)
                rmdir(mount.path)
                rmdir(folder.path)
            }
        }
        try check(mkdir(mount.path, 0o700) == 0)
        let output = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        try check(output >= 0)
        defer { close(output) }
        try check(fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0)
        try check(fsync(output) == 0)
        var after = stat()
        var written = stat()
        try check(fstat(input, &after) == 0 && fstat(output, &written) == 0)
        guard written.st_size == original.st_size, after.st_size == original.st_size,
            after.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
            after.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec
        else { throw Failure.changed }
        complete = true
        return Self(format: format, copy: file, mountPoint: mount)
    }
}
#endif

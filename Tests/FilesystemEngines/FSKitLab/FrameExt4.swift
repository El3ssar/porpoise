import Foundation

@main struct FrameExt4 {
    @MainActor static func main() throws {
        let format: GuestUSB.Format
        switch Array(CommandLine.arguments.dropFirst()) {
        case []: format = .ext4
        case ["--ntfs"]: format = .ntfs
        default: throw POSIXError(.EINVAL)
        }
        guard let seed = try GuestUSB.readSeed(format) else { throw POSIXError(.ENOENT) }
        try FileHandle.standardOutput.write(contentsOf: GuestUSB.frame(seed, as: format))
    }
}

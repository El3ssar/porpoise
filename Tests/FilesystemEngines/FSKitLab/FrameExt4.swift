import Foundation

@main struct FrameExt4 {
    @MainActor static func main() throws {
        guard let seed = try GuestUSB.readSeed(.ext4) else { throw POSIXError(.ENOENT) }
        try FileHandle.standardOutput.write(contentsOf: GuestUSB.frame(seed, as: .ext4))
    }
}

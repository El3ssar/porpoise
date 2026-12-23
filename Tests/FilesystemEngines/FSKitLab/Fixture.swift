import CryptoKit
import FSKit
import Foundation

enum Fixture {
    static let size = 64 << 20
    private static let pin = "8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5"
    private static let lock = NSLock()

    private static let boot = "244be95ca5fd251a3459f97314c7ed9782de626154ac9420bf0c1a3201ded659"

    static func verify(
        virtual: Bool, lab: Bool, blockSize: UInt64, blocks: UInt64,
        _ read: (UnsafeMutableRawBufferPointer, Int) throws -> Int
    ) throws -> Bool {
        guard virtual, lab, blockSize == 512, blocks == UInt64(size / 512) else { return false }
        var sector = Data(count: 512)
        guard try sector.withUnsafeMutableBytes({ try read($0, 0) }) == 512 else { throw POSIXError(.EIO) }
        guard SHA256.hash(data: sector).map({ String(format: "%02x", $0) }).joined() == boot else { return false }
        var bytes = Data(count: size)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let chunk = 128 << 10
            for offset in stride(from: 0, to: size, by: chunk) {
                let part = UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + chunk)])
                guard try read(part, offset) == chunk else { throw POSIXError(.EIO) }
            }
        }
        guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == pin else { return false }
        // Keep the parser on precisely the bytes we verified, even if media changes.
        lock.lock()
        defer { lock.unlock() }
        return bytes.withUnsafeBytes { inspect_snapshot($0.baseAddress, $0.count) == 1 }
    }

    static func probe(
        virtual: Bool, lab: Bool, blockSize: UInt64, blocks: UInt64,
        _ read: (UnsafeMutableRawBufferPointer, Int) throws -> Int, report: (Bool) -> Void
    ) throws -> FSProbeResult {
        report(try verify(virtual: virtual, lab: lab, blockSize: blockSize, blocks: blocks, read))
        return .notRecognized
    }

    static func load() throws -> FSVolume {
        throw POSIXError(.ENOTSUP)
    }
}

import FSKit
import Foundation

@main struct Check {
    @MainActor static func main() throws {
        guard let seed = try GuestUSB.readSeed(.ntfs) else { throw POSIXError(.EINVAL) }
        let usb = try GuestUSB.frame(seed)
        guard usb.count == 68 << 20, usb[510..<512] == Data([0x55, 0xaa]),
            usb[450] == 7, usb[454..<462] == Data([0, 8, 0, 0, 0, 0, 2, 0]),
            usb[462..<510].allSatisfy({ $0 == 0 }), usb[(1 << 20)..<(65 << 20)] == seed
        else { throw POSIXError(.EINVAL) }
        if let linux = try GuestUSB.readSeed(.ext4) {
            let framed = try GuestUSB.frame(linux, as: .ext4)
            var damaged = linux
            damaged[8192] ^= 1
            guard framed.count == usb.count, framed[450] == 0x83, framed[451..<512] == usb[451..<512],
                framed[(1 << 20)..<(65 << 20)] == linux,
                (try? GuestUSB.frame(seed, as: .ext4)) == nil,
                (try? GuestUSB.frame(linux)) == nil,
                (try? GuestUSB.frame(damaged, as: .ext4)) == nil
            else { throw POSIXError(.EINVAL) }
            print("Verified ext4 USB partition and rejected mixed or modified fixtures.")
        }
        var reads = 0
        func verify(
            _ data: Data, virtual: Bool = true, lab: Bool = true, size: UInt64 = 512,
            blocks: UInt64 = 131072
        ) throws -> Bool {
            try Fixture.verify(virtual: virtual, lab: lab, blockSize: size, blocks: blocks) { buffer, offset in
                reads += 1
                return data.copyBytes(to: buffer, from: offset..<(offset + buffer.count))
            }
        }
        guard try !verify(seed, virtual: false), try !verify(seed, lab: false),
            try !verify(seed, size: 4096), try !verify(seed, blocks: .max), reads == 0
        else { throw POSIXError(.EINVAL) }
        var wrong = seed
        wrong[0] ^= 1
        guard try !verify(wrong), reads == 1 else { throw POSIXError(.EINVAL) }
        var verified = false
        let result = try Fixture.probe(
            virtual: true, lab: true, blockSize: 512, blocks: 131072,
            { buffer, offset in
                let start = (1 << 20) + offset
                return usb.copyBytes(to: buffer, from: start..<(start + buffer.count))
            }
        ) { verified = $0 }
        guard verified, result.result == .notRecognized else { throw POSIXError(.EIO) }
        do {
            _ = try Fixture.load()
            throw POSIXError(.EINVAL)
        } catch POSIXError.ENOTSUP {}
        var changed = seed
        changed[changed.count - 1] ^= 1
        guard try !verify(changed) else { throw POSIXError(.EINVAL) }
        do {
            _ = try Fixture.verify(virtual: true, lab: true, blockSize: 512, blocks: 131072) { buffer, _ in buffer.count - 1 }
            throw POSIXError(.EINVAL)
        } catch POSIXError.EIO {}
        guard inspect_snapshot(nil, Fixture.size) == 0,
            seed.withUnsafeBytes({ inspect_snapshot($0.baseAddress, $0.count - 1) }) == 0
        else { throw POSIXError(.EINVAL) }
        for inject: Int32 in [0, 1] {
            var copy = seed
            guard copy.withUnsafeMutableBytes({ memory_trial($0.baseAddress, $0.count, inject) }) == 1,
                copy != seed, try verify(seed)
            else { throw POSIXError(.EIO) }
        }
        print("NTFS memory copy verified after reopening. Failed flush blocked subsequent writes.")
        print("Verified Windows fixture root, rejected changed, short and absent input.")
    }
}

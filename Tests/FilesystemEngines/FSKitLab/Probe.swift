import FSKit
import Foundation
import OSLog

@main
struct PorpoiseLabModule: UnaryFileSystemExtension {
    var fileSystem: GuestFileSystem { GuestFileSystem() }
}

final class GuestFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    private let log = Logger(subsystem: "app.porpoise.drivelab.module", category: "fixture")

    // Only the offline guest lab. Never claim a disk or interfere with the system driver.
    func probeResource(resource: FSResource) async throws -> FSProbeResult {
        log.notice("Guest probe invoked")
        guard let device = resource as? FSBlockDeviceResource else { return .notRecognized }
        let virtual = is_virtual_mac() == 1
        let lab = virtual && lab_disc_present() == 1
        guard virtual else {
            log.notice("Virtual machine check failed")
            return .notRecognized
        }
        guard lab else {
            log.notice("Read-only lab disc unavailable")
            return .notRecognized
        }
        guard device.blockSize == 512, device.blockCount == UInt64(Fixture.size / 512) else {
            log.notice("Unexpected fixture geometry")
            return .notRecognized
        }
        log.notice("Guest block probe entered")
        do {
            return try Fixture.probe(
                virtual: virtual, lab: lab, blockSize: device.blockSize,
                blocks: device.blockCount,
                { buffer, offset in
                    try device.read(into: buffer, startingAt: off_t(offset), length: buffer.count)
                }
            ) { verified in
                if verified {
                    log.notice("Pinned Windows fixture and NTFS root verified")
                } else {
                    log.notice("Guest fixture rejected")
                }
            }
        } catch {
            log.error("Guest fixture read failed")
        }
        return .notRecognized
    }

    func loadResource(resource: FSResource, options: FSTaskOptions) async throws -> FSVolume {
        try Fixture.load()
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions) async throws {}
}

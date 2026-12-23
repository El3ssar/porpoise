// SPDX-License-Identifier: GPL-2.0-only
// Compile with the pinned provider's actual sync methods and undo journal.
// The engine sync is a stub. This test exercises no kernel or USB device.
import FSKit
import Foundation
import os

final class Medium: JournalBlockDevice {
    let journalBlockSize = 4096
    let journalDeviceSize: Int64 = 64 << 20
    let flushIsDurable = true
    var buffer = Data(count: 4096)
    var stable = Data(count: 4096)
    var fail = false
    var flushed = 0

    func journalRead(into block: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        precondition(offset == 4096 && block.count == 4096)
        buffer.copyBytes(to: block)
    }
    func journalReadRun(into block: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        try journalRead(into: block, at: offset)
    }
    func journalWrite(_ block: UnsafeRawBufferPointer, at offset: Int64) throws {
        precondition(offset == 4096 && block.count == 4096)
        buffer = Data(block)
    }
    func journalFlush() throws {
        guard !fail else { throw POSIXError(.EIO) }
        stable = buffer
        flushed += 1
    }
}

final class Volume {
    let operationLock = NSLock()
    let engineQueue = DispatchQueue(label: "test")
    let log = Logger(subsystem: "PorpoiseLab", category: "journal")
    let vol: Int? = 1
    let closeFailed = false
    let engineWritable = true
    var syncFailureReported = false
    struct Journal { var session: WriteJournalSession? }
    var journal: Journal
    init(_ session: WriteJournalSession) { journal = Journal(session: session) }
    func nk_sync(_ handle: Int) -> Int32 { 0 }
    func posix(_ code: Int32) -> Error { POSIXError(.EIO) }
}

@main
struct JournalTrial {
    static func main() async throws {
        for flag in [FSSyncFlags.wait, .dWait, .noWait] {
            try await exercise(flag)
        }
    }

    static func exercise(_ flag: FSSyncFlags) async throws {
        let device = Medium()
        let store = try WriteJournalStore(directory: URL(fileURLWithPath: "records-\(flag.rawValue)", isDirectory: true))
        let record = WriteJournalSessionRecord(
            session: UUID(), serial: "1111111100000000",
            deviceSize: device.journalDeviceSize, blockSize: device.journalBlockSize, bootSector: Data(count: 512),
            initialFlags: 0, logfileOffset: 8192, logfileLength: 4096, logfileSHA256: String(repeating: "0", count: 64), state: .active)
        let session = WriteJournalSession(store: store, record: record, device: device, epoch: 1)
        var clock = 100.0
        session.clock = { clock }

        func write(_ byte: UInt8) throws {
            try Data(repeating: byte, count: 4096).withUnsafeBytes { try session.write($0, at: 4096) }
            try session.sync()
        }

        let volume = Volume(session)
        try write(1)
        try await volume.synchronize(flags: flag)
        precondition(device.flushed == 1 && device.stable == Data(repeating: 1, count: 4096))
        clock += 0.1
        try write(2)
        try await volume.synchronize(flags: flag)
        #if ORIGINAL
        precondition(device.stable == Data(repeating: 1, count: 4096) && device.buffer == device.stable)
        #else
        precondition(device.flushed == 2 && device.stable == Data(repeating: 2, count: 4096))
        #endif
        clock += 2
        try write(3)
        let lastGood = device.stable
        device.fail = true
        do {
            try await volume.synchronize(flags: flag)
            fatalError("accepted failed flush")
        } catch { precondition(session.failed) }
        precondition(device.stable == lastGood)
        device.fail = false
        var rejected = false
        do { try await volume.synchronize(flags: flag) } catch { rejected = true }
        #if ORIGINAL
        precondition(!rejected)
        #else
        precondition(rejected)
        #endif
        precondition(device.stable == lastGood)
        print("Verified sync behavior for flag", flag.rawValue)
    }
}

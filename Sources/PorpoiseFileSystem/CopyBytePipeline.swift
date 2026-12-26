import Darwin
import Foundation

/// Probe a larger transfer size only when the previous window was fast. Keep
/// the larger request only on measurable improvement. Slow devices instead
/// get shorter requests to bound the time between pause/cancel checkpoints.
struct CopyBlockSizer {
    private(set) var size: Int
    let capacity: Int
    private var bytes = 0
    private var nanos: UInt64 = 0
    private var previousRate: Double?
    private var cooldown = 0

    init(initial: Int, maximum: Int) {
        precondition(initial > 0 && initial <= maximum)
        size = initial
        capacity = maximum
    }

    mutating func record(bytes count: Int, nanos elapsed: UInt64) {
        bytes += count
        nanos += elapsed
        guard (bytes >= 8 << 20 || nanos >= 100_000_000), nanos > 0 else { return }
        let rate = Double(bytes) / Double(nanos)
        bytes = 0
        nanos = 0
        if Double(size) / rate > 50_000_000 && size > 128 << 10 {
            size /= 2
            previousRate = nil
            cooldown = 4
        } else if let previousRate {
            if rate < previousRate * 1.05 {
                size /= 2
                cooldown = 8
            }
            self.previousRate = nil
        } else if cooldown > 0 {
            cooldown -= 1
        } else if size < capacity && Double(size) / rate < 15_000_000 {
            previousRate = rate
            size = min(capacity, size * 2)
        }
    }
}

/// At most one sequential read is in flight during a write. Only the writer
/// invokes job callbacks, advances progress and checkpoints a contiguous prefix.
enum CopyBytePipeline {
    /// Each buffer belongs to exactly one thread at a time. The writer waits
    /// for the dispatch group before consuming the next buffer or returning.
    private final class Block: @unchecked Sendable {
        let data: UnsafeMutableRawPointer
        var count = 0
        var code: Int32 = 0

        init(capacity: Int) {
            data = .allocate(byteCount: capacity, alignment: Int(getpagesize()))
        }

        deinit { data.deallocate() }

        func fill(_ fd: Int32, _ length: Int) {
            repeat {
                count = read(fd, data, length)
                if count >= 0 { return }
                code = errno
            } while code == EINTR
        }
    }

    static func transfer(
        input: Int32, output: Int32, bytes: Int64, initial: Int, maximum: Int, overlap: Bool, adaptive: Bool,
        checkpoint: () throws -> Void, beforeWrite: (Int) throws -> Void, didWrite: (Int) throws -> Void
    ) throws {
        guard bytes > 0 else { return }
        var sizing = CopyBlockSizer(initial: initial, maximum: maximum)
        let capacity = Int(min(bytes, Int64(maximum)))
        var current = Block(capacity: capacity)
        var spare = overlap ? Block(capacity: capacity) : nil
        let reader = DispatchGroup()
        defer { reader.wait() }
        var remaining = bytes
        while remaining > 0 {
            try checkpoint()
            let start = DispatchTime.now().uptimeNanoseconds
            if overlap && remaining < bytes {
                reader.wait()
                try checkpoint()
            } else {
                current.fill(input, Int(min(remaining, Int64(sizing.size))))
            }
            let count = current.count
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: current.code) ?? .EIO) }
            guard count > 0 else { throw POSIXError(.ESTALE) }
            try beforeWrite(count)
            remaining -= Int64(count)
            if let next = spare, remaining > 0 {
                let length = Int(min(remaining, Int64(sizing.size)))
                DispatchQueue.global(qos: .userInitiated).async(group: reader) { next.fill(input, length) }
            }
            var written = 0
            while written < count {
                let n = write(output, current.data + written, count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard n > 0 else { throw POSIXError(.EIO) }
                written += n
            }
            if adaptive { sizing.record(bytes: count, nanos: DispatchTime.now().uptimeNanoseconds - start) }
            try didWrite(count)
            if let next = spare {
                spare = current
                current = next
            }
        }
    }
}

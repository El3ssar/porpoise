import Darwin
import Foundation
import IOKit
import IOKit.storage

/// Scheduling hints only. These observations cannot establish identity for publication or removal.
enum CopyStorage {
    struct Route: Equatable {
        let workers: Int
        let pipeline: Bool
        let initialBlock: Int
        let maxBlock: Int
    }

    enum Medium: Equatable {
        case unknown, network
        case local(device: UInt64, solidState: Bool, apfs: Bool)
    }

    static func requiresFlush(format: String) -> Bool {
        switch format {
        case "msdos", "exfat", "volisle", "extbridge": return true
        default: return false
        }
    }

    static func requiresFlush(_ volume: statfs) -> Bool {
        withUnsafeBytes(of: volume.f_fstypename) { requiresFlush(format: String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)) }
    }

    static func needsStagedWrites(_ folder: URL) -> Bool {
        var fs = statfs()
        return statfs(folder.path, &fs) == 0 && requiresFlush(fs)
    }

    static func route(source: URL, destination: URL) -> Route {
        guard source.isFileURL, destination.isFileURL else { return plan(.unknown, .unknown) }
        let parent = destination.deletingLastPathComponent()
        var input = stat(), output = stat()
        guard lstat(source.path, &input) == 0, input.st_mode & S_IFMT != S_IFLNK,
            stat(parent.path, &output) == 0, output.st_mode & S_IFMT == S_IFDIR
        else { return plan(.unknown, .unknown) }
        let from = medium(source)
        return plan(from, input.st_dev == output.st_dev ? from : medium(parent))
    }

    static func plan(_ from: Medium, _ to: Medium) -> Route {
        if from == .network || to == .network {
            return Route(workers: 1, pipeline: false, initialBlock: 4 << 20, maxBlock: 4 << 20)
        }
        guard case .local(let source, let inputSSD, let inputAPFS) = from,
            case .local(let destination, let outputSSD, let outputAPFS) = to
        else { return Route(workers: 1, pipeline: false, initialBlock: 512 << 10, maxBlock: 2 << 20) }

        // Two partitions can share a spindle. Overlap reads and writes only for distinct devices.
        let independent = source != destination
        if !inputSSD || !outputSSD {
            return Route(workers: 1, pipeline: independent, initialBlock: 2 << 20, maxBlock: 4 << 20)
        }
        return Route(
            workers: inputAPFS && outputAPFS ? 4 : 1, pipeline: independent,
            initialBlock: 512 << 10, maxBlock: 2 << 20)
    }

    private static func medium(_ url: URL) -> Medium {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return .unknown }
        guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return .network }
        let mount = withUnsafeBytes(of: fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard mount.hasPrefix("/dev/disk") else { return .unknown }
        let apfs = withUnsafeBytes(of: fs.f_fstypename) { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, String(mount.dropFirst(5))) else { return .unknown }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        // Follow a single device chain only. A multi-store container or a bridge that
        // does not expose a medium type cannot safely be classified by filesystem name.
        while entry != 0 {
            let current = entry
            defer { IOObjectRelease(current) }
            let properties =
                IORegistryEntryCreateCFProperty(
                    current, kIOPropertyDeviceCharacteristicsKey as CFString, nil, 0)?.takeRetainedValue() as? [String: Any]
            if let type = properties?[kIOPropertyMediumTypeKey] as? String {
                var id: UInt64 = 0
                guard type == kIOPropertyMediumTypeRotationalKey || type == kIOPropertyMediumTypeSolidStateKey,
                    IORegistryEntryGetRegistryEntryID(current, &id) == KERN_SUCCESS, id != 0
                else { return .unknown }
                return .local(device: id, solidState: type == kIOPropertyMediumTypeSolidStateKey, apfs: apfs)
            }
            var parents: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(current, kIOServicePlane, &parents) == KERN_SUCCESS else { return .unknown }
            defer { IOObjectRelease(parents) }
            entry = IOIteratorNext(parents)
            let other = IOIteratorNext(parents)
            if other != 0 {
                IOObjectRelease(other)
                if entry != 0 { IOObjectRelease(entry) }
                return .unknown
            }
        }
        return .unknown
    }

    /// Compare complete waves of work. Ignore short tails, and require two slow samples
    /// before backing off so that a single busy filesystem interval cannot collapse the queue.
    struct Tuner {
        private let limit: Int
        private let minimum: Int
        private(set) var width: Int
        private var reference: Double = 0
        private var slow = 0
        private var stable = 0

        init(limit: Int, cloning: Bool = false) {
            // Metadata-only APFS clones can start at full width without reserving
            // byte buffers. Keep streaming copies on the conservative ramp.
            self.limit = min(cloning ? 12 : 4, max(1, limit))
            minimum = cloning ? min(4, self.limit) : 1
            width = cloning ? self.limit : min(2, self.limit)
        }

        mutating func record(items: Int, seconds: Double) {
            guard limit > 1, items >= width, seconds > 0, seconds.isFinite else { return }
            let rate = Double(items) / seconds
            guard rate.isFinite else { return }
            if reference == 0 {
                reference = rate
                width = min(limit, width * 2)
                return
            }
            if rate < reference * 0.8 {
                stable = 0
                slow += 1
                if slow == 2 {
                    width = max(minimum, width / 2)
                    reference = rate
                    slow = 0
                }
            } else {
                slow = 0
                reference += (rate - reference) * 0.25
                stable += 1
                if stable == 6 {
                    width = min(limit, width * 2)
                    stable = 0
                }
            }
        }
    }
}

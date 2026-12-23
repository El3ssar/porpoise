import CryptoKit
import Foundation
import Virtualization

// Only for the offline lab controller. The argument is the VM, never a disk
// or a device identifier. No host USB passthrough. Attach a new ordinary file
// framed around the exact Windows NTFS partition or the reproducible blank Linux filesystem.
@available(macOS 15, *)
@MainActor final class GuestUSB {
    private var device: VZUSBMassStorageDevice?
    private weak var originalVM: VZVirtualMachine?
    private var changing = false
    private var fixture: URL?
    enum Format: String {
        case ntfs, ext4

        var pin: String {
            switch self {
            case .ntfs: return "8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5"
            case .ext4: return "ef96dd97f9e4e2a241c5c2875d7836b0c27937fd9cf3186777c375032c4d0add"
            }
        }
    }

    static func frame(_ partition: Data, as format: Format = .ntfs) throws -> Data {
        guard partition.count == 64 << 20,
            SHA256.hash(data: partition).map({ String(format: "%02x", $0) }).joined() == format.pin
        else { throw POSIXError(.EINVAL) }
        switch format {
        case .ntfs:
            guard partition.prefix(512) == partition.suffix(512), partition[3..<11] == Data("NTFS    ".utf8),
                partition[28..<32] == Data([0, 8, 0, 0])
            else { throw POSIXError(.EINVAL) }
        case .ext4:
            guard partition[1080..<1082] == Data([0x53, 0xef]) else { throw POSIXError(.EINVAL) }
        }
        var disk = Data(count: 68 << 20)
        disk[440..<444] = Data([0x50, 0x52, 0x50, 0x53])
        disk[446..<462] = Data([0, 254, 255, 255, format == .ntfs ? 7 : 0x83, 254, 255, 255, 0, 8, 0, 0, 0, 0, 2, 0])
        disk[510..<512] = Data([85, 170])
        disk[(1 << 20)..<(65 << 20)] = partition
        return disk
    }

    static func readSeed(_ format: Format) throws -> Data? {
        let name = "seed.\(format.rawValue)"
        var named = stat()
        if lstat(name, &named) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(.EIO)
        }
        guard named.st_mode & S_IFMT == S_IFREG, named.st_uid == getuid(),
            named.st_nlink == 1, named.st_size == 64 << 20
        else { throw POSIXError(.EINVAL) }
        let fd = open(name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, actual.st_dev == named.st_dev, actual.st_ino == named.st_ino,
            actual.st_size == named.st_size, actual.st_nlink == 1, actual.st_uid == getuid()
        else { throw POSIXError(.EINVAL) }
        var data = Data(count: Int(actual.st_size))
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count == data.count else { throw POSIXError(.EIO) }
        return data
    }

    private func prepare(_ format: Format) throws -> URL {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var info = stat()
        guard getuid() == geteuid(), getuid() != 0, root.lastPathComponent == "Porpoise Virtual Lab",
            root.resolvingSymlinksInPath().path == root.path,
            lstat(root.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
            let partition = try Self.readSeed(format)
        else { throw POSIXError(.EPERM) }
        let file = root.appendingPathComponent("USB-\(UUID().uuidString).raw")
        try Self.frame(partition, as: format).write(to: file, options: .withoutOverwriting)
        return file
    }

    func handle(_ action: String, on vm: VZVirtualMachine) async throws {
        guard !changing, vm.state == .running, vm.usbControllers.count == 1,
            let controller = vm.usbControllers.first
        else { throw POSIXError(.EBUSY) }
        changing = true
        defer { changing = false }
        switch action {
        case "insert", "insert-ext4":
            guard device == nil, fixture == nil else { throw POSIXError(.EBUSY) }
            let file = try prepare(action == "insert" ? .ntfs : .ext4)
            let image = try VZDiskImageStorageDeviceAttachment(
                url: file, readOnly: false,
                cachingMode: .uncached, synchronizationMode: .full)
            let storage = VZUSBMassStorageDevice(configuration: VZUSBMassStorageDeviceConfiguration(attachment: image))
            try await controller.attach(device: storage)
            device = storage
            originalVM = vm
            fixture = file
        case "unplug" where device?.usbController === controller:
            guard let device else { throw POSIXError(.EINVAL) }
            try await controller.detach(device: device)
        case "reconnect" where originalVM === vm && device?.usbController == nil:
            guard let device else { throw POSIXError(.EINVAL) }
            try await controller.attach(device: device)
        case "retire" where originalVM === vm:
            // After a separate unplug, retain the detached file for native
            // verification. A new insert must start from a pinned seed.
            guard let device, device.usbController == nil, fixture != nil else {
                throw POSIXError(.EBUSY)
            }
            self.device = nil
            originalVM = nil
            fixture = nil
        default:
            throw POSIXError(.EINVAL)
        }
    }
}

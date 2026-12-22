import CryptoKit
import Foundation
import Virtualization

// Only for the offline lab controller. The argument is the VM, never a disk
// or a device identifier. No host USB passthrough. Attach a new ordinary file
// framed around the exact blank partition produced in the Windows guest.
@available(macOS 15, *)
@MainActor final class GuestUSB {
    private var device: VZUSBMassStorageDevice?
    private weak var originalVM: VZVirtualMachine?
    private var changing = false
    private var fixture: URL?
    private let pin = "8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5"

    static func frame(_ partition: Data) throws -> Data {
        guard partition.count == 64 << 20, partition.prefix(512) == partition.suffix(512),
            partition[3..<11] == Data("NTFS    ".utf8),
            partition[28..<32] == Data([0, 8, 0, 0])
        else { throw POSIXError(.EINVAL) }
        var disk = Data(count: 68 << 20)
        disk[440..<444] = Data([0x50, 0x52, 0x50, 0x53])
        disk[446..<462] = Data([0, 254, 255, 255, 7, 254, 255, 255, 0, 8, 0, 0, 0, 0, 2, 0])
        disk[510..<512] = Data([85, 170])
        disk[(1 << 20)..<(65 << 20)] = partition
        return disk
    }

    private func prepare() throws -> URL {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let input = root.appendingPathComponent("seed.ntfs")
        var info = stat()
        guard getuid() == geteuid(), getuid() != 0, root.lastPathComponent == "Porpoise Virtual Lab",
            root.resolvingSymlinksInPath().path == root.path,
            lstat(root.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
            lstat(input.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_nlink == 1, info.st_size == 64 << 20
        else { throw POSIXError(.EPERM) }
        let partition = try Data(contentsOf: input)
        guard SHA256.hash(data: partition).map({ String(format: "%02x", $0) }).joined() == pin
        else { throw POSIXError(.EINVAL) }
        let file = root.appendingPathComponent("USB-\(UUID().uuidString).raw")
        try Self.frame(partition).write(to: file, options: .withoutOverwriting)
        return file
    }

    func handle(_ action: String, on vm: VZVirtualMachine) async throws {
        guard !changing, vm.state == .running, vm.usbControllers.count == 1,
            let controller = vm.usbControllers.first
        else { throw POSIXError(.EBUSY) }
        changing = true
        defer { changing = false }
        switch action {
        case "insert" where device == nil && fixture == nil:
            let file = try prepare()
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
        default:
            throw POSIXError(.EINVAL)
        }
    }
}

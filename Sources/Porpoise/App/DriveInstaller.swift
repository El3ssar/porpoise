import AppKit
import CryptoKit

/// Standalone Sparkle installations can update the app, but their installer
/// helper may not be root-owned. Hand the bundled upgrade to macOS Installer.
@MainActor
final class DriveInstaller {
    nonisolated static var package: URL? { Bundle.main.url(forResource: "Porpoise", withExtension: "pkg") }
    private static let shared = DriveInstaller()
    private var isOffering = false

    static func offer() {
        guard let package else { return }
        shared.start(
            package: package, publicKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            confirm: confirm,
            open: { copy in
                let installer = URL(fileURLWithPath: "/System/Library/CoreServices/Installer.app")
                _ = try await NSWorkspace.shared.open([copy], withApplicationAt: installer, configuration: .init())
                NSApp.terminate(nil)
            },
            failed: { NSApp.presentError($0) })
    }

    private static func confirm() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Finish installing NTFS and ext4 support"
        alert.informativeText = """
            Eject and disconnect external drives, then save your work. Porpoise will quit and open the included installer. Approve the installation, then follow Porpoise Drive Setup.

            Supported USB drives will mount read/write even with Porpoise closed. Keep backups. Both drivers can lose recent saves after a sync error.
            """
        alert.addButton(withTitle: "Open Installer")
        alert.addButton(withTitle: "Later")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The startup offer and the menu share one reservation, including the alert's nested run loop.
    @discardableResult
    func start(
        package: URL, publicKey: String?, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        confirm: () -> Bool, open: @escaping @MainActor (URL) async throws -> Void, failed: @escaping @MainActor (Error) -> Void
    ) -> Task<Void, Never>? {
        guard !isOffering else { return nil }
        isOffering = true
        guard confirm() else {
            isOffering = false
            return nil
        }
        return Task {
            defer { isOffering = false }
            do {
                let copy = try await Task.detached(priority: .userInitiated) {
                    try Self.stage(package, publicKey: publicKey, in: temporaryDirectory)
                }.value
                do {
                    try Task.checkCancellation()
                    try await open(copy.url)
                    // Installer still needs the file after Porpoise quits. Leave successful handoffs in system temp.
                } catch {
                    await Task.detached { copy.discard() }.value
                    throw error
                }
            } catch { failed(error) }
        }
    }

    // Installer replaces this app. Stage exactly the bytes verified here, never a second read of the source.
    private nonisolated static func stage(_ package: URL, publicKey: String?, in temporaryDirectory: URL) throws -> StagedPackage {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let data = try Data(contentsOf: package)
        guard let publicKey, let key = Data(base64Encoded: publicKey),
            let signature = Data(
                base64Encoded: try String(contentsOf: package.appendingPathExtension("sig"), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)),
            try Curve25519.Signing.PublicKey(rawRepresentation: key).isValidSignature(signature, for: data)
        else { throw CocoaError(.fileReadCorruptFile) }
        let folder = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let url = folder.appendingPathComponent("Porpoise.pkg")
        let output = openat(fd, url.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            StagedPackage.removeEmpty(folder, directory)
            throw error
        }
        let writer = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        let copy = StagedPackage(url: url, directory: directory, file: writer)
        do {
            try writer.write(contentsOf: data)
            try writer.synchronize()
            return copy
        } catch {
            copy.discard()
            throw error
        }
    }

    // An unsuccessful launch may return after the package or its parent has been replaced.
    private struct StagedPackage: Sendable {
        let url: URL
        let directory: FileHandle
        let file: FileHandle

        func discard() {
            var current = stat(), identity = stat()
            let fd = directory.fileDescriptor
            if fstat(file.fileDescriptor, &identity) == 0, fstatat(fd, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                current.st_dev == identity.st_dev, current.st_ino == identity.st_ino
            {
                _ = unlinkat(fd, url.lastPathComponent, 0)
            }
            Self.removeEmpty(url.deletingLastPathComponent(), directory)
        }

        static func removeEmpty(_ folder: URL, _ directory: FileHandle) {
            var held = stat(), current = stat()
            guard fstat(directory.fileDescriptor, &held) == 0, lstat(folder.path, &current) == 0,
                held.st_dev == current.st_dev, held.st_ino == current.st_ino
            else { return }
            _ = rmdir(folder.path)
        }
    }
}

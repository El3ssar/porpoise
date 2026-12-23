import AppKit
import CryptoKit
import PorpoiseCore
import PorpoiseServices

struct SharingIdentity: Equatable, Sendable {
    let id: String
    let version: String
    let checksum: CloudChecksum
}

protocol SharingIdentityProvider: RemoteProvider, Sendable {
    func sharingIdentity(_ url: URL) async throws -> SharingIdentity?
}

private struct SharingSource: @unchecked Sendable {
    let url: URL
    let provider: RemoteProvider
    let generation: UUID

    init?(_ url: URL) {
        guard let binding = RemoteFS.sharingBinding(for: url) else { return nil }
        self.url = url
        provider = binding.provider
        generation = binding.generation
    }

    var current: Bool {
        guard let binding = RemoteFS.sharingBinding(for: url) else { return false }
        return binding.provider === provider && binding.generation == generation
    }

    // Only the Sendable adapters below cross the actor boundary for I/O.
    func identity() async throws -> SharingIdentity? {
        guard current else { return nil }
        if let source = provider as? SharingIdentityProvider { return try await source.sharingIdentity(url) }
        if let drive = provider as? DriveProvider {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            let keys = (parts.queryItems ?? []).filter { $0.name == "resourceKey" }
            guard keys.count <= 1, keys.allSatisfy({ DriveLink.isValidID($0.value ?? "") }),
                let location = DriveLocation(url: url), location.accountID == drive.accountID,
                let client = drive.client, !client.isOffline, client.accountID == location.accountID,
                case let .folder(id, driveID) = location.collection
            else { return nil }
            let (file, hash) = try await client.sharingMetadata(id, resourceKey: location.resourceKey)
            guard file.driveId == driveID, let version = file.version ?? file.headRevisionId else { return nil }
            return SharingIdentity(id: file.id, version: version, checksum: .sha256(hash))
        }
        if let dropbox = provider as? DropboxProvider {
            let location = try dropbox.location(url)
            let client = try dropbox.scoped(url)
            guard !client.isOffline, !location.itemID.isEmpty, location.namespaceID == nil || location.namespaceID == client.namespaceID else {
                return nil
            }
            let file = try await client.metadata(location.itemID)
            guard file.id == location.itemID, file.tag == "file", file.isDownloadable != false,
                let rev = file.rev, let hash = file.contentHash
            else { return nil }
            return SharingIdentity(id: file.id, version: rev, checksum: .dropbox(hash))
        }
        if let drive = provider as? OneDriveProvider {
            let location = try drive.location(url)
            let client = try drive.scoped(url)
            guard !client.isOffline, !location.itemID.isEmpty else { return nil }
            let file = try await client.metadata(location.itemID)
            guard file.id == location.itemID, file.driveID == client.driveID, file.canDownload,
                let rev = file.revision, let hash = file.quickXorHash
            else { return nil }
            return SharingIdentity(id: file.id, version: rev, checksum: .quickXor(hash))
        }
        if let box = provider as? BoxProvider {
            let location = try box.location(url)
            guard !box.client.isOffline, !location.itemID.isEmpty, location.kind == nil || location.kind == .file else { return nil }
            let file = try await box.client.metadata(location.itemID, kind: .file)
            guard file.id == location.itemID, file.canDownload, let rev = file.revision, let hash = file.sha1 else { return nil }
            return SharingIdentity(id: file.id, version: rev, checksum: .sha1(hash))
        }
        return nil
    }

    static func identities(_ sources: [SharingSource]) async -> [SharingIdentity]? {
        var result = [SharingIdentity]()
        for source in sources {
            guard !Task.isCancelled, let identity = try? await source.identity(),
                !identity.id.isEmpty, !identity.version.isEmpty
            else { return nil }
            result.append(identity)
        }
        return result
    }

    // Bind each successful checksum to the descriptor that supplied its bytes.
    // Recheck the path after all other files and remote revisions are verified.
    struct StagedFile: Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init(_ url: URL, _ info: stat) {
            self.url = url
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }

        var current: Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                && device == info.st_dev && inode == info.st_ino && size == info.st_size
                && seconds == info.st_ctimespec.tv_sec && nanoseconds == info.st_ctimespec.tv_nsec
        }
    }

    static func verify(_ staged: [URL], originals: [URL], identities: [SharingIdentity]) async -> [StagedFile]? {
        guard staged.count == originals.count else { return nil }
        var remote = identities.makeIterator()
        var verified = [StagedFile]()
        for (url, copy) in zip(originals, staged) {
            if url.isFileURL {
                guard url == copy else { return nil }
            } else {
                guard let identity = remote.next(), let file = try? verifiedFile(copy, identity.checksum) else { return nil }
                verified.append(file)
            }
        }
        return remote.next() == nil ? verified : nil
    }

    private static func verifiedFile(_ url: URL, _ checksum: CloudChecksum) throws -> StagedFile? {
        guard url.isFileURL else { return nil }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else { return nil }
        let file = StagedFile(url, before)
        var sha = SHA256(), box = Insecure.SHA1(), xor = QuickXorHash()
        // Bound reads to the captured length. Dropbox hashes exact 4 MiB blocks,
        // even if the descriptor returns several shorter reads for one block.
        var remaining = file.size
        while remaining > 0 {
            try Task.checkCancellation()
            let length = Int(min(4 << 20, remaining))
            guard var block = try handle.read(upToCount: length), !block.isEmpty else { return nil }
            while block.count < length {
                try Task.checkCancellation()
                guard let part = try handle.read(upToCount: length - block.count), !part.isEmpty else { return nil }
                block.append(part)
            }
            remaining -= off_t(block.count)
            switch checksum {
            case .sha256: sha.update(data: block)
            case .dropbox: sha.update(data: Data(SHA256.hash(data: block)))
            case .sha1: box.update(data: block)
            case .quickXor: xor.update(block)
            default: return nil
            }
        }
        guard file.current else { return nil }
        let matches: Bool
        switch checksum {
        case .sha256(let digest), .dropbox(let digest): matches = sha.finalize().map { String(format: "%02x", $0) }.joined() == digest
        case .sha1(let digest): matches = box.finalize().map { String(format: "%02x", $0) }.joined() == digest.lowercased()
        case .quickXor(let digest): matches = xor.finalize() == digest
        default: return nil
        }
        return matches ? file : nil
    }
}

/// One owner for temporary downloads and native sharing delegates, across browser and Shelf entry points.
@MainActor final class SharingCoordinator {
    static let shared = SharingCoordinator()
    enum Mode { case picker, airDrop }
    typealias Preparation = @MainActor ([URL], AnyObject?) async throws -> PreparedSharingItems
    typealias Cleanup = (PreparedSharingItems, TimeInterval) -> Void
    private let cleanup: Cleanup
    private let confirm: @MainActor ([URL], Mode) async -> Bool
    private let validatesSources: Bool
    private let generation: (URL) -> UInt64?
    private let prepare: Preparation
    private let presenter: ((SharingSession) -> Void)?
    private let successfulShareRetention: TimeInterval
    private(set) var sessions: [UUID: SharingSession] = [:]

    init(
        prepare: Preparation? = nil, presenter: ((SharingSession) -> Void)? = nil,
        successfulShareRetention: TimeInterval = SharingSession.successfulShareRetentionInterval,
        confirm: (@MainActor ([URL], Mode) async -> Bool)? = nil,
        generation: ((URL) -> UInt64?)? = nil,
        cleanup: @escaping Cleanup = { $0.cleanup(after: $1) }
    ) {
        validatesSources = generation == nil && (presenter == nil || confirm != nil)
        self.cleanup = cleanup
        self.generation =
            generation ?? { url in
                if presenter != nil && confirm == nil && !url.isFileURL { return 0 }
                return Self.readGeneration(url)
            }
        self.confirm =
            confirm ?? { urls, mode in
                if presenter != nil { return true }
                let alert = NSAlert()
                alert.messageText = mode == .airDrop ? "Prepare these items for AirDrop?" : "Prepare these items to share?"
                alert.informativeText = urls.map(Self.displayName).joined(separator: "\n")
                alert.addButton(withTitle: "Continue")
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            }
        self.prepare = prepare ?? { try await FileOperationsController.shared.prepareForSharing($0, window: $1) }
        self.presenter = presenter
        self.successfulShareRetention = successfulShareRetention
    }

    nonisolated static func displayName(_ url: URL) -> String {
        if url.isFileURL { return url.path }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return "Remote item" }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? "Remote item"
    }

    nonisolated static func readGeneration(_ url: URL) -> UInt64? {
        guard let epoch = FileOperationsController.shareReadGeneration(url) else { return nil }
        guard url.isFileURL else {
            guard let provider = RemoteFS.sharingBinding(for: url)?.provider else { return nil }
            return UInt64(UInt(bitPattern: ObjectIdentifier(provider)))
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return nil }
        var identity = Hasher()
        identity.combine(epoch)
        identity.combine(info.st_dev)
        identity.combine(info.st_ino)
        identity.combine(info.st_size)
        identity.combine(info.st_mtimespec.tv_sec)
        identity.combine(info.st_mtimespec.tv_nsec)
        identity.combine(info.st_ctimespec.tv_sec)
        identity.combine(info.st_ctimespec.tv_nsec)
        return UInt64(bitPattern: Int64(identity.finalize()))
    }

    /// Snapshot the URLs and anchor before any asynchronous download or selection/navigation change.
    @discardableResult func share(_ urls: [URL], mode: Mode, from view: NSView, rect: NSRect? = nil) -> SharingSession? {
        let session = SharingSession(mode: mode, anchor: view, rect: rect ?? view.bounds, successfulShareRetention: successfulShareRetention)
        guard SharingPreparation.supports(urls) else {
            session.report("These items cannot be shared. Choose files or folders from a supported location.")
            return nil
        }
        let remote = validatesSources ? urls.filter { !$0.isFileURL } : []
        let bindings = remote.compactMap(SharingSource.init)
        guard bindings.count == remote.count else {
            session.report("A remote location is unavailable. Reconnect or save a local copy before sharing.")
            return nil
        }
        let original = urls.map(generation)
        guard !original.contains(nil) else {
            session.report("An item is unavailable or is a symbolic link. Select the original item and try again.")
            return nil
        }
        session.cleanup = cleanup
        session.onFinish = { [weak self, weak session] in
            guard let session else { return }
            self?.sessions.removeValue(forKey: session.id)
        }
        sessions[session.id] = session
        session.task = Task { [weak self, weak session] in
            guard let self, let session else { return }
            do {
                @MainActor func current() -> Bool {
                    !session.finished && !Task.isCancelled && urls.map(self.generation) == original
                        && bindings.allSatisfy { $0.current }
                }
                @MainActor func refuse(_ message: String = "An item changed or became unavailable. Review your selection and try sharing again.") {
                    if !session.finished && !Task.isCancelled { session.report(message) }
                    session.finish()
                }
                guard let identities = await SharingSource.identities(bindings), current() else {
                    refuse("Porpoise couldn’t verify every item for sharing. Try again or save a local copy first.")
                    return
                }
                guard await confirm(urls, mode) else { session.finish(); return }
                guard current(), await SharingSource.identities(bindings) == identities, current()
                else { refuse(); return }
                let prepared = try await prepare(urls, view.window)
                guard current() else { cleanup(prepared, 0); refuse(); return }
                session.prepared = prepared
                if validatesSources {
                    guard let files = await SharingSource.verify(prepared.urls, originals: urls, identities: identities),
                        await SharingSource.identities(bindings) == identities,
                        files.allSatisfy({ $0.current })
                    else { refuse(); return }
                }
                // Validate the entire selection after the last suspension.
                guard current() else { refuse(); return }
                if let presenter { presenter(session) } else { session.present() }
            } catch {
                if !session.finished, !Task.isCancelled, !(error is CancellationError) {
                    session.report("Porpoise couldn’t prepare the selected items. Check access and try again.")
                }
                session.finish()
            }
        }
        return session
    }

    func cancelAll() {
        for session in Array(sessions.values) { session.finish() }
    }

}

@MainActor final class SharingSession: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    /// A successful native callback can precede sharingd finishing its file reads. Keep remote staging available.
    nonisolated static let successfulShareRetentionInterval = SharingPreparation.successfulShareRetentionInterval
    let id = UUID()
    let mode: SharingCoordinator.Mode
    weak var anchor: NSView?
    let rect: NSRect
    var task: Task<Void, Never>?
    var cleanup: SharingCoordinator.Cleanup = { $0.cleanup(after: $1) }
    var prepared: PreparedSharingItems?
    var onFinish: (() -> Void)?
    private(set) var finished = false
    private var picker: NSSharingServicePicker?
    private var service: NSSharingService?
    private let successfulShareRetention: TimeInterval

    init(mode: SharingCoordinator.Mode, anchor: NSView, rect: NSRect, successfulShareRetention: TimeInterval) {
        self.mode = mode; self.anchor = anchor; self.rect = rect; self.successfulShareRetention = successfulShareRetention
    }

    func present() {
        guard !finished, let prepared, let anchor, anchor.window?.isVisible == true else { finish(); return }
        switch mode {
        case .picker:
            let picker = NSSharingServicePicker(items: prepared.urls)
            self.picker = picker; picker.delegate = self
            // The anchor's size may have changed while downloading; keep the popover inside its current bounds.
            let clipped = rect.intersection(anchor.bounds)
            picker.show(relativeTo: clipped.isNull ? anchor.bounds : clipped, of: anchor, preferredEdge: .maxY)
        case .airDrop:
            guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: prepared.urls) else {
                report("AirDrop is not available for these items on this Mac."); finish(); return
            }
            self.service = service; service.delegate = self
            service.perform(withItems: prepared.urls)
        }
    }

    func report(_ message: String) {
        if let controller = anchor?.window?.windowController as? MainWindowController {
            controller.reportError(message)
        } else {
            StatusCenter.error(message)
        }
    }

    func finish(successfullyShared: Bool = false) {
        guard !finished else { return }
        finished = true
        task?.cancel(); task = nil
        if let prepared { cleanup(prepared, successfullyShared ? successfulShareRetention : 0) }
        prepared = nil
        picker?.delegate = nil; picker = nil
        service?.delegate = nil; service = nil
        let finish = onFinish; onFinish = nil; finish?()
    }

    func sharingService(
        _ sharingService: NSSharingService, sourceWindowForShareItems items: [Any],
        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>
    ) -> NSWindow? { anchor?.window }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, delegateFor sharingService: NSSharingService)
        -> (any NSSharingServiceDelegate)?
    {
        service = sharingService
        return self
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        // Choosing a service only starts its UI. Keep the copies until its terminal delegate callback.
        if service == nil { finish() }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish(successfullyShared: true) }
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        let error = error as NSError
        if error.code != NSUserCancelledError && !(error.domain == NSCocoaErrorDomain && error.code == CocoaError.userCancelled.rawValue) {
            report("The sharing service couldn’t send the selected items. Try again.")
        }
        finish()
    }
}

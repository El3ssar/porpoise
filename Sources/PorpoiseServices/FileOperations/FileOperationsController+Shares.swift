import CryptoKit
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// An export is identified at its mount root, even when the user opened a deep link.
struct ShareBinding: Codable, Equatable, Sendable {
    let root: URL
    let identity: String
    // Normalizing an arbitrary file URL may follow links or erase traversal
    // components. Fold only the system's two spellings for the var directory.
    static func key(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    var rootKey: String { Self.key(root.path) }

    func covers(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = Self.key(url.path)
        return path == rootKey || path.hasPrefix(rootKey + "/")
    }

    func contains(_ url: URL) -> Bool {
        guard covers(url) else { return false }
        var parent = root
        let suffix = Self.key(url.path).dropFirst(rootKey.count).split(separator: "/")
        for part in suffix {
            guard part != "..", part != ".", !part.contains("\0") else { return false }
            parent.appendPathComponent(String(part), isDirectory: true)
            var info = stat()
            if lstat(parent.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { return false }
            } else if errno != ENOENT {
                return false
            }
        }
        return true
    }

    static func mountedIdentity(_ url: URL) -> String? {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        let mount = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard key(mount) == key(url.path) else { return nil }
        // A filesystem number can be recycled. Bind the mount source too,
        // without putting a server address or login into the transfer journal.
        let origin = withUnsafeBytes(of: info.f_mntfromname) { Data($0.prefix { $0 != 0 }) }
        guard !origin.isEmpty else { return nil }
        let digest = Data(SHA256.hash(data: origin)).base64EncodedString()
        return "\(info.f_fsid.val.0):\(info.f_fsid.val.1):\(digest)"
    }
}

private final class ShareRegistration: @unchecked Sendable {
    let binding: ShareBinding
    weak var owner: FileOperationsController?
    var generation: UInt64 = 0
    var lost = false
    init(_ binding: ShareBinding, owner: FileOperationsController) {
        self.binding = binding
        self.owner = owner
    }
}

extension FileOperationsController {
    private static let shareLock = NSLock()
    nonisolated(unsafe) private static var registrations: [String: ShareRegistration] = [:]
    nonisolated(unsafe) private static var sequence: UInt64 = 0

    @discardableResult public func rememberShare(_ remote: URL, at destination: URL, volumeRoot: URL? = nil) -> Bool {
        let root = volumeRoot ?? destination
        guard root.isFileURL, !remote.isFileURL, let identity = mountIdentity(root) else { return false }
        let binding = ShareBinding(root: root, identity: identity)
        guard binding.contains(destination) else { return false }
        register(binding)
        return true
    }

    private func register(_ binding: ShareBinding) {
        Self.shareLock.withLock {
            let item = ShareRegistration(binding, owner: self)
            Self.sequence &+= 1
            item.generation = Self.sequence
            Self.registrations[binding.rootKey] = item
        }
    }

    private static func registration(_ url: URL) -> ShareRegistration? {
        guard url.isFileURL else { return nil }
        return shareLock.withLock {
            guard !registrations.isEmpty else { return nil }
            var path = ShareBinding.key(url.path)[...]
            while !path.isEmpty {
                if let item = registrations[String(path)] { return item }
                guard let separator = path.lastIndex(of: "/") else { break }
                path = path[..<separator]
            }
            return nil
        }
    }

    public static func shareReadGeneration(_ url: URL) -> UInt64? {
        guard let item = registration(url) else { return 0 }
        let binding = item.binding
        let identity = item.owner?.mountIdentity ?? ShareBinding.mountedIdentity
        let lost = identity(binding.root) != binding.identity || !binding.contains(url)
        return shareLock.withLock {
            guard registrations[binding.rootKey] === item else { return nil }
            if item.lost != lost {
                sequence &+= 1
                item.generation = sequence
                item.lost = lost
            }
            return lost ? nil : item.generation
        }
    }

    public static func allowsShareRead(_ url: URL, kind: String? = nil) -> Bool {
        guard shareReadGeneration(url) != nil else { return false }
        if let kind { registration(url)?.owner?.observeShareRead?(kind, url) }
        return true
    }

    func shareBindings(_ urls: [URL]) -> [ShareBinding] {
        var bindings: [ShareBinding] = []
        for url in urls {
            if let binding = Self.registration(url)?.binding, !bindings.contains(binding) { bindings.append(binding) }
        }
        return bindings
    }

    func sharesAvailable(_ bindings: [ShareBinding], _ urls: [URL]) -> Bool {
        bindings.allSatisfy { binding in
            mountIdentity(binding.root) == binding.identity && urls.filter(binding.covers).allSatisfy(binding.contains)
        }
    }

    func transferGuard(_ sources: [URL], _ destination: URL?, preserving original: [ShareBinding]? = nil) -> ((String, URL, URL) throws -> Void)? {
        let locations = sources + [destination].compactMap { $0 }
        let bindings = original ?? shareBindings(locations)
        guard !bindings.isEmpty else { return nil }
        return { [weak self] stage, source, target in
            self?.beforeShareCheck?(stage)
            guard let self, self.sharesAvailable(bindings, [source, target]) else {
                throw FileOperationError.failed("The network share is unavailable or its path has changed.")
            }
            if ["transfer", "publication", "removal"].contains(stage) { self.observeShareEffect?(stage, source, target) }
        }
    }

    func shareJournal(_ kind: FileOperationKind, sources: [URL], destination: URL?) -> JobJournal {
        var result = JobJournal(id: UUID(), kind: kind, sources: sources, destination: destination)
        result.shares = shareBindings(sources + [destination].compactMap { $0 })
        return result
    }

    func validateShares(_ journal: JobJournal) -> Bool {
        guard let bindings = journal.shares, !bindings.isEmpty else { return true }
        let urls = journal.items.flatMap { [$0.source, $0.target, $0.staging].compactMap { $0 } } + [journal.destination].compactMap { $0 }
        guard sharesAvailable(bindings, urls) else { return false }
        for binding in bindings { register(binding) }
        return true
    }

    func shareRecoveryPlan(_ journal: JobJournal, holdings: [String: [URL]]? = [:]) -> RecoveryPlan? {
        guard let kind = journal.operation else { return nil }
        guard validateShares(journal) else {
            var plan = RecoveryPlan(id: journal.id, kind: kind, destination: journal.destination)
            plan.journal = journal
            plan.fromStore = true
            plan.isDeferred = true
            plan.notes = ["Reconnect the original network share and check its folders before resuming."]
            return plan
        }
        guard var plan = Self.plan(journal, volumeUUID: transferStages.volumeUUID, holdings: holdings, fromStore: true) else { return nil }
        if let bindings = journal.shares {
            let paths = journal.items.flatMap { [$0.source, $0.target, $0.staging].compactMap { $0 } } + [journal.destination].compactMap { $0 }
            plan.checkShares = { [weak self] in self?.sharesAvailable(bindings, paths) == true }
        }
        return plan
    }
}

import Foundation
import PorpoiseCore

/// Browser/open capabilities, independent of the remote API and its URL syntax.
public protocol CloudFileProvider: RemoteProvider, Sendable {
    var descriptor: CloudProviderDescriptor { get }
    func cachedListing(_ folder: URL) -> [FileItem]?
    /// Browsing may return a previously cached listing while offline.
    @discardableResult func refresh(_ folder: URL) async throws -> [FileItem]
    /// Streaming callers paint the cache separately and need the actual refresh outcome.
    func refresh(_ folder: URL, onPage: @escaping @Sendable ([FileItem], Bool) async -> Void) async throws -> [FileItem]
    func prefetch(_ folders: [URL]) async
    func displayName(for url: URL) -> String?
    /// Stable item identity when navigation URLs differ only by service-specific context (never lists or fetches).
    func sameItem(_ lhs: URL, _ rhs: URL) -> Bool
    func preview(_ remote: URL, thumbnail: Bool) async throws -> URL
    func progressivePreview(_ remote: URL, context: CloudTransferContext, onPreview: @escaping @MainActor (URL) async throws -> Void) async throws
        -> URL
    func playback(_ url: URL) async throws -> CloudPlayback
    func transferItem(_ url: URL) throws -> FileItem
}
extension CloudFileProvider {
    public func sameItem(_ lhs: URL, _ rhs: URL) -> Bool { lhs == rhs }
    public func refresh(_ folder: URL) async throws -> [FileItem] { try await refresh(folder, onPage: { _, _ in }) }
    public func preview(_ remote: URL) async throws -> URL { try await preview(remote, thumbnail: false) }
    public func progressivePreview(_ remote: URL, context: CloudTransferContext, onPreview: @escaping @MainActor (URL) async throws -> Void)
        async throws -> URL
    {
        let local = try await preview(remote); try await onPreview(local); return local
    }
}
extension DriveProvider: CloudFileProvider {
    public var descriptor: CloudProviderDescriptor { CloudProvider.googleDrive.descriptor }
    public func sameItem(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let a = DriveLocation(url: lhs), let b = DriveLocation(url: rhs), a.accountID == accountID, b.accountID == accountID else {
            return false
        }
        if case .folder(let first, _) = a.collection, case .folder(let second, _) = b.collection { return first == second }
        return a.collection == b.collection
    }
    public func progressivePreview(_ remote: URL, context: CloudTransferContext, onPreview: @escaping @MainActor (URL) async throws -> Void)
        async throws -> URL
    {
        guard let client, let location = DriveLocation(url: remote), case .folder(let id, _) = location.collection else {
            throw DriveError.invalidLocation
        }
        let file = try await client.file(id, resourceKey: location.resourceKey)
        return try await client.progressivePreview(file, context: context, show: onPreview)
    }
    public func transferItem(_ url: URL) throws -> FileItem {
        guard let client, let location = DriveLocation(url: url), case .folder(let id, _) = location.collection else {
            throw DriveError.invalidLocation
        }
        if let small = smallTransferItem(url) { return small }
        return try Self.wait {
            try await client.file(id).fileItem(accountID: self.accountID, parent: DriveLocation(url: url.deletingLastPathComponent()))
        }
    }
}

/// Blocking compatibility is used only by DirectoryModel/FileOperations worker queues.
public enum CloudAwait {
    /// The current thread is one of Swift concurrency's cooperative pool.
    static var onCooperativeThread: Bool { String(cString: __dispatch_queue_get_label(nil)).hasSuffix(".cooperative") }
    private final class Box<T>: @unchecked Sendable { var result: Result<T, Error>? }
    /// Never on a thread of the cooperative pool: the work may need a pool thread (a token refresh), and with the few
    /// the pool has blocked so (CI's 3-core runner), nothing runs again.
    public static func run<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        assert(!onCooperativeThread, "A blocking provider call on a cooperative thread: call it from a thread of its own (tests: offThePool).")
        let semaphore = DispatchSemaphore(value: 0); let box = Box<T>()
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }; semaphore.signal()
        }
        semaphore.wait(); return try box.result!.get()
    }
}

/// Opened copies stay within the account's private data and participate in its disconnect checks and wipe.
protocol CloudOpenCopyOwning {
    var openCopyDirectory: URL? { get }
}
extension DriveProvider: CloudOpenCopyOwning {
    var openCopyDirectory: URL? { client?.metadataCache.directory.appendingPathComponent("Opened Copies") }
}
extension BoxProvider: CloudOpenCopyOwning {
    var openCopyDirectory: URL? { client.metadataCache.directory.appendingPathComponent("Opened Copies") }
}
extension DropboxProvider: CloudOpenCopyOwning {
    var openCopyDirectory: URL? { client.metadataCache.directory.appendingPathComponent("Opened Copies") }
}
extension OneDriveProvider: CloudOpenCopyOwning {
    var openCopyDirectory: URL? { client.metadataCache.directory.appendingPathComponent("Opened Copies") }
}

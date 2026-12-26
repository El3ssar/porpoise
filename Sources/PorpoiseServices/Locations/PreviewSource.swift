import Foundation
import PorpoiseCore

/// Where a preview of an item that isn't on this Mac comes from: the cloud service's own thumbnail or preview, or a
/// temporary copy downloaded from a server. Drawing and caching stay with the app's `Thumbnails`.
public enum PreviewSource {
    /// A local file to make a preview from, and the folder to remove once it's made (a downloaded copy's).
    public struct LocalFile: Sendable {
        public let file: URL
        public let cleanup: URL?

        fileprivate func discard() {
            guard let cleanup else { return }
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: cleanup) }
        }
    }

    /// One panel's current file. A local file is ready immediately, cloud providers can publish
    /// several renditions, and only the server and archive copies belong to this session.
    @MainActor package final class Session {
        private var task: Task<Void, Never>?
        private var copy: LocalFile?
        private var generation = UUID()

        package init() {}

        /// Call after detaching the previous viewer. A provider may finish even after cancellation.
        package func cancel() {
            generation = UUID()
            task?.cancel()
            task = nil
            copy?.discard()
            copy = nil
        }

        deinit {
            task?.cancel()
            copy?.discard()
        }

        package func load(_ url: URL, deliver: @escaping @MainActor (Result<URL, Error>) -> Void) {
            cancel()
            if url.isFileURL { deliver(.success(url)); return }
            let request = generation
            task = Task { @MainActor [weak self] in
                defer { if self?.generation == request { self?.task = nil } }
                do {
                    try Task.checkCancellation()
                    if PreviewSource.isProgressive(url) {
                        try await PreviewSource.progressive(url, context: .init()) { [weak self] local in
                            guard !Task.isCancelled, self?.generation == request, self?.task != nil else { throw CancellationError() }
                            deliver(.success(local))
                        }
                        return
                    }
                    let local: LocalFile
                    if url.scheme == "archive" {
                        let extracted = try await ArchiveBrowser.materialize(url, context: .init())
                        local = LocalFile(file: extracted.file, cleanup: extracted.folder)
                    } else {
                        local = try await PreviewSource.localFile(for: url, thumbnail: false)
                    }
                    guard !Task.isCancelled, let self, self.generation == request else { local.discard(); return }
                    self.copy = local
                    deliver(.success(local.file))
                } catch {
                    guard !Task.isCancelled, self?.generation == request else { return }
                    deliver(.failure(error))
                }
            }
        }
    }

    /// Fetches what `url`'s preview is made from. Cloud services give their thumbnail (`thumbnail`) or preview;
    /// a server's file is copied to a temporary folder, one at a time per provider (a folder of photos must not open
    /// dozens of connections). Other providers don't wait for that connection. A copy still waiting its turn when
    /// the task is cancelled is never fetched.
    public static func localFile(for url: URL, thumbnail: Bool) async throws -> LocalFile {
        guard let provider = RemoteFS.provider(for: url) else { throw CocoaError(.fileNoSuchFile) }
        if let cloud = provider as? CloudFileProvider { return LocalFile(file: try await cloud.preview(url, thumbnail: thumbnail), cleanup: nil) }
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(for: provider) {
                    guard !cancelled.isSet else { return continuation.resume(throwing: CancellationError()) }
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-preview-\(UUID().uuidString)")
                    do {
                        continuation.resume(returning: LocalFile(file: try provider.download(url, into: dir), cleanup: dir))
                    } catch {
                        try? FileManager.default.removeItem(at: dir)
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// After a failed preview, when to ask again: a cloud service may answer a moment later; a server's copy that
    /// failed isn't fetched again.
    public static func retryDelay(for url: URL) -> TimeInterval? { LocationKind.of(url).isCloud ? 5 : nil }

    /// Whether `url`'s large preview arrives in steps (a cloud file: first a quick one, then the full file).
    public static func isProgressive(_ url: URL) -> Bool { RemoteFS.provider(for: url) is CloudFileProvider }

    /// A cloud file's large preview: `onPreview` gets each better local version as it arrives.
    public static func progressive(
        _ url: URL, context: CloudTransferContext, onPreview: @escaping @MainActor (URL) async throws -> Void
    ) async throws {
        guard let cloud = RemoteFS.provider(for: url) as? CloudFileProvider else { throw CocoaError(.featureUnsupported) }
        _ = try await cloud.progressivePreview(url, context: context, onPreview: onPreview)
    }

    /// A slow connection holds up only its own previews. Keep each provider's queue until all its work has ended,
    /// then remove it; visiting more servers must not leave idle queues in the registry.
    private final class DownloadQueue {
        let work = DispatchQueue(label: "porpoise.remote-previews", qos: .utility, autoreleaseFrequency: .workItem)
        var pending = 0  // downloadsLock only; includes the running copy
    }
    private static let downloadsLock = NSLock()
    nonisolated(unsafe) private static var downloads: [ObjectIdentifier: DownloadQueue] = [:]

    private static func enqueue(for provider: RemoteProvider, _ operation: @escaping () -> Void) {
        let key = ObjectIdentifier(provider)
        let queue = downloadsLock.withLock {
            let queue = downloads[key] ?? DownloadQueue()
            queue.pending += 1
            downloads[key] = queue
            return queue
        }
        queue.work.async {
            defer {
                downloadsLock.withLock {
                    queue.pending -= 1
                    if queue.pending == 0 { downloads[key] = nil }
                }
            }
            operation()
        }
    }
}

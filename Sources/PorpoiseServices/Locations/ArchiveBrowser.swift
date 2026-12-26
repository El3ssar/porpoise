import CryptoKit
import Foundation
import PorpoiseCore

/// Local archive locations list in memory; less common formats retain whole-archive extraction as a fallback.
public enum ArchiveBrowser {
    static let extensions: Set<String> = ["zip", "tar", "tgz", "tbz", "txz", "7z", "rar", "iso", "jar", "cpio", "xar"]
    /// Compressors: an archive only as "x.tar.gz" and the like. "log.txt.gz" is one compressed file, which tar can't
    /// extract ("Missing type keyword in mtree specification"): it opens in its application instead.
    static let compressed: Set<String> = ["gz", "bz2", "xz", "zst"]

    public static func isArchive(_ item: FileItem) -> Bool {
        guard !item.isBrowsableFolder else { return false }
        let ext = item.fileExtension.lowercased()
        let n = item.name.lowercased()
        return extensions.contains(ext) || (compressed.contains(ext) && n.dropLast(ext.count + 1).hasSuffix(".tar"))
    }

    /// A location for supported local formats. No I/O and no extraction: the location source lists off-main.
    public static func location(for item: FileItem) -> URL? {
        guard item.url.isFileURL, isArchive(item) else { return nil }
        let name = item.name.lowercased()
        let supported = [".zip", ".jar", ".7z", ".tar", ".tgz", ".tbz", ".txz", ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"]
        guard supported.contains(where: { name.hasSuffix($0) }) else { return nil }
        return ArchiveLocation(archive: item.url).url
    }

    /// A fresh extracted file for opening or Quick Look; Activity can supply cancellation and progress.
    @MainActor public static func localCopy(_ url: URL, context: CloudTransferContext = .init()) async throws -> URL {
        try await materialize(url, context: context).file
    }

    /// The caller owns the extraction directory. A preview can discard it on dismissal, while a file
    /// handed to another app must outlive the browser window.
    @MainActor static func materialize(_ url: URL, context: CloudTransferContext) async throws -> (file: URL, folder: URL) {
        guard let provider = RemoteFS.provider(for: url) as? ArchiveProvider else { throw CocoaError(.fileReadInvalidFileName) }
        return try await provider.localCopy(url, context: context, policy: Settings.shared.transferPolicy)
    }

    /// Extracts once per archive version into the cache. The folder name is a stable digest of the path
    /// (String.hashValue changes every launch, which defeated the cache and piled up copies), and
    /// extraction happens in a temporary folder that is renamed into place only when complete, so an
    /// interrupted extraction is never mistaken for a finished one.
    public static func extractedFolder(
        for item: FileItem, cancellation: DiskCancellation = DiskCancellation(), completion: @escaping (Result<URL, Error>) -> Void
    ) {
        extractedFolder(for: item, in: Settings.cachesFolder.appendingPathComponent("archives"), cancellation: cancellation, completion: completion)
    }

    // Serialize publication and retirement so an older request cannot delete a newer extraction.
    private static let fallback = DispatchQueue(label: "app.porpoise.archive-fallback", qos: .userInitiated)

    static func extractedFolder(
        for item: FileItem, in cache: URL, cancellation: DiskCancellation = DiskCancellation(),
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        fallback.async {
            let result = Result { try extract(item, cache: cache, token: cancellation) }
            DispatchQueue.main.async { completion(cancellation.isCancelled ? .failure(CancellationError()) : result) }
        }
    }

    private static func extract(_ item: FileItem, cache: URL, token: DiskCancellation) throws -> URL {
        try token.check()
        guard item.url.isFileURL, RemoteParsing.isSafeName(item.name), let version = ArchiveVersion.at(item.url) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let digest = SHA256.hash(data: Data(item.url.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let parent = cache.appendingPathComponent("\(digest)-\(version.cacheKey)")
        let dir = parent.appendingPathComponent(item.name, isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            let partial = parent.appendingPathComponent(".partial-\(UUID().uuidString)")
            try fm.createDirectory(at: partial, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: partial) }
            let index = try ArchiveIndex(item.url, checkpoint: token.check)
            _ = try index.extract(nil, into: partial, name: "contents", checkpoint: token.check)
            try token.check()
            guard ArchiveVersion.at(item.url) == version else { throw CocoaError(.fileReadUnknown) }
            do { try fm.moveItem(at: partial.appendingPathComponent("contents"), to: dir) } catch  where fm.fileExists(atPath: dir.path)
            { /* Another process published the same version. */  }
        }
        try token.check()
        let info = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true, ArchiveVersion.at(item.url) == version else {
            throw CocoaError(.fileReadUnknown)
        }
        // Earlier versions opened these folders for editing. Never delete an
        // older folder on the assumption that it still contains only our files.
        return dir
    }
}

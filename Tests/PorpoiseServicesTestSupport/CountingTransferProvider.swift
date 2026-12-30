import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

/// A path-based server backed by isolated local files. Counts protocol operations without network/timing noise.
package final class CountingTransferProvider: RemoteProvider, RemoteTransferTargetChecking {
    package let root: URL
    package var lists = 0, folders = 0, targetChecks = 0
    package var onUpload: () throws -> Void = {}
    package var onUploadSource: (URL) throws -> Void = { _ in }
    package var onDownload: () -> Void = {}
    package var onPublished: (URL) -> Void = { _ in }
    package init(root: URL) { self.root = root }
    package func local(_ url: URL) -> URL { root.appendingPathComponent(url.path) }
    package func list(_ folder: URL) throws -> [FileItem] {
        lists += 1
        return try FileManager.default.contentsOfDirectory(at: local(folder), includingPropertiesForKeys: nil).compactMap { url in
            guard let item = FileItem.load(url) else { return nil }
            return FileItem(
                url: folder.appendingPathComponent(item.name), name: item.name, isDirectory: item.isDirectory, size: item.size,
                modificationDate: item.modificationDate)
        }
    }
    package func download(_ remote: URL, into folder: URL) throws -> URL {
        let target = folder.appendingPathComponent(remote.lastPathComponent)
        try FileManager.default.copyItem(at: local(remote), to: target)
        onDownload()
        return target
    }
    package func upload(_ source: URL, into folder: URL) throws {
        try onUploadSource(source)
        try FileManager.default.copyItem(at: source, to: local(folder).appendingPathComponent(source.lastPathComponent))
        try onUpload()
    }
    package func delete(_ urls: [URL]) throws { for url in urls { try FileManager.default.removeItem(at: local(url)) } }
    package func makeFolder(_ url: URL) throws {
        folders += 1; try FileManager.default.createDirectory(at: local(url), withIntermediateDirectories: false)
    }
    package func removeEmptyFolder(_ url: URL) throws {
        guard rmdir(local(url).path) == 0 else { throw POSIXError(.ENOTEMPTY) }
    }
    package func rename(_ url: URL, to name: String) throws {
        try FileManager.default.moveItem(at: local(url), to: local(url).deletingLastPathComponent().appendingPathComponent(name))
    }
    package func move(_ urls: [URL], into folder: URL) throws {
        for url in urls {
            let item = local(folder).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: local(url), to: item)
            onPublished(item)
        }
    }
    package func copy(_ urls: [URL], into folder: URL) throws {
        for url in urls { try FileManager.default.copyItem(at: local(url), to: local(folder).appendingPathComponent(url.lastPathComponent)) }
    }
    package func rootTitle(_ url: URL) -> String { "Test server" }
    package func transferTargetExists(_ target: URL) throws -> Bool { targetChecks += 1; return FileJob.itemExists(at: local(target)) }
}

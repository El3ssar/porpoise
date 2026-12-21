import AppKit
import PorpoiseServices

@MainActor struct FolderHandoff {
    let current: () -> (AnyObject, URL)?
    let volume: @MainActor (URL) async -> String?
    let confirm: @MainActor (URL) async -> Bool
    let copyPath: (String) -> Bool

    let cachedEligible: (URL) -> Bool
    let inspect: @MainActor (URL) async -> (dev_t, ino_t)?

    init(
        current: @escaping () -> (AnyObject, URL)?, volume: @escaping @MainActor (URL) async -> String?,
        confirm: @escaping @MainActor (URL) async -> Bool, copyPath: @escaping (String) -> Bool,
        cachedEligible: @escaping (URL) -> Bool, inspect: ((URL) -> (dev_t, ino_t)?)? = nil
    ) {
        self.current = current
        self.volume = volume
        self.confirm = confirm
        self.copyPath = copyPath
        self.cachedEligible = cachedEligible
        self.inspect = { url in
            if let inspect { return inspect(url) }
            return await Self.directory(url)
        }
    }

    private struct Folder {
        let pane: AnyObject
        let url: URL
        let volume: String
        let device: dev_t
        let inode: ino_t
    }
    private func candidate() -> (AnyObject, URL)? {
        guard let (pane, url) = current(), url.baseURL == nil, url.isFileURL,
            url.absoluteString.hasPrefix("file:///"), url.query == nil, url.fragment == nil,
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path,
            path.hasPrefix("/"), !path.contains("//"), path.rangeOfCharacter(from: .controlCharacters) == nil,
            !url.absoluteString.lowercased().contains("%2f"), !url.absoluteString.contains("%00"),
            url.path.hasPrefix("/"),
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return nil }
        guard cachedEligible(url) else { return nil }
        return (pane, url)
    }

    nonisolated private static func directory(_ url: URL) async -> (dev_t, ino_t)? {
        var info = stat()
        var parent = url.path
        while parent != "/" {
            guard lstat(parent, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            parent = (parent as NSString).deletingLastPathComponent
        }
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return (info.st_dev, info.st_ino)
    }

    private func snapshot() async -> Folder? {
        guard let (pane, url) = candidate(), let id = await volume(url),
            let (device, inode) = await inspect(url), let (active, location) = candidate(),
            pane === active, location == url
        else { return nil }
        return Folder(pane: pane, url: url, volume: id, device: device, inode: inode)
    }
    var available: Bool { candidate() != nil }
    func copy() async -> Bool {
        guard let first = await snapshot(), await confirm(first.url), !Task.isCancelled, let last = await snapshot(),
            !Task.isCancelled, first.pane === last.pane, first.url == last.url, first.volume == last.volume,
            first.device == last.device, first.inode == last.inode
        else { return false }
        return copyPath(last.url.path)
    }
}

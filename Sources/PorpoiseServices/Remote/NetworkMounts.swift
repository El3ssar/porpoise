import Foundation
import NetFS

/// Mounts network shares with macOS itself (NetFS): native login dialog and Keychain, then browsed as folders.
public enum NetworkMounts {
    public static func needsMount(_ url: URL) -> Bool { RemoteFS.mountSchemes.contains(url.scheme?.lowercased() ?? "") }

    public struct Effects {
        let volumes: () -> [(URL, URL)]
        let attach: (URL, @escaping (Result<(URL, URL), Error>) -> Void) -> Void
        public init(
            volumes: @escaping () -> [(URL, URL)],
            attach: @escaping (URL, @escaping (Result<(URL, URL), Error>) -> Void) -> Void
        ) {
            self.volumes = volumes
            self.attach = attach
        }
    }

    public static func mount(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        mount(url, effects: nil) { completion($0.map { $0.0 }) }
    }

    public static func mount(
        _ url: URL, effects: Effects?,
        completion: @escaping (Result<(URL, URL), Error>) -> Void
    ) {
        var request = mountURL(url)
        let invalid = RemoteError.failed("The connected volume does not match the requested share.")
        guard parts(request) != nil else { completion(.failure(invalid)); return }
        if effects == nil, let profile = ConnectionProfiles.shared.profile(for: url), profile.kind == .smb,
            let user = profile.user?.trimmingCharacters(in: .whitespaces), !user.isEmpty
        {
            var c = URLComponents(url: request, resolvingAgainstBaseURL: false)
            c?.user = user
            guard let u = c?.url else { completion(.failure(invalid)); return }
            request = u
        }
        let finish: (Result<(URL, URL), Error>) -> Void = { result in
            completion(
                result.flatMap { root, remote in
                    guard let destination = path(of: request, onVolume: root, mountedFrom: remote) else { return .failure(invalid) }
                    return .success((destination, root))
                })
        }
        if let match = best(request, in: effects?.volumes() ?? volumes()) { finish(.success(match)); return }
        if let effects { effects.attach(request, finish) } else { attach(request, original: url, completion: finish) }
    }

    private static func attach(_ u: URL, original url: URL, completion: @escaping (Result<(URL, URL), Error>) -> Void) {
        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey] = kNAUIOptionAllowUI
        let mountOptions = NSMutableDictionary()
        var request: AsyncRequestID?
        // A saved connection's login, from the Keychain; without one, macOS asks (and finds what Finder saved).
        let saved = login(for: url)
        let status = NetFSMountURLAsync(
            u as CFURL, nil, saved?.user as CFString?, saved?.password as CFString?, openOptions, mountOptions, &request, DispatchQueue.main
        ) {
            status, _, mountpoints in
            if status == 0, let mp = (mountpoints as? [String])?.first {
                let root = URL(fileURLWithPath: mp)
                guard let remote = try? root.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting else {
                    completion(.failure(RemoteError.failed("Could not verify the connected volume.")))
                    return
                }
                PlacesModel.shared.refreshDevices()
                completion(.success((root, remote)))
            } else {
                let msg: String
                if status == EEXIST {
                    msg = "macOS reports this share is already connected. Disconnect the existing share before trying this connection."
                } else {
                    msg =
                        status == ECANCELED || status == Int32(-128)
                        ? "Connection cancelled." : "Could not connect to \(u.host ?? u.absoluteString) (error \(status))."
                }
                completion(.failure(RemoteError.failed(msg)))
            }
        }
        if status != 0 && status != Int32(EINPROGRESS) && request == nil {
            completion(.failure(RemoteError.failed("Could not connect to \(u.host ?? "") (error \(status)).")))
        }
    }

    /// The user and password of the saved connection `url` is in, when its password is in the Keychain.
    static func login(
        for url: URL, profiles: ConnectionProfiles = .shared, credentials: ConnectionCredentials = .shared
    ) -> (user: String, password: String)? {
        guard let p = profiles.profile(for: url), p.kind == .smb, let user = p.user, let password = credentials.password(for: p) else { return nil }
        return (user, password)
    }

    /// The URL NetFS is given: WebDAV variants become http(s), as NetFS expects, and cifs becomes smb.
    public static func mountURL(_ url: URL) -> URL {
        var u = url
        if let s = url.scheme?.lowercased(), ["webdav", "dav", "webdavs", "davs"].contains(s) {
            var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
            c?.scheme = s.hasSuffix("s") ? "https" : "http"
            u = c?.url ?? url
        }
        if url.scheme?.lowercased() == "cifs" {
            var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
            c?.scheme = "smb"
            u = c?.url ?? url
        }
        return u
    }

    private static func volumes() -> [(URL, URL)] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeURLForRemountingKey], options: []) ?? []
        return urls.compactMap { root in
            guard let u = try? root.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting else { return nil }
            return (root, u)
        }
    }

    private static func parts(_ url: URL) -> [String]? {
        guard url.host != nil else { return nil }
        var result = [String]()
        for encoded in url.path(percentEncoded: true).split(separator: "/") {
            guard let part = String(encoded).removingPercentEncoding, part != ".", part != "..",
                !part.contains("/"), !part.contains("\\"), !part.contains("\0")
            else { return nil }
            result.append(part)
        }
        return result
    }

    private static func best(_ url: URL, in candidates: [(URL, URL)]) -> (URL, URL)? {
        candidates.filter { suffix(url, from: $0.1) != nil }.max { $0.1.pathComponents.count < $1.1.pathComponents.count }
    }

    static func mountedVolume(for url: URL) -> URL? {
        guard let (root, remote) = best(url, in: volumes()) else { return nil }
        return path(of: url, onVolume: root, mountedFrom: remote)
    }

    private static func suffix(_ url: URL, from remount: URL) -> ArraySlice<String>? {
        guard remount.host?.lowercased() == url.host?.lowercased(), remount.scheme?.lowercased() == url.scheme?.lowercased() else { return nil }
        if let user = url.user(percentEncoded: false), !user.isEmpty, user != remount.user(percentEncoded: false) { return nil }
        let defaults = ["smb": 445, "afp": 548, "nfs": 2049, "http": 80, "https": 443, "vnc": 5900]
        let defaultPort = defaults[url.scheme?.lowercased() ?? ""]
        guard (url.port ?? defaultPort) == (remount.port ?? defaultPort) else { return nil }
        guard let request = parts(url), let base = parts(remount) else { return nil }
        if request.isEmpty && url.scheme?.lowercased() == "smb" { return [] }
        guard request.starts(with: base) else { return nil }
        return request.dropFirst(base.count)
    }

    static func path(of url: URL, onVolume v: URL, mountedFrom remount: URL) -> URL? {
        guard v.isFileURL, let tail = suffix(url, from: remount) else { return nil }
        var destination = v
        for part in tail {
            destination.appendPathComponent(part, isDirectory: true)
            var info = stat()
            if lstat(destination.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { return nil }
            } else if errno != ENOENT {
                return nil
            }
        }
        return destination
    }
}

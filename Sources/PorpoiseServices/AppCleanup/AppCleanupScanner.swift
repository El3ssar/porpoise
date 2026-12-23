import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import Security

public struct CleanupCandidate: Sendable {
    public var entry: DiskEntry
    public var application: CleanupApplication
    public var category: CleanupCategory
    public var reason: String
    public var bytes: Int64
    public var library: URL
    public var url: URL { entry.url }
    public var canRemove: Bool = true
}
public struct CleanupReview: Sendable {
    public var applications: [CleanupApplication]
    public var candidates: [CleanupCandidate] = []
    public var errors: [String] = []
    public var groupOwnershipComplete: Bool
}
public struct CleanupCatalog: Sendable {
    public var applications: [CleanupApplication]
    public var groupOwnershipComplete: Bool
    public var identitiesComplete = true
    public init(applications: [CleanupApplication], groupOwnershipComplete: Bool = true, identitiesComplete: Bool = true) {
        self.identitiesComplete = identitiesComplete
        self.applications = applications; self.groupOwnershipComplete = groupOwnershipComplete
    }
}

/// Only immediate children of known Library locations are considered. All scan roots/catalogs are injectable.
public enum AppCleanupScanner {
    public static var libraries: [URL] {
        [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"), URL(fileURLWithPath: "/Library")]
    }
    public static func application(_ url: URL) -> CleanupApplication? {
        guard var app = applicationInfo(url) else { return nil }
        app.groups = entitlementGroups(url).groups
        return app
    }
    private static func applicationInfo(_ url: URL) -> CleanupApplication? {
        guard url.pathExtension.lowercased() == "app", let entry = try? PhysicalTreeScanner.entry(url), entry.directory, !entry.symlink,
            let data = try? RegularFileData.read(url.appendingPathComponent("Contents/Info.plist"), limit: 2 * 1024 * 1024),
            let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
            let id = info["CFBundleIdentifier"] as? String, !id.isEmpty
        else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        return CleanupApplication(url: url, bundleID: id, name: name)
    }
    private static func entitlementGroups(_ url: URL) -> (groups: Set<String>, complete: Bool) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return ([], false) }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let info = info as? [String: Any], info[kSecCodeInfoUnique as String] != nil
        else { return ([], false) }
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        return (Set(entitlements["com.apple.security.application-groups"] as? [String] ?? []), true)
    }
    public static func catalog(roots: [URL] = AppLibrary.roots, including selected: [URL] = [], cancellation: DiskCancellation = DiskCancellation())
        -> CleanupCatalog
    {
        catalog(roots: roots, including: selected, cancellation: cancellation, signingInfo: entitlementGroups)
    }

    static func catalog(
        roots: [URL], including selected: [URL] = [], cancellation: DiskCancellation = DiskCancellation(),
        signingInfo: (URL) -> (groups: Set<String>, complete: Bool)
    ) -> CleanupCatalog {
        let fm = FileManager.default
        var urls = Set(selected), complete = true, identified = true
        var pending: [URL] = []
        var visited = Set<DiskIdentity>()
        for root in roots {
            var info = stat()
            guard lstat(root.path, &info) == 0 else {
                if errno != ENOENT { complete = false; identified = false }
                continue
            }
            pending.append(root)
        }
        // A second copy can live under several vendor/version directories.
        // Never follow a symlink, descend into a package, or treat a failed
        // directory lookup as proof that no other application owns the data.
        while let folder = pending.popLast() {
            if cancellation.isCancelled { return CleanupCatalog(applications: [], groupOwnershipComplete: false, identitiesComplete: false) }
            guard let entry = try? PhysicalTreeScanner.entry(folder), entry.directory, !entry.symlink else {
                complete = false; identified = false; continue
            }
            guard visited.insert(entry.identity).inserted else { continue }
            guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isPackageKey]) else {
                complete = false; identified = false; continue
            }
            for child in entries {
                if cancellation.isCancelled { return CleanupCatalog(applications: [], groupOwnershipComplete: false, identitiesComplete: false) }
                guard let info = try? PhysicalTreeScanner.entry(child) else {
                    complete = false; identified = false; continue
                }
                guard info.directory, !info.symlink else { continue }
                if child.pathExtension.lowercased() == "app" { urls.insert(child); continue }
                guard let package = try? child.resourceValues(forKeys: [.isPackageKey]).isPackage else {
                    complete = false; identified = false; continue
                }
                if !package { pending.append(child) }
            }
        }
        let applications = urls.sorted { $0.path < $1.path }.compactMap { url -> CleanupApplication? in
            guard !cancellation.isCancelled else { complete = false; identified = false; return nil }
            guard var app = applicationInfo(url) else { complete = false; identified = false; return nil }
            let signing = signingInfo(url); app.groups = signing.groups; complete = complete && signing.complete
            // Extensions and helpers can claim a group even when the main executable does not.
            for folder in ["PlugIns", "XPCServices", "Helpers", "Library", "Frameworks"] {
                let root = url.appendingPathComponent("Contents/" + folder)
                var metadata = stat()
                guard lstat(root.path, &metadata) == 0 else {
                    if errno != ENOENT { complete = false }
                    continue
                }
                guard metadata.st_mode & S_IFMT == S_IFDIR,
                    let contents = fm.enumerator(
                        at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                        errorHandler: { _, _ in
                            complete = false; return true
                        })
                else { complete = false; continue }
                for case let child as URL in contents {
                    if cancellation.isCancelled { complete = false; break }
                    if ["Resources", "node_modules", "Headers", ".git"].contains(child.lastPathComponent) {
                        contents.skipDescendants(); continue
                    }
                    guard let link = try? child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink else {
                        complete = false; contents.skipDescendants(); continue
                    }
                    if link { contents.skipDescendants(); continue }
                    if ["appex", "xpc", "app"].contains(child.pathExtension.lowercased()) {
                        let extra = signingInfo(child); app.groups.formUnion(extra.groups); complete = complete && extra.complete
                        contents.skipDescendants()
                    }
                }
            }
            return app
        }
        return CleanupCatalog(applications: applications, groupOwnershipComplete: complete, identitiesComplete: identified)
    }
    public static func scan(
        applications: [CleanupApplication], installed: CleanupCatalog, libraries: [URL] = libraries,
        cancellation: DiskCancellation = DiskCancellation(), progress: @escaping (DiskProgress) -> Void = { _ in }
    ) -> CleanupReview {
        var review = CleanupReview(applications: applications, groupOwnershipComplete: installed.groupOwnershipComplete)
        let fm = FileManager.default
        var seen = Set<String>()
        let matcher = AppCleanupRules.Matcher(
            selected: applications, installed: installed.applications, groupOwnershipComplete: installed.groupOwnershipComplete)
        for library in libraries {
            let library = library.resolvingSymlinksInPath()
            for category in CleanupCategory.allCases {
                let folders = category == .preferences ? [category.rawValue, "Preferences/ByHost"] : [category.rawValue]
                for folder in folders {
                    if cancellation.isCancelled { return review }
                    let parent = library.appendingPathComponent(folder)
                    guard fm.fileExists(atPath: parent.path) else { continue }
                    // A category symlink must not lead out of the explicitly selected Library.
                    guard parent.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else { continue }
                    do {
                        for url in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                            if cancellation.isCancelled { return review }
                            guard let entry = try? PhysicalTreeScanner.entry(url), !entry.symlink,
                                !([CleanupCategory.preferences, .agents].contains(category) && entry.directory),
                                !([CleanupCategory.containers, .groups, .savedState].contains(category) && !entry.directory),
                                let match = match(url, category: category, matcher: matcher),
                                seen.insert(url.standardizedFileURL.path).inserted
                            else { continue }
                            guard
                                let measurement = TreeMeasure.measure(
                                    [url], followTopLevelLink: false, cancellation: cancellation,
                                    progress: { progress(DiskProgress(files: $0.items, bytes: $0.bytes, path: url.path)) })
                            else { return review }
                            review.errors.append(contentsOf: measurement.errors)
                            guard measurement.errors.isEmpty, !cancellation.isCancelled else { continue }
                            review.candidates.append(
                                CleanupCandidate(
                                    entry: entry, application: match.application, category: category,
                                    reason: match.reason, bytes: measurement.bytes, library: library,
                                    canRemove: installed.identitiesComplete && match.hasIdentifier
                                        && ownershipIsExplicit(url, category: category, owner: match.application)))
                        }
                    } catch { review.errors.append("\(parent.path): \(error.localizedDescription)") }
                }
            }
        }
        review.candidates.sort { $0.url.path < $1.url.path }
        return review
    }
    private static func ownershipIsExplicit(_ url: URL, category: CleanupCategory, owner: CleanupApplication) -> Bool {
        if category == .groups || category == .containers {
            let metadata = url.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            var info = stat()
            if lstat(metadata.path, &info) != 0 { return errno == ENOENT }
            guard let data = try? RegularFileData.read(metadata, limit: 2 * 1024 * 1024),
                let value = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                let id = value["MCMMetadataIdentifier"] as? String
            else { return false }
            return category == .groups ? owner.groups.contains(id) : owner.bundleID == id
        }
        guard category == .agents else { return true }
        guard let data = try? RegularFileData.read(url, limit: 2 * 1024 * 1024),
            let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
            plist["Label"] as? String == owner.bundleID
        else { return false }
        guard let associated = plist["AssociatedBundleIdentifiers"] else { return true }
        return (associated as? [String])?.allSatisfy { $0 == owner.bundleID } == true
    }

    private static func match(_ url: URL, category: CleanupCategory, matcher: AppCleanupRules.Matcher) -> CleanupMatch? {
        var identifier = category.identifier(url.lastPathComponent)
        var associated = Set<String>()
        if category == .containers || category == .groups {
            let metadata = url.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            if let data = try? RegularFileData.read(metadata, limit: 2 * 1024 * 1024),
                let value = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                let id = value["MCMMetadataIdentifier"] as? String
            {
                identifier = id
            }
        }
        if category == .agents, let data = try? RegularFileData.read(url, limit: 2 * 1024 * 1024),
            let value = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        {
            identifier = value["Label"] as? String ?? identifier
            associated = Set(value["AssociatedBundleIdentifiers"] as? [String] ?? [])
        }
        if category == .preferences, url.deletingLastPathComponent().lastPathComponent == "ByHost",
            let last = identifier.split(separator: ".").last, UUID(uuidString: String(last)) != nil
        {
            identifier = String(identifier.dropLast(last.count + 1))
        }
        if category == .http, identifier.hasSuffix(".binarycookies") { identifier = String(identifier.dropLast(".binarycookies".count)) }
        return matcher.match(name: url.lastPathComponent, identifier: identifier, category: category, associatedBundleIDs: associated)
    }
    /// Review selections are checked again immediately before Trash, including fresh installed-app ownership.
    public static func validate(_ selected: [CleanupCandidate], applications: [CleanupApplication], installed: CleanupCatalog) throws -> [URL] {
        let matcher = AppCleanupRules.Matcher(
            selected: applications, installed: installed.applications, groupOwnershipComplete: installed.groupOwnershipComplete)
        for item in selected {
            let now = try PhysicalTreeScanner.entry(item.url)
            guard !now.symlink, now == item.entry,
                !item.canRemove || (installed.identitiesComplete && ownershipIsExplicit(item.url, category: item.category, owner: item.application)),
                FilePath.contains(path: item.url.deletingLastPathComponent().resolvingSymlinksInPath().path, in: item.library.path),
                item.url.deletingLastPathComponent().resolvingSymlinksInPath().path == item.url.deletingLastPathComponent().standardizedFileURL.path,
                let fresh = match(item.url, category: item.category, matcher: matcher),
                fresh.application == item.application, fresh.reason == item.reason
            else { throw FileOperationError.failed("“\(item.url.lastPathComponent)” changed or is now shared. Review the related files again.") }
        }
        return selected.map(\.url)
    }
}

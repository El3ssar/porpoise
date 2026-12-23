import CoreGraphics
import Darwin
import DiskArbitration
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

enum IndexLoad {
    case idle, input, lowPower, thermal, critical

    // Share a short-lived sample between readers and successive leaf refreshes.
    static func monitor() -> () -> Self {
        let lock = NSLock()
        var next = 0.0
        var sample = Self.idle
        return {
            lock.withLock {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= next {
                    sample = system()
                    next = now + 0.2
                }
                return sample
            }
        }
    }

    private static func system() -> Self {
        let process = ProcessInfo.processInfo
        switch process.thermalState {
        case .critical: return .critical
        case .serious: return .thermal
        default: break
        }
        if process.isLowPowerModeEnabled { return .lowPower }
        // kCGAnyInputEventType is a C cast macro. Only request aggregate idle time.
        let aggregate: CGEventType? = CGEventType(rawValue: UInt32.max)
        guard let anyInput = aggregate else { return .input }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) < 1 ? .input : .idle
    }
}

/// Readers renew their slots every 128 entries, even inside a single wide directory.
/// A reader never waits for more work while holding a slot.
final class CrawlBudget {
    private let load: () -> IndexLoad
    private let activity: (Int, Int) -> Void
    private let gate = NSCondition()
    private var active = 0

    init(load: @escaping () -> IndexLoad, activity: @escaping (Int, Int) -> Void) {
        self.load = load
        self.activity = activity
    }

    var contentLimit: Int {
        switch load() {
        case .idle: return 1024 * 1024
        case .input, .lowPower: return 256 * 1024
        case .thermal: return 64 * 1024
        case .critical: return 0
        }
    }

    func proceed(_ cancelled: () -> Bool) -> Bool {
        while !cancelled() {
            if load() != .critical { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func acquire(_ cancelled: () -> Bool) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        while !cancelled() {
            let mode = load()
            if mode != .critical && active < (mode == .idle ? 2 : 1) {
                active += 1
                activity(1, 0)
                return true
            }
            _ = gate.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        return false
    }

    private func release() {
        gate.withLock {
            activity(-1, 0)
            active -= 1
            gate.signal()
        }
    }

    final class Reader {
        private let budget: CrawlBudget
        private var remaining = 128
        private var held = false
        private var acquiredAt: TimeInterval = 0
        private var workTime: TimeInterval = 0
        init(_ budget: CrawlBudget) { self.budget = budget }

        func begin(_ cancelled: () -> Bool) -> Bool {
            held = budget.acquire(cancelled)
            if held { acquiredAt = ProcessInfo.processInfo.systemUptime }
            return held
        }

        func finish() {
            if held {
                workTime += ProcessInfo.processInfo.systemUptime - acquiredAt
                budget.release()
                held = false
            }
        }

        func entry(_ cancelled: () -> Bool) -> Bool {
            if cancelled() { return false }
            budget.activity(0, 1)
            remaining -= 1
            if remaining > 0 { return true }
            remaining = 128
            // Charge actual reader time across directory boundaries, excluding time
            // waiting for a slot. A fixed delay alone barely throttles a slow disk.
            let elapsed = workTime + ProcessInfo.processInfo.systemUptime - acquiredAt
            let delay: TimeInterval
            switch budget.load() {
            case .input: delay = max(0.008, elapsed)
            case .lowPower: delay = max(0.012, elapsed * 1.5)
            case .thermal: delay = max(0.016, elapsed * 2)
            case .idle, .critical: delay = 0
            }
            // Hold the slot while yielding so another reader cannot bypass the limit.
            // Bound the delay after slow I/O and keep cancellation responsive.
            let deadline = ProcessInfo.processInfo.systemUptime + min(0.1, delay)
            while delay > 0 && !cancelled() {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                if left <= 0 { break }
                Thread.sleep(forTimeInterval: min(left, 0.01))
            }
            finish()
            workTime = 0
            return begin(cancelled)
        }
    }
}

struct LocalVolume: Equatable, Codable, Sendable {
    let path: String
    let id: String
    var removable = false
}

struct VolumeLocation: Equatable, Codable, Sendable {
    let id: String
    let suffix: String
}

/// Store the picker authorization separately from content roots and keep bookmarks out of snapshots.
/// Match the volume before attempting to resolve it, and never follow a moved
/// bookmark to a different folder or accept a replacement at the old path.
struct FilenameGrant: Codable, Equatable, Sendable {
    let path: String
    let location: VolumeLocation
    let inode: UInt64
    let bookmark: Data?
    let scoped: Bool?
    let manual: Bool
    // Older grants are exclusively for filename coverage.
    let contentOnly: Bool?

    func retained(in selection: IndexConfiguration) -> Bool {
        if contentOnly == true { return selection.contentRoots.contains(path) }
        return !manual || selection.roots.contains(path)
    }

    init?(_ url: URL, volumes: [LocalVolume], system: Bool, manual: Bool, contentOnly: Bool = false) {
        self.contentOnly = contentOnly ? true : nil
        self.manual = manual
        guard !volumes.isEmpty, url.isFileURL, !system || !MountTable.isNetwork(url.path) else { return nil }
        let path = FilePath.canonical(url.path)
        let candidates = volumes.filter { FilePath.contains(path: path, in: $0.path) }
        guard let volume = candidates.max(by: { $0.path.count < $1.path.count }),
            !system || MountTable.mountPoint(of: path) == (volume.path.hasPrefix("/Volumes/") ? volume.path : "/"),
            let inode = Self.directoryID(path)
        else { return nil }
        self.path = path
        self.inode = inode
        location = VolumeLocation(id: volume.id, suffix: String(path.dropFirst(volume.path.count)))
        // A non-sandboxed build may lack the app-scoped bookmark entitlement.
        // In that case the panel selection is evidence only for this session.
        if system {
            bookmark = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil, relativeTo: nil)
        } else {
            bookmark = nil
        }
        scoped = bookmark != nil
    }

    final class Access {
        let url: URL

        init?(_ data: Data, expected: String) {
            var stale = false
            guard
                let resolved = try? URL(
                    resolvingBookmarkData: data,
                    options: [.withSecurityScope, .withoutUI, .withoutMounting],
                    relativeTo: nil, bookmarkDataIsStale: &stale),
                !stale, resolved.isFileURL, resolved.path == expected,
                resolved.startAccessingSecurityScopedResource()
            else { return nil }
            url = resolved
        }

        deinit { url.stopAccessingSecurityScopedResource() }
    }

    private static func directoryID(_ path: String) -> UInt64? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_flags & LocalIndexPolicy.dataless == 0,
            info.st_mode & S_IFMT == S_IFDIR
        else { return nil }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    func resolve(on volume: LocalVolume, system: Bool) -> String? {
        guard volume.id == location.id else { return nil }
        let expected = volume.path + location.suffix
        if system {
            guard !MountTable.isNetwork(expected),
                MountTable.mountPoint(of: expected) == (volume.path.hasPrefix("/Volumes/") ? volume.path : "/")
            else { return nil }
        }
        return Self.directoryID(expected) == inode ? expected : nil
    }
}

struct IndexAvailability: Sendable {
    var drives: [String] = []
    var inactive: [String] = []
}

/// This is part of the snapshot key only. Discovered paths never become user selections.
struct LocalIndexPolicy: Equatable, Codable, Sendable {
    var volumes: [LocalVolume]
    var manual: [String]
    var allowed: [String: UInt64]
    var devices: [String: Int32]
    var boundaries: [String]
    var home: String
    var protected: [String]
    // Shared crawler infrastructure does not confer filename coverage.
    var contentOnly: [String]?

    // SF_DATALESS is the Darwin file flag used by File Provider for placeholders.
    static let dataless: UInt32 = 0x40000000

    static func discover(_ config: IndexConfiguration, boundaries: inout [String]) -> [LocalVolume] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var mounts = Array(repeating: statfs(), count: Int(count) + 16)
        let bytes = Int32(mounts.count * MemoryLayout<statfs>.stride)
        let n = getfsstat(&mounts, bytes, MNT_NOWAIT)
        guard n > 0 else { return [] }
        let session = DASessionCreate(nil)
        let records = mounts.prefix(Int(n)).map { mount -> Mount in
            var mount = mount
            let path = withUnsafeBytes(of: &mount.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let source = withUnsafeBytes(of: &mount.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            return Mount(path: path, source: source, flags: mount.f_flags)
        }
        let disks = discover(records, boundaries: &boundaries) { record in
            // Disk Arbitration has already identified mounted disks. Do not stat, resolve links
            // or request URL resource values on a removable device to learn its identity.
            guard let session, record.source.hasPrefix("/dev/"),
                let disk = DADiskCreateFromBSDName(nil, session, record.source),
                let raw = DADiskCopyDescription(disk)
            else { return nil }
            let description = raw as NSDictionary
            guard let uuid = description[kDADiskDescriptionVolumeUUIDKey],
                CFGetTypeID(uuid as CFTypeRef) == CFUUIDGetTypeID()
            else { return nil }
            let id = CFUUIDCreateString(nil, uuid as! CFUUID) as String
            let removable =
                description[kDADiskDescriptionDeviceInternalKey] as? Bool != true
                || description[kDADiskDescriptionMediaRemovableKey] as? Bool == true
                || description[kDADiskDescriptionMediaEjectableKey] as? Bool == true
                || description[kDADiskDescriptionDeviceProtocolKey] as? String == "Virtual Interface"
            return LocalVolume(path: record.path, id: id, removable: removable)
        }
        // The sealed startup volume exposes its writable data through firmlinks.
        let paths = [IndexConfiguration.home, "/Users/Shared", "/Applications", "/usr/local", "/opt"]
        return disks
            + paths.compactMap { path in
                guard
                    config.automaticLocalVolumes
                        || (config.roots + config.contentRoots + config.grants.map(\.path)).contains(where: {
                            FilePath.contains(path: $0, in: path) || FilePath.contains(path: path, in: $0)
                        })
                else { return nil }
                var info = stat()
                guard MountTable.mountPoint(of: path) == "/", !MountTable.isNetwork(path),
                    lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                    info.st_flags & dataless == 0, access(path, R_OK | X_OK) == 0
                else { return nil }
                let url = URL(fileURLWithPath: path, isDirectory: true)
                guard let uuid = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else { return nil }
                // Distinguish the startup data folders sharing a single UUID.
                return LocalVolume(path: path, id: uuid + ":" + path)
            }
    }

    struct Mount {
        let path: String
        let source: String
        let flags: UInt32
    }

    static func discover(_ records: [Mount], boundaries: inout [String], identify: (Mount) -> LocalVolume?) -> [LocalVolume] {
        records.compactMap { mount in
            if mount.path != "/" { boundaries.append(mount.path) }
            guard mount.flags & UInt32(MNT_LOCAL) != 0, mount.flags & UInt32(MNT_DONTBROWSE) == 0,
                mount.path.hasPrefix("/Volumes/")
            else { return nil }
            return identify(mount)
        }
    }

    static func resolve(
        _ selection: inout IndexConfiguration, discovered: [LocalVolume], mounts: [String], system: Bool, home: String, fullDiskAccess: Bool,
        availability: inout IndexAvailability, isNetwork: (String) -> Bool,
        authorized: (FilenameGrant, String) -> Bool = { _, _ in false }
    ) -> IndexConfiguration {
        var volumes = [LocalVolume]()
        var aliases = [LocalVolume]()
        for volume in discovered {
            let item = LocalVolume(
                path: system ? volume.path : FilePath.canonical(volume.path),
                id: volume.id, removable: volume.removable)
            aliases.append(item)
            if !volumes.contains(where: { $0.id == item.id || $0.path == item.path }) { volumes.append(item) }
        }
        volumes.sort { $0.path < $1.path }
        let choices = Set(selection.exclusions + selection.roots + selection.contentRoots)
        var locations = selection.locations.filter { choices.contains($0.key) }
        func resolvePath(_ original: String) -> String? {
            if let saved = locations[original] {
                return volumes.first { $0.id == saved.id }.map { $0.path + saved.suffix }
            }
            // These built-in exclusions are already absolute. Never probe the user's Library to resolve them.
            if original == IndexConfiguration.library + "/Caches" || original == IndexConfiguration.library + "/Logs" {
                return home + String(original.dropFirst(IndexConfiguration.home.count))
            }
            if isNetwork(original) { return original }
            // Mount points from the kernel are already physical. An exclusion alone
            // must never cause us to probe a disk the user did not select for indexing.
            let external = system && original.hasPrefix("/Volumes/")
            let path = external ? original : FilePath.canonical(original)
            if let owner = aliases.filter({ FilePath.contains(path: path, in: $0.path) }).max(by: { $0.path.count < $1.path.count }) {
                let suffix = String(path.dropFirst(owner.path.count))
                locations[original] = VolumeLocation(id: owner.id, suffix: suffix)
                return volumes.first { $0.id == owner.id }.map { $0.path + suffix }
            }
            guard !isNetwork(path), !system || !path.hasPrefix("/Volumes/") else { return nil }
            return path
        }
        var effective = selection
        let contentFolders =
            selection.content
            ? selection.contentRoots.filter { path in
                guard path.hasPrefix("/"), !path.utf8.contains(0), !isNetwork(path),
                    !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
                else { return false }
                if locations[path] != nil || (system && path.hasPrefix("/Volumes/")) { return true }
                var info = stat()
                return fstatat(AT_FDCWD, ContentScanner.physicalPath(path), &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
                    && info.st_mode & S_IFMT == S_IFDIR
            } : []
        let filenameSelections = selection.roots.map { (original: $0, resolved: resolvePath($0)) }
        let selections =
            filenameSelections
            + contentFolders.filter { !selection.roots.contains($0) }.map {
                (original: $0, resolved: resolvePath($0))
            }
        let selectedRoots = selections.compactMap { $0.resolved }
        var literalPaths = [String]()
        effective.exclusions = selection.exclusions.compactMap { original in
            // A typed path carries no proof of which disk the user meant. Never
            // replace it with a single identity, even after a successful mount.
            if var bindings = selection.pathExclusions[original] {
                let path =
                    (system && original.hasPrefix("/Volumes/")) || isNetwork(original)
                    ? original : FilePath.canonical(original)
                if let saved = locations[original], !bindings.contains(saved) { bindings.append(saved) }
                if let owner = aliases.filter({ FilePath.contains(path: path, in: $0.path) })
                    .max(by: { $0.path.count < $1.path.count })
                {
                    let binding = VolumeLocation(id: owner.id, suffix: String(path.dropFirst(owner.path.count)))
                    if !bindings.contains(binding) { bindings.append(binding) }
                }
                selection.pathExclusions[original] = bindings
                for binding in bindings {
                    if let disk = volumes.first(where: { $0.id == binding.id }) {
                        literalPaths.append(disk.path + binding.suffix)
                    }
                }
                return path
            }
            if let path = resolvePath(original) { return path }
            // Startup folders keep their path across restores to another data volume.
            // A replacement removable disk, however, must not inherit the old disk's choices.
            guard let saved = locations[original] else { return original }
            let path = system ? original : FilePath.canonical(original)
            if FilePath.contains(path: path, in: home) || (system && !path.hasPrefix("/Volumes/")) {
                return path
            }
            // Only a positively identified replacement is exempt. Otherwise fail closed.
            let replacement = aliases.contains { $0.id != saved.id && $0.path + saved.suffix == path }
            return replacement ? nil : path
        }
        effective.exclusions = Array(Set(effective.exclusions + literalPaths)).sorted()
        effective.pathExclusions = [:]
        selection.locations = locations
        effective.locations = locations
        var devices = [String: Int32]()
        // POSIX readability alone cannot establish consent for Removable Volumes.
        // Keep the identity even when we cannot safely list a disk in the background.
        var allowed = [String: UInt64]()
        var bodyAccess = [String: UInt64]()
        for grant in selection.grants {
            guard grant.retained(in: selection) else { continue }
            if grant.contentOnly == true && !contentFolders.contains(grant.path) { continue }
            guard let volume = volumes.first(where: { $0.id == grant.location.id }) else { continue }
            let path = volume.path + grant.location.suffix
            guard !effective.exclusions.contains(where: { FilePath.contains(path: path, in: $0) }),
                !aliases.contains(where: {
                    $0.path != volume.path && FilePath.contains(path: $0.path, in: volume.path)
                        && FilePath.contains(path: path, in: $0.path)
                })
            else { continue }
            // Do not open a saved path to find out whether TCC would prompt.
            guard !isNetwork(path), fullDiskAccess || authorized(grant, path),
                let verified = grant.resolve(on: volume, system: system)
            else {
                if !grant.manual { availability.inactive.append(path + " — Choose Allow Indexing again") }
                continue
            }
            if grant.contentOnly == true {
                bodyAccess[verified] = grant.inode
            } else {
                allowed[verified] = grant.inode
            }
        }
        effective.grants = []
        // An authorization for a subdirectory never promotes the enclosing disk.
        let automatic = volumes.filter { !$0.removable || fullDiskAccess || allowed[$0.path] != nil }
        availability.drives = volumes.filter { volume in
            volume.removable && !fullDiskAccess && allowed[volume.path] == nil
                && (selection.automaticLocalVolumes
                    || selectedRoots.contains { root in
                        FilePath.contains(path: root, in: volume.path)
                            && bodyAccess[root] == nil
                            && !allowed.keys.contains { FilePath.contains(path: root, in: $0) && FilePath.contains(path: $0, in: volume.path) }
                            && !effective.exclusions.contains { FilePath.contains(path: root, in: $0) }
                    })
                && !effective.exclusions.contains { FilePath.contains(path: volume.path, in: $0) }
        }.map(\.path)
        let authorizedSelections = selectedRoots.filter { path in
            if selection.grants.contains(where: { grant in
                grant.manual && grant.contentOnly != true
                    && volumes.contains { $0.id == grant.location.id && $0.path + grant.location.suffix == path }
            }) && allowed[path] == nil {
                return false
            }
            guard
                let disk = volumes.filter({ FilePath.contains(path: path, in: $0.path) })
                    .max(by: { $0.path.count < $1.path.count }), disk.removable, !fullDiskAccess
            else { return true }
            return allowed.keys.contains { FilePath.contains(path: path, in: $0) && FilePath.contains(path: $0, in: disk.path) }
        }
        effective.contentRoots = selections.compactMap { original, resolved in
            let requiresGrant = selection.grants.contains { $0.contentOnly == true && $0.path == original }
            guard contentFolders.contains(original), let path = resolved,
                bodyAccess[path] != nil || (!requiresGrant && authorizedSelections.contains(path)),
                !isNetwork(path), !effective.exclusions.contains(where: { FilePath.contains(path: path, in: $0) })
            else { return nil }
            // Only Darwin's temporary directory aliases may change spelling.
            // A bound selection can also move with its identified volume.
            let expected =
                locations[original].flatMap { location in
                    volumes.first { $0.id == location.id }.map { $0.path + location.suffix }
                } ?? ContentScanner.physicalPath(original)
            var info = stat()
            guard expected == path,
                fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                info.st_mode & S_IFMT == S_IFDIR, info.st_flags & dataless == 0
            else { return nil }
            return path
        }
        let manual = filenameSelections.compactMap { $0.resolved }.filter { authorizedSelections.contains($0) }
        let named = Set(
            manual
                + Array(allowed.keys) + (selection.automaticLocalVolumes ? automatic.map(\.path) : []))
        let candidates = named.union(effective.contentRoots)
        for path in candidates {
            var info = stat()
            guard (manual.contains(path) || !isNetwork(path)), !effective.exclusions.contains(where: { FilePath.contains(path: path, in: $0) }),
                lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_flags & dataless == 0,
                access(path, R_OK | X_OK) == 0
            else { continue }
            devices[path] = info.st_dev
        }
        for (original, resolved) in selections {
            let reason: String
            if let path = resolved {
                if effective.exclusions.contains(where: { FilePath.contains(path: path, in: $0) }) {
                    reason = "Excluded"
                } else if contentFolders.contains(original) && !effective.contentRoots.contains(path) {
                    reason = "Choose Add Content Folder again"
                } else if selection.roots.contains(original) && !authorizedSelections.contains(path) {
                    reason = "Choose Allow Indexing for this folder"
                } else if devices[path] == nil {
                    reason = "Folder missing or unreadable"
                } else {
                    continue
                }
            } else {
                reason = "Drive disconnected or identity unavailable"
            }
            availability.inactive.append(original + " — " + reason)
        }
        // An explicitly picked subfolder inside a protected tree is its own starting point.
        // Never open its protected parent just to reach it.
        let sensitive = ["Desktop", "Documents", "Downloads", "Library", ".Trash", "Pictures", "Movies", "Music"]
            .map { home + "/" + $0 }
        let protected = fullDiskAccess ? [] : sensitive
        // A selected provider inside Library must remain reachable even when
        // the automatic home walk skips CloudStorage or Mobile Documents.
        let separate = fullDiskAccess ? [home + "/Library"] : sensitive
        let protectedRoots = (manual + Array(allowed.keys)).filter { path in
            separate.contains { FilePath.contains(path: path, in: $0) }
                && !manual.contains { $0 != path && FilePath.contains(path: path, in: $0) }
        }
        // Split a protected body selection only where the filename walk
        // cannot already reach it through a selected or authorized ancestor.
        let protectedBodies = effective.contentRoots.filter { path in
            !named.contains(path) && separate.contains { FilePath.contains(path: path, in: $0) }
                && !manual.contains { FilePath.contains(path: path, in: $0) }
                && !protectedRoots.contains { FilePath.contains(path: path, in: $0) }
        }
        let nestedMounts = mounts.filter { mount in
            devices.keys.contains { $0 != mount && FilePath.contains(path: mount, in: $0) }
        }
        // Keep only intersecting identities and boundaries in the persisted policy.
        func relevant(_ volume: LocalVolume) -> Bool {
            devices.keys.contains { FilePath.contains(path: $0, in: volume.path) || FilePath.contains(path: volume.path, in: $0) }
        }
        // Keep a filename selection nested inside a body-only tree independently searchable.
        let physical = nestedMounts + aliases.filter(relevant).map(\.path)
        let nestedNames = named.filter { path in
            devices[path] != nil
                && effective.contentRoots.contains { parent in
                    parent != path && !named.contains(parent) && FilePath.contains(path: path, in: parent)
                        && devices[parent] == devices[path]
                        && !physical.contains {
                            $0 != parent && FilePath.contains(path: $0, in: parent) && FilePath.contains(path: path, in: $0)
                        }
                }
        }
        // This is a table split inside existing consent, never a new saved choice.
        if !nestedNames.isEmpty {
            effective.contentRoots = Array(Set(effective.contentRoots).union(nestedNames)).sorted()
        }
        let boundaries = physical + protectedRoots + protectedBodies + Array(nestedNames)
        func owner(_ path: String) -> String? {
            boundaries.filter { FilePath.contains(path: path, in: $0) }.max { $0.count < $1.count }
        }
        effective.roots = devices.keys.filter { path in
            !devices.keys.contains { other in
                other != path && devices[path] == devices[other] && owner(path) == owner(other) && FilePath.contains(path: path, in: other)
            }
        }.sorted()
        // Keep inode checks and bookmark leases for both kinds of access.
        // Only filename grants participate in automatic or named roots above.
        allowed.merge(bodyAccess) { filename, _ in filename }
        effective.policy = LocalIndexPolicy(
            volumes: volumes.filter(relevant), manual: manual, allowed: allowed, devices: devices, boundaries: boundaries.sorted(), home: home,
            protected: protected)
        let bodyOnly = effective.roots.filter { !named.contains($0) }
        if !bodyOnly.isEmpty { effective.policy?.contentOnly = bodyOnly }
        return effective
    }

    // A folder can be replaced without a mount notification. Check the physical
    // directory before a watcher update or query can reuse its authorization.
    func stillAccessible(_ root: String) -> Bool {
        guard let inode = allowed[root] else { return true }
        var info = stat()
        return lstat(root, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_dev == devices[root] && UInt64(info.st_ino) == inode
            && info.st_flags & Self.dataless == 0 && access(root, R_OK | X_OK) == 0
    }

    func isManual(_ path: String) -> Bool {
        manual.contains { FilePath.contains(path: path, in: $0) && !crossesMount(path, from: $0) }
    }

    func crossesMount(_ path: String, from root: String) -> Bool {
        boundaries.contains { $0 != root && FilePath.contains(path: $0, in: root) && FilePath.contains(path: path, in: $0) }
    }

    func owner(_ path: String, roots: [String]) -> String? {
        roots.first { FilePath.contains(path: path, in: $0) && !crossesMount(path, from: $0) }
    }

    // A missing protected folder contributes no results. Permission errors and
    // symlinks are not evidence of absence. Never enumerate the folder here.
    static func absent(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    func uncoveredFolders(below scope: String, config: IndexConfiguration, absent: (String) -> Bool) -> [String]? {
        func uncovered(_ path: String) -> Bool {
            // Intentional omissions (including the default Trash filter) have
            // the same semantics here as they do within a single table.
            path != scope && FilePath.contains(path: path, in: scope) && (!config.roots.contains(path) || contentOnly?.contains(path) == true)
                && !config.inSystemFolder(path)
                && !config.exclusions.contains { FilePath.contains(path: path, in: $0) }
        }
        // A missing mount table still requires a full fallback. Protected
        // children can instead be searched explicitly alongside the index.
        let gaps = protected.filter { uncovered($0) && !isManual($0) && !absent($0) }
        for boundary in boundaries where uncovered(boundary) {
            if contentOnly?.contains(boundary) == true,
                gaps.contains(where: { FilePath.contains(path: boundary, in: $0) })
            {
                continue
            }
            return nil
        }
        return gaps
    }

    func skip(_ path: String) -> Bool {
        // Explicit choices retain the existing system-folder filters and placeholder checks.
        if isManual(path) { return false }
        if FilePath.contains(path: path, in: home),
            let sensitive = protected.first(where: { FilePath.contains(path: path, in: $0) }),
            !allowed.keys.contains(where: { FilePath.contains(path: $0, in: sensitive) && FilePath.contains(path: path, in: $0) })
        {
            return true
        }
        // Check complete components for both leaf events and full walks. Avoid
        // allocating an array of every ancestor on every automatic entry.
        var library = false
        let bytes = path.utf8
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: 47) ?? bytes.endIndex
            let component = path[start..<end]
            if library && (component == "CloudStorage" || component == "Mobile Documents") { return true }
            if Self.churn.contains(component) { return true }
            library = component == "Library"
            if end == bytes.endIndex { break }
            start = bytes.index(after: end)
        }
        return false
    }

    private static let churn: Set<Substring> = [
        ".Trashes", ".Spotlight-V100", ".fseventsd", ".TemporaryItems", "Backups.backupdb", ".DocumentRevisions-V100", ".MobileBackups", ".vol",
    ]
}

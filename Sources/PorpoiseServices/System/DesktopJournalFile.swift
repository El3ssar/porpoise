import Darwin
import Foundation

/// UserDefaults can acknowledge a sequence of writes before its plist catches up.
/// The parent and its sentinel use this file under the same desktop.lock. Reopen
/// it for every acquisition, including after another process restored the desktop.
final class DesktopJournalFile {
    static let consent = "desktopRequiresConsent"
    let legacyConsent: Any?
    private let directory: URL
    private let url: URL
    private let domain: String
    private var persisted: Data?
    private(set) var values: [String: Any] = [:]
    private static let limit = 1024 * 1024

    init(directory: URL, domain: String, legacyConsent: Any? = nil) {
        self.legacyConsent = legacyConsent
        self.directory = directory
        self.domain = domain
        url = directory.appendingPathComponent("desktop-recovery.plist")
    }

    private func contents() throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_nlink == 1, info.st_size > 0, info.st_size <= Self.limit,
            let data = try handle.read(upToCount: Self.limit + 1), data.count == info.st_size
        else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private func decode(_ data: Data) throws -> [String: Any] {
        guard let record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            record.count == (legacyConsent == nil ? 2 : 3),
            DesktopRecoveryStore.equal(legacyConsent, record["legacyConsent"]), record["domain"] as? String == domain,
            let entries = record["journal"] as? [String: Any],
            Set(entries.keys).isSubset(of: DesktopSystemSettings.Engine.journalKeys)
        else { throw CocoaError(.fileReadCorruptFile) }
        return entries
    }

    func load() throws {
        let data = try contents()
        if let legacyConsent, CFGetTypeID(legacyConsent as CFTypeRef) != CFBooleanGetTypeID() {
            throw CocoaError(.fileReadCorruptFile)
        }
        values = try data.map(decode) ?? [:]
        if data == nil { values[Self.consent] = legacyConsent }
        persisted = data
    }

    func write(_ key: String, _ value: Any?) { values[key] = value }

    func synchronize() -> Bool {
        let temp = directory.appendingPathComponent(".desktop-" + UUID().uuidString)
        do {
            var record: [String: Any] = ["domain": domain, "journal": values]
            record["legacyConsent"] = legacyConsent
            let data = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
            guard data.count <= Self.limit, try contents() == persisted else { return false }
            let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            var renamed = false
            defer { if !renamed { unlink(temp.path) } }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            let folder = open(directory.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { return false }
            defer { close(folder) }
            guard try contents() == persisted, rename(temp.path, url.path) == 0 else { return false }
            renamed = true
            persisted = data
            guard fsync(folder) == 0, let saved = try contents(), saved == data else { return false }
            let verified = try decode(saved)
            guard DesktopRecoveryStore.matchesPersistedJournal(cached: { values[$0] }, persisted: verified) else { return false }
            values = verified
            return true
        } catch { return false }
    }

    var exists: Bool { persisted != nil }
}

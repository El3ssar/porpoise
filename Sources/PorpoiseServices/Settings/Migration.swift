import Foundation

/// One-time import of settings and places from the app's earlier name ("Dolphin", bundle ID org.kde.dolphin-mac).
public enum Migration {
    private static let oldDomain = "org.kde.dolphin-mac"
    private static let doneKey = "migratedFromDolphin"

    private static let settingsKey = "importedDolphinPreferences"

    public static func run() {
        Settings.store.removeObject(forKey: "compare.recents")
        guard !Settings.isTesting else { return }
        let support = Settings.supportFolder
        run(
            from: oldDomain, into: .standard, oldPlaces: support.deletingLastPathComponent().appendingPathComponent("Dolphin/places.json"),
            newPlaces: support.appendingPathComponent("places.json"))
    }

    /// The import itself, between the given domains and files (tests use throwaway ones).
    static func run(from oldDomain: String, into defaults: UserDefaults, oldPlaces old: URL, newPlaces new: URL) {
        guard !defaults.bool(forKey: doneKey) else { return }
        // Settings: copy every key the old app stored, unless already set here.
        if !defaults.bool(forKey: settingsKey) {
            let domain = oldDomain as CFString
            if let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] {
                for key in keys
                where key != doneKey && key != settingsKey && key != "compare.recents" && defaults.object(forKey: key) == nil
                    && !key.hasPrefix("NSWindow Frame")
                {
                    if let value = CFPreferencesCopyAppValue(key as CFString, domain) { defaults.set(value, forKey: key) }
                }
            }
            defaults.set(true, forKey: settingsKey)
        }
        // Places (places.json).
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: new.path) {
                let info: URLResourceValues
                do { info = try old.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) } catch let error as CocoaError
                    where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
                {
                    defaults.set(true, forKey: doneKey)
                    return
                }
                guard info.isRegularFile == true, info.isSymbolicLink != true else { return }
                let folder = new.deletingLastPathComponent()
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let staged = folder.appendingPathComponent(".places-" + UUID().uuidString)
                defer { try? fm.removeItem(at: staged) }
                try fm.copyItem(at: old, to: staged)
                // Publish only a complete file and never replace a destination created concurrently.
                try fm.linkItem(at: staged, to: new)
            }
        } catch {
            return  // Leave the migration eligible for a retry at the next launch.
        }
        defaults.set(true, forKey: doneKey)
    }
}

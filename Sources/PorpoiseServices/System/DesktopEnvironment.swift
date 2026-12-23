import CoreFoundation
import CryptoKit
import Foundation

/// The macOS desktop preferences Desktop Mode reads and changes: the system's own (CoreFoundation preferences), or a UI
/// test's JSON stand-in. These keys are not a public configuration API: unrecognized values fail closed.
public final class DesktopPreferences: @unchecked Sendable {
    public static let finder = "com.apple.finder"
    public static let windowManager = "com.apple.WindowManager"

    private let reader: (_ domain: String, _ key: String) -> Any?
    private let writer: (_ domain: String, _ key: String, _ value: Any?) -> Void
    private let synchronizer: () -> Bool
    private let finderRelauncher: () -> Void

    public init(
        read: @escaping (_ domain: String, _ key: String) -> Any?, write: @escaping (_ domain: String, _ key: String, _ value: Any?) -> Void,
        synchronize: @escaping () -> Bool = { true }, relaunchFinder: @escaping () -> Void = {}
    ) {
        reader = read
        writer = write
        synchronizer = synchronize
        finderRelauncher = relaunchFinder
    }

    /// Finder reads CreateDesktop only as it starts; macOS starts it again at once.
    public func relaunchFinder() { finderRelauncher() }

    public func read(_ domain: String, _ key: String) -> Any? { reader(domain, key) }
    /// nil removes the key, so macOS uses its default again.
    public func write(_ domain: String, _ key: String, _ value: Any?) { writer(domain, key, value) }
    /// Writes reach the owning process (Window Manager applies them at once) and later reads see other processes' writes.
    @discardableResult public func synchronize() -> Bool { synchronizer() }

    public static let system = DesktopPreferences(
        read: { CFPreferencesCopyAppValue($1 as CFString, $0 as CFString) },
        write: { CFPreferencesSetAppValue($1 as CFString, $2.map { $0 as CFPropertyList }, $0 as CFString) },
        synchronize: { [finder, windowManager].allSatisfy { CFPreferencesAppSynchronize($0 as CFString) } },
        relaunchFinder: {
            let killall = Process()
            killall.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            killall.arguments = ["Finder"]
            do { try killall.run() } catch { return }
            killall.waitUntilExit()
        })

    /// A UI test's synthetic domains, read and written in place. It needs the folder standing in for the Desktop too.
    static func fixture(at path: String, desktopDirectory: String?) -> DesktopPreferences? {
        guard let desktopDirectory, !desktopDirectory.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        func load() -> [String: [String: Any]]? {
            (try? Data(contentsOf: url)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: [String: Any]] }
        }
        guard load() != nil else { return nil }
        return DesktopPreferences(
            read: { load()?[$0]?[$1] },
            write: { domain, key, value in
                guard var domains = load() else { return }
                domains[domain, default: [:]][key] = value
                if let data = try? JSONSerialization.data(withJSONObject: domains) { try? data.write(to: url, options: .atomic) }
            },
            synchronize: { load() != nil })
    }

    /// UI acceptance uses its synthetic domains; it never reads or changes Finder or Window Manager. Generic test hosts get
    /// none at all. The attended prototype uses the real system.
    public static func current() -> DesktopPreferences? {
        if let path = TestEnvironment.desktopEnvironment.value() {
            return fixture(at: path, desktopDirectory: TestEnvironment.desktopDirectory.value())
        }
        guard !Settings.isTesting || Bundle.main.bundleIdentifier == "app.porpoise.DesktopPrototype" else { return nil }
        return system
    }

    /// A preference as a flag: missing → `fallback`; anything but 0 or 1 → nil (unrecognized).
    public func flag(_ domain: String, _ key: String, default fallback: Bool) -> Bool? {
        guard let value = read(domain, key) else { return fallback }
        guard let number = value as? NSNumber, number.doubleValue == 0 || number.doubleValue == 1 else { return nil }
        return number.boolValue
    }
}

/// Desktop Mode's preflight: whether Finder's desktop items and widgets are out of Porpoise's way. Porpoise hides them
/// itself (`DesktopSystemSettings`); this reports what is still in the way. Stage Manager and the wallpaper click are the
/// user's to choose: Porpoise's desktop works with either.
public struct DesktopEnvironment: Equatable, Sendable {
    public enum Conflict: String, Sendable {
        case finderItems, finderStageItems, widgets, stageWidgets, unreadable

        public var instruction: String {
            switch self {
            case .finderItems: "Turn off Show items → On Desktop."
            case .finderStageItems: "Turn off Show items → In Stage Manager."
            case .widgets: "Turn off Show widgets → On Desktop."
            case .stageWidgets: "Turn off Show widgets → In Stage Manager."
            case .unreadable: "Desktop settings could not be verified. Keep the macOS desktop until they can be checked."
            }
        }
    }

    public let conflicts: [Conflict]
    public var isReady: Bool { conflicts.isEmpty }
    public static let ready = Self(conflicts: [])

    public init(conflicts: [Conflict]) { self.conflicts = conflicts }

    /// Missing values use the system defaults: Finder items and widgets shown.
    public static func inspect(read: @escaping (_ domain: String, _ key: String) -> Any?) -> Self {
        inspect(DesktopPreferences(read: read, write: { _, _, _ in }))
    }

    public static func inspect(_ preferences: DesktopPreferences) -> Self {
        let wm = DesktopPreferences.windowManager
        var conflicts: [Conflict] = []
        var unreadable = false
        func flag(_ domain: String, _ key: String, default fallback: Bool) -> Bool? {
            let value = preferences.flag(domain, key, default: fallback)
            if value == nil { unreadable = true }
            return value
        }
        let finder = flag(DesktopPreferences.finder, "CreateDesktop", default: true)
        let desktopHidden = flag(wm, "StandardHideDesktopIcons", default: false)
        let stageHidden = flag(wm, "HideDesktop", default: false)
        if finder != false {
            if desktopHidden == false { conflicts.append(.finderItems) }
            if stageHidden == false { conflicts.append(.finderStageItems) }
        }
        if flag(wm, "StandardHideWidgets", default: false) == false { conflicts.append(.widgets) }
        if flag(wm, "StageManagerHideWidgets", default: false) == false { conflicts.append(.stageWidgets) }
        if unreadable { conflicts.append(.unreadable) }
        return Self(conflicts: conflicts)
    }

    public static func current() -> Self {
        guard let preferences = DesktopPreferences.current(), preferences.synchronize() else { return Self(conflicts: [.unreadable]) }
        return inspect(preferences)
    }

    static func fixture(at path: String, desktopDirectory: String?) -> Self {
        DesktopPreferences.fixture(at: path, desktopDirectory: desktopDirectory).map(inspect) ?? Self(conflicts: [.unreadable])
    }

    /// Whether a click on empty desktop space reveals the desktop, as macOS does for a wallpaper click: "Always", or
    /// "Only in Stage Manager" while Stage Manager is on.
    public static func clickRevealsDesktop(_ preferences: DesktopPreferences) -> Bool {
        let wm = DesktopPreferences.windowManager
        return preferences.flag(wm, "EnableStandardClickToShowDesktop", default: true) == true
            || preferences.flag(wm, "GloballyEnabled", default: false) == true
    }

    /// Existing FSEvents infrastructure watches these preferences, including per-host overrides. No idle polling.
    public static func isPreferenceChange(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == "Preferences" || name == "ByHost" || name.hasPrefix("com.apple.finder.")
            || name.hasPrefix("com.apple.WindowManager.")
    }
}

/// The macOS settings Desktop Mode changes for the user, so only Porpoise's icons show. Finder's desktop is turned off
/// (`CreateDesktop`, Finder restarts once): only hiding its items isn't enough, because macOS shows hidden desktop items
/// whenever the desktop is revealed. Its items and widgets are also hidden in both desktop modes, in case Finder's
/// desktop stays. Turning Desktop Mode off, or quitting, puts back what the user had. The originals are kept in
/// Porpoise's own defaults until then, so a crash still restores them at the next launch.
public struct DesktopSystemSettings {
    /// The Window Manager keys Desktop Mode sets to true. The two item keys don't matter while Finder's desktop is off.
    public static let hiddenKeys = ["StandardHideDesktopIcons", "HideDesktop", "StandardHideWidgets", "StageManagerHideWidgets"]
    private static let itemKeys: Set<String> = ["StandardHideDesktopIcons", "HideDesktop"]
    public static let savedKey = "desktopModeReplacedSettings"
    /// Finder's own switch for its desktop, recorded with the Window Manager keys.
    public static let finderKey = "CreateDesktop"
    /// The process that last applied them: a watcher restores only for the process it watches (`restore(onlyFor:)`).
    public static let ownerKey = "desktopModeReplacedSettingsOwner"
    public static let activationKey = "desktopModeActivation"

    public let preferences: DesktopPreferences
    public let store: UserDefaults

    public init(preferences: DesktopPreferences, store: UserDefaults) {
        self.preferences = preferences
        self.store = store
    }

    public static func current() -> Self? {
        DesktopPreferences.current().map { Self(preferences: $0, store: Settings.store) }
    }

    /// What Desktop Mode changed and the value each had before (an empty entry: the key wasn't set).
    public var saved: [String: [String: Any]] {
        let journal = DesktopRecoveryStore.live(store)
        guard journal.acquire() else { return [:] }
        defer { journal.release() }
        return journal.read(Self.savedKey) as? [String: [String: Any]] ?? [:]
    }

    /// Direct callers can supply private preferences. Live mutation requires the monitored controller.
    public func apply(owner: Int32 = getpid()) {
        guard preferences !== DesktopPreferences.system else { return }
        let journal = DesktopRecoveryStore.live(store)
        guard journal.acquire() else { return }
        defer { journal.release() }
        _ = Engine(preferences, journal).apply(owner, UUID(), fresh: true, ready: { true })
    }

    public func restore(onlyFor owner: Int32? = nil, activation: UUID? = nil) {
        _ = attemptRestore(onlyFor: owner, activation: activation)
    }

    /// The child can retry contention or a transient preference failure. A superseded
    /// child has no work left, and must never retry against a different activation.
    public func attemptRestore(onlyFor owner: Int32?, activation: UUID?) -> Bool {
        let journal = DesktopRecoveryStore.live(store)
        guard journal.acquire() else { return false }
        defer { journal.release() }
        let engine = Engine(preferences, journal)
        guard engine.matches(owner, activation) else { return true }
        return engine.restore()
    }

    final class Engine {
        typealias Entries = [String: [String: Bool]]
        let p: DesktopPreferences
        let j: DesktopRecoveryStore
        // The separate encoding is immutable across adoption. The owner and legacy dictionary
        // can be torn independently without making their values the source of a rollback.
        let backup = "desktopFirstOriginals"
        let integrity = "desktopFirstOriginalsSHA256"
        let baseline = "desktopVisibilityBaseline"
        static let preparing = "desktopPreparingActivation"
        let retiring = "desktopRestorationVerified"
        let pause = "desktopRequiresConsent"
        static let pendingKey = "desktopPendingSetting"
        static let completed = "desktopCompletedSettings"
        static let restoring = "desktopRestoringSetting"
        static let retired = "desktopRetiredSettings"
        static let origin = "desktopCompletionOrigin"
        static func binding(_ key: String) -> String { "desktopCompletionActivation." + key }
        static let journalKeys =
            [
                savedKey, ownerKey, activationKey, "desktopFirstOriginals", "desktopFirstOriginalsSHA256",
                "desktopVisibilityBaseline", "desktopRestorationVerified", "desktopRequiresConsent", preparing,
                pendingKey, completed, restoring, retired, origin,
            ] + (hiddenKeys + [finderKey]).map(binding)

        typealias Ambiguity = DesktopRecoveryController.Ambiguity
        typealias Resolution = DesktopRecoveryController.Resolution
        private(set) var ambiguity: Ambiguity?
        private var review: [String: Any] = [:]
        private var sentHide: String?
        private var notSent: String?
        private var liveRestore: (activation: String, key: String, verified: Bool)?
        private var liveAttempt: UUID?

        private func save(_ key: String, _ value: Any?) -> Bool {
            j.write(key, value)
            return j.synchronize() && DesktopRecoveryStore.equal(j.read(key), value)
        }

        private func requireConsent() -> Bool {
            if DesktopRecoveryStore.equal(j.read(pause), true) { return true }
            return save(pause, true)
        }

        private var completed: [String] { j.read(Self.completed) as? [String] ?? [] }
        private var origin: String? { j.read(Self.origin) as? String }
        private var activation: String? { j.read(activationKey) as? String }
        private var disputed: String? { j.read(Self.pendingKey) as? String }

        private func confirmed(_ key: String) -> Bool {
            guard completed.contains(key), let origin, UUID(uuidString: origin)?.uuidString == origin else { return false }
            return j.read(Self.binding(key)) as? String == origin
        }

        var needsRecovery: Bool {
            if preparingInitialSave || restorationVerified || j.read(Self.pendingKey) != nil || j.read(Self.restoring) != nil
                || j.read(Self.retired) != nil
            {
                return true
            }
            guard pending else { return false }
            guard let entries = originals(), origin != nil else { return true }
            return !entries.keys.allSatisfy(confirmed)
        }

        private func ask(_ key: String, original: Bool?, current: Bool?, restoring: Bool) -> Bool {
            guard requireConsent() else { return false }
            review = Dictionary(
                uniqueKeysWithValues: Self.journalKeys.compactMap { name in
                    j.read(name).map { (name, $0) }
                })
            ambiguity = Ambiguity(key: key, original: original, current: current, restoring: restoring)
            return false
        }

        func consume(_ proposal: Ambiguity) -> [String: Any]? {
            guard proposal == ambiguity else { return nil }
            ambiguity = nil
            defer { review = [:] }
            return review
        }

        func valid(_ proposal: Ambiguity, evidence: [String: Any]) -> Bool {
            guard DesktopRecoveryStore.matchesPersistedJournal(cached: j.read, persisted: evidence),
                let current = snapshot()
            else { return false }
            return current[proposal.key] == proposal.current
        }

        let keys = hiddenKeys + [finderKey]
        init(_ preferences: DesktopPreferences, _ journal: DesktopRecoveryStore) {
            p = preferences
            j = journal
        }

        private func processID(_ raw: Any?) -> Int32? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                ["s", "i", "l", "q"].contains(String(cString: number.objCType)),
                let pid = Int32(exactly: number.int64Value), pid > 0
            else { return nil }
            return pid
        }

        private func dictionary(_ raw: Any?, legacy: Bool = false) -> Entries? {
            guard let saved = raw as? [String: [String: Any]] else { return nil }
            var entries = Entries()
            for (key, entry) in saved {
                guard keys.contains(key) else { return nil }
                if entry.isEmpty { entries[key] = [:]; continue }
                guard entry.count == 1, let value = entry["value"] as? NSNumber,
                    (CFGetTypeID(value) == CFBooleanGetTypeID() || (legacy && (value.doubleValue == 0 || value.doubleValue == 1))),
                    value.boolValue == (key == finderKey)
                else { return nil }
                entries[key] = ["value": value.boolValue]
            }
            return entries
        }

        // A damaged saved dictionary must not hide a still-running owner.
        var ownerPID: Int32? { processID(j.read(ownerKey)) }

        private var ownership: (pid: Int32?, activation: String?, saved: Entries?) {
            (ownerPID, j.read(activationKey) as? String, dictionary(j.read(savedKey)))
        }

        // The parent can repair its own damaged dictionary using verified first
        // originals. A child additionally needs the full, intact saved record.
        func owns(_ pid: Int32, _ activation: UUID) -> Bool {
            let record = ownership
            return record.pid == pid && record.activation == activation.uuidString
        }

        struct RecoveryIdentity: Equatable {
            let pid: Int32
            let activation: UUID
            let digest: Data
        }

        // Trusted recovery can identify an abandoned activation from either
        // digest-verified copy. Sentinels still require matches() below.
        var recoveryIdentity: RecoveryIdentity? {
            guard let pid = ownerPID, let raw = j.read(activationKey) as? String,
                let id = UUID(uuidString: raw), raw == id.uuidString,
                let digest = j.read(integrity) as? Data, originals() != nil
            else { return nil }
            return RecoveryIdentity(pid: pid, activation: id, digest: digest)
        }

        var hasValidOwner: Bool { recoveryIdentity != nil }

        func matches(_ pid: Int32?, _ activation: UUID?) -> Bool {
            let record = ownership
            if pid == nil && activation == nil { return true }
            guard let pid, let activation, record.pid == pid, record.activation == activation.uuidString,
                let saved = record.saved, let digest = j.read(integrity) as? Data,
                let data = encode(saved), Data(SHA256.hash(data: data)) == digest
            else { return false }
            return true
        }

        private var evidenceKeys: [String] { Self.journalKeys.filter { $0 != pause && $0 != retiring } }

        var preparingInitialSave: Bool { j.read(Self.preparing) != nil }

        var pending: Bool { (evidenceKeys + [retiring]).contains { j.read($0) != nil } }

        var restorationVerified: Bool {
            guard let marker = j.read(retiring) as? NSNumber else { return false }
            return CFGetTypeID(marker) == CFBooleanGetTypeID() && marker.boolValue
        }

        private func encode(_ entries: Entries) -> Data? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode(entries)
        }

        func originals() -> Entries? {
            // Validate each representation independently. A torn adoption may replace the
            // dictionary, and even valid JSON can lose keys or change an explicit original.
            if let raw = j.read(integrity) {
                guard let digest = raw as? Data else { return nil }
                if let data = j.read(backup) as? Data, Data(SHA256.hash(data: data)) == digest,
                    let decoded = try? JSONDecoder().decode(Entries.self, from: data),
                    let entries = dictionary(decoded), encode(entries) == data
                {
                    return entries
                }
                guard let saved = dictionary(j.read(savedKey)), let data = encode(saved),
                    Data(SHA256.hash(data: data)) == digest
                else { return nil }
                return saved
            }
            return legacyOriginals()
        }

        func legacyOriginals() -> Entries? {
            guard j.read(integrity) == nil, j.read(backup) == nil, j.read(activationKey) == nil,
                j.read(baseline) == nil, origin == nil, ownerPID != nil
            else { return nil }
            return dictionary(j.read(savedKey), legacy: true)
        }

        func domain(_ key: String) -> String { key == finderKey ? DesktopPreferences.finder : DesktopPreferences.windowManager }
        func snapshot() -> [String: Bool]? {
            guard p.synchronize() else { return nil }
            var values = [String: Bool]()
            for key in keys {
                guard let raw = p.read(domain(key), key) else { continue }
                guard let n = raw as? NSNumber, n.doubleValue == 0 || n.doubleValue == 1 else { return nil }
                values[key] = n.boolValue
            }
            return values
        }

        // A legacy journal has no activation. Scope its progress to the owner
        // and exact ordered, typed originals without minting sentinel authority.
        private func legacyProgressID(_ entries: [String: [String: Any]]) -> String {
            let fields = keys.map { key -> String in
                guard let entry = entries[key] else { return "untouched" }
                guard let value = entry["value"] as? NSNumber else { return "absent" }
                let kind = CFGetTypeID(value) == CFBooleanGetTypeID() ? "b" : (CFNumberIsFloatType(value) ? "f" : "i")
                return kind + (value.boolValue ? "1" : "0")
            }
            return "legacy:\(ownerPID ?? 0):" + fields.joined(separator: ",")
        }

        func write(_ key: String, _ value: Bool?, original: NSNumber? = nil, legacyRestore: Bool = false) -> Bool {
            if let original { p.write(domain(key), key, original) } else { p.write(domain(key), key, value) }
            guard p.synchronize() else { return false }
            let actual = p.read(domain(key), key)
            if legacyRestore, let unchanged = actual as? NSNumber,
                unchanged.doubleValue == (key == finderKey ? 0 : 1)
            {
                // A synchronized refusal leaves the original legacy obligation
                // intact. A failed sync or invalid read retains the intent instead.
                _ = save(Self.restoring, nil)
                return false
            }
            if let value {
                guard let number = actual as? NSNumber, number.doubleValue == (value ? 1 : 0) else { return false }
                if let original, CFGetTypeID(original) == CFNumberGetTypeID() {
                    guard CFGetTypeID(number) == CFNumberGetTypeID(),
                        CFNumberIsFloatType(number) == CFNumberIsFloatType(original)
                    else { return false }
                }
            } else if actual != nil {
                return false
            }
            if key == finderKey { p.relaunchFinder() }
            return true
        }

        private func matchesBaseline(_ values: [String: Bool]) -> Bool {
            guard let raw = j.read(baseline) as? [String: NSNumber],
                raw.values.allSatisfy({ CFGetTypeID($0) == CFBooleanGetTypeID() })
            else { return false }
            return raw.mapValues { $0.boolValue } == values
        }

        func unchanged() -> Bool {
            guard let values = snapshot(), let entries = originals() else { return false }
            return matchesBaseline(values) && entries.keys.allSatisfy { values[$0] == ($0 != finderKey) } && values[finderKey] == false
                && hiddenKeys.suffix(2).allSatisfy { values[$0] == true }
        }

        struct InterruptedSave {
            let pid: Int32
            let retainedActivation: UUID?
            let digest: Data
            let baseline: [String: Bool]
            let preparation: UUID?
            var adopting: Bool { preparation == nil }
        }

        func matchesInterruptedSave(_ save: InterruptedSave) -> Bool {
            guard ownerPID == save.pid else { return false }
            if let preparation = save.preparation {
                // Cleanup needs only this attempt's identity. Any of the
                // original, digest and baseline writes may have been lost.
                guard j.read(Self.preparing) as? String == preparation.uuidString else { return false }
            } else {
                guard !preparingInitialSave, j.read(integrity) as? Data == save.digest,
                    originals() != nil, matchesBaseline(save.baseline)
                else { return false }
            }
            let raw = j.read(activationKey)
            if let retained = save.retainedActivation {
                return raw as? String == retained.uuidString
            }
            return raw == nil
        }

        func apply(
            _ pid: Int32, _ id: UUID, fresh: Bool,
            interruptedSave: (InterruptedSave) -> Void = { _ in }, ready: () -> Bool
        ) -> Bool {
            _ = matches(nil, nil)
            sentHide = nil
            notSent = nil
            liveRestore = nil
            liveAttempt = id
            guard pid > 0, fresh || j.read(pause) as? Bool != true else { return false }
            // Never adopt a retiring journal, even if its remaining originals
            // and baseline still match. A new owner must start without a marker.
            if restorationVerified {
                _ = clearVerified()
                return false
            }
            if preparingInitialSave {
                _ = retireJournal()
                return false
            }
            guard let values = snapshot() else { return false }
            var entries = Entries()
            let adopting = pending
            let predecessor = adopting ? recoveryIdentity : nil
            if adopting {
                guard !needsRecovery, j.read(activationKey) != nil, let prior = originals(), unchanged() else {
                    _ = restore()
                    return false
                }
                entries = prior
            }
            for key in keys where values[key] != (key != finderKey) {
                if values[finderKey] == false && itemKeys.contains(key) { continue }
                entries[key] = values[key].map { ["value": $0] } ?? [:]
            }
            guard let originalData = encode(entries), ready() else { return false }
            let digest = Data(SHA256.hash(data: originalData))
            if adopting {
                guard j.read(integrity) as? Data == digest else { return false }
            } else {
                // Persist the cleanup-only phase before even a prefix of the
                // new journal can reach disk. Adoption already owns changes.
                j.write(Self.preparing, id.uuidString)
                guard j.synchronize(), j.read(Self.preparing) as? String == id.uuidString else { return false }
                j.write(integrity, digest)
                j.write(Self.origin, id.uuidString)
            }
            var intended = values
            for key in entries.keys { intended[key] = key != finderKey }
            j.write(baseline, intended)
            if j.read(backup) as? Data != originalData { j.write(backup, originalData) }
            j.write(savedKey, entries)
            j.write(ownerKey, Int(pid))
            j.write(activationKey, id.uuidString)
            j.write(pause, false)
            guard j.synchronize(), adopting || origin == id.uuidString, matchesBaseline(intended), matches(pid, id),
                j.read(backup) as? Data == originalData, originals() == entries,
                j.read(savedKey) as? Entries == entries, j.read(pause) as? Bool == false
            else {
                // A failed transfer can leave an already hidden desktop under the new
                // identity. Roll it back under this same lock before releasing protection.
                if adopting { _ = restore() }
                // Capture only the exact pair left by this attempt. A full
                // initial save can commit despite reporting failure, but it
                // still precedes every preference write.
                guard let recordedPID = ownerPID else { return false }
                let raw = j.read(activationKey)
                let retained: UUID?
                if recordedPID != pid {
                    // The owner write was dropped. Our fresh UUID and the
                    // verified predecessor bind the other half of the transfer.
                    guard let predecessor, recordedPID == predecessor.pid,
                        predecessor.digest == digest, raw as? String == id.uuidString
                    else { return false }
                    retained = id
                } else if raw == nil {
                    retained = nil
                } else if !adopting, raw as? String == id.uuidString {
                    retained = id
                } else {
                    // A complete adoption uses normal guarded rollback. A
                    // dropped UUID write requires a distinct previous owner.
                    guard let predecessor, predecessor.pid != pid, predecessor.digest == digest,
                        raw as? String == predecessor.activation.uuidString
                    else { return false }
                    retained = predecessor.activation
                }
                let save = InterruptedSave(
                    pid: recordedPID, retainedActivation: retained, digest: digest,
                    baseline: intended, preparation: adopting ? nil : id)
                if matchesInterruptedSave(save) { interruptedSave(save) }
                return false
            }
            if !adopting {
                let targets = keys.filter { entries[$0] != nil }
                for (index, key) in targets.enumerated() {
                    guard ready(), let first = snapshot(), first[key] == values[key] else { _ = restore(); return false }
                    notSent = key
                    guard save(Self.pendingKey, key), ready(), let checked = snapshot(), checked[key] == values[key] else {
                        _ = restore()
                        return false
                    }
                    if index == 0 {
                        guard j.read(Self.preparing) as? String == id.uuidString,
                            save(Self.preparing, nil)
                        else {
                            _ = retireJournal()
                            return false
                        }
                    }
                    guard ready(), let before = snapshot(), before[key] == values[key], ready() else {
                        _ = restore()
                        return false
                    }
                    notSent = nil
                    sentHide = key
                    guard write(key, key != finderKey),
                        save(Self.binding(key), id.uuidString),
                        save(Self.completed, Array(targets.prefix(index + 1))),
                        save(Self.pendingKey, nil)
                    else {
                        _ = restore()
                        return false
                    }
                    sentHide = nil
                }
                if targets.isEmpty && !save(Self.preparing, nil) { _ = retireJournal(); return false }
            }
            guard ready(), unchanged(), ready() else { _ = restore(); return false }
            return true
        }

        // The two preference stores cannot commit together. Separate intent,
        // dispatched change and durable retirement so a later independent choice
        // never acquires the old operation's authority after a restart.
        func restore(decision: (Ambiguity, Resolution)? = nil) -> Bool {
            ambiguity = nil
            review = [:]
            guard pending else { return true }
            if restorationVerified { return clearVerified() }
            if preparingInitialSave {
                guard requireConsent() else { return false }
                return retireJournal()
            }
            guard let entries = originals(), let values = snapshot() else { return false }
            let raw = j.read(savedKey) as? [String: [String: Any]]
            let legacy = j.read(integrity) == nil
            let identity: String
            if legacy {
                guard let raw else { return false }
                identity = legacyProgressID(raw)
            } else {
                // A missing binding cannot turn a damaged modern record into
                // a legacy record or grant write authority to the entire map.
                guard let origin, UUID(uuidString: origin)?.uuidString == origin,
                    let owner = activation ?? self.origin, UUID(uuidString: owner)?.uuidString == owner
                else { return false }
                identity = owner
            }
            let pendingHide = disputed
            let interrupted = (j.read(Self.restoring) as? [String: String]) ?? [:]
            var settled = (j.read(Self.retired) as? [String: String]) ?? [:]
            if j.read(Self.retired) != nil && j.read(Self.retired) as? [String: String] == nil { return false }
            if j.read(Self.restoring) != nil && interrupted.count != 1 { return false }
            guard interrupted.allSatisfy({ entries[$0.key] != nil && $0.value == identity }),
                settled.allSatisfy({ entries[$0.key] != nil && $0.value == identity })
            else { return false }

            let disputedRestore = interrupted.keys.first
            let interruptedHide = pendingHide.flatMap { entries[$0] == nil || confirmed($0) ? nil : $0 }
            let live = liveAttempt?.uuidString == activation
            let knownHide = live ? sentHide : nil
            let unsent = live ? notSent : nil
            let currentDecision = decision?.0
            let unchangedBeforeRestore = !legacy && matchesBaseline(values)
            if !unchangedBeforeRestore || interruptedHide != nil || !interrupted.isEmpty || !settled.isEmpty || needsRecovery {
                guard requireConsent() else { return false }
            }

            var order = keys
            if let key = disputedRestore {
                order.removeAll { $0 == key }
                order.insert(key, at: 0)
            }
            var expected = values
            var unresolved: String?
            for key in order {
                guard let entry = entries[key] else { continue }
                let hidden = key != finderKey
                let original = entry["value"]
                guard let current = snapshot() else { return false }
                if settled[key] == identity {
                    if current[key] != original && !requireConsent() { return false }
                    continue
                }
                let explicitlyDecided = currentDecision?.key == key
                if explicitlyDecided && current[key] != currentDecision?.current { return false }
                let ownRestore = liveRestore?.activation == identity && liveRestore?.key == key
                let knownRestored = ownRestore && liveRestore?.verified == true
                let wasRestoring = key == disputedRestore
                let hiddenNow = current[key] == hidden
                if wasRestoring && hiddenNow && !ownRestore && !explicitlyDecided {
                    return ask(key, original: original, current: current[key], restoring: true)
                }
                if !wasRestoring && interruptedHide == key && hiddenNow && knownHide != key && !explicitlyDecided {
                    if unsent != key { unresolved = key }
                    continue
                }
                let authorized = legacy || confirmed(key) || knownHide == key || wasRestoring || explicitlyDecided || knownRestored
                guard authorized else {
                    // A missing list entry may be a torn save, not an untouched
                    // preference. Keep all originals until each orphaned receipt
                    // has its own informed disposition.
                    if hiddenNow && (completed.contains(key) || j.read(Self.binding(key)) != nil) {
                        unresolved = unresolved ?? key
                    }
                    continue
                }
                let keep = explicitlyDecided && decision?.1 == .keepCurrent
                if hiddenNow && !keep && !knownRestored {
                    liveRestore = (identity, key, false)
                    guard save(Self.restoring, [key: identity]) else {
                        if explicitlyDecided { liveRestore = nil }
                        return false
                    }
                    guard let checked = snapshot() else { return false }
                    if checked[key] == hidden {
                        guard
                            write(
                                key, original, original: legacy ? raw?[key]?["value"] as? NSNumber : nil,
                                legacyRestore: legacy)
                        else {
                            if explicitlyDecided { liveRestore = nil }
                            return false
                        }
                        expected[key] = original
                        liveRestore = (identity, key, true)
                    } else {
                        guard requireConsent() else { return false }
                        expected[key] = checked[key]
                    }
                } else if current[key] != original || !wasRestoring {
                    guard requireConsent() else { return false }
                }
                settled[key] = identity
                guard save(Self.retired, settled) else { return false }
                if j.read(Self.restoring) != nil && !save(Self.restoring, nil) { return false }
                liveRestore = nil
            }
            if let unresolved, let entry = entries[unresolved] {
                return ask(unresolved, original: entry["value"], current: values[unresolved], restoring: false)
            }
            guard let final = snapshot() else { return false }
            if final != expected && !requireConsent() { return false }
            return retireJournal()
        }

        func retireJournal() -> Bool {
            // Persist completion separately. Any prefix of removal or repair
            // can now be finished without repeating a preference mutation.
            j.write(retiring, true)
            guard j.synchronize(), restorationVerified else { return false }
            return clearVerified()
        }

        private func clearVerified() -> Bool {
            let evidence = evidenceKeys.map { ($0, j.read($0)) }
            for (key, _) in evidence { j.write(key, nil) }
            if j.synchronize(), evidence.allSatisfy({ j.read($0.0) == nil }) {
                j.write(retiring, nil)
                return j.synchronize() && !pending
            }
            for (key, value) in evidence where value != nil { j.write(key, value) }
            guard j.synchronize() else { return false }
            for (key, value) in evidence {
                let restored = j.read(key)
                guard DesktopRecoveryStore.equal(value, restored) else { return false }
            }
            return false
        }
    }
}

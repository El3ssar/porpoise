import CoreFoundation
import Darwin
import Foundation

public struct DesktopRecoveryStore {
    let read: (String) -> Any?
    let write: (String, Any?) -> Void
    let synchronize: () -> Bool
    let acquire: () -> Bool
    let release: () -> Void
    // Synthetic stores have no corresponding OS processes.
    fileprivate let ownerGone: ((Int32) -> Bool)?

    public init(
        read: @escaping (String) -> Any?, write: @escaping (String, Any?) -> Void,
        synchronize: @escaping () -> Bool, refresh: @escaping () -> Bool,
        acquire: @escaping () -> Bool, release: @escaping () -> Void,
        ownerGone: ((Int32) -> Bool)? = nil
    ) {
        self.ownerGone = ownerGone
        self.read = read
        self.write = write
        self.synchronize = synchronize
        self.acquire = {
            guard acquire() else { return false }
            guard refresh() else { release(); return false }
            return true
        }
        self.release = release
    }

    static func matchesPersistedJournal(cached: (String) -> Any?, persisted: [String: Any]) -> Bool {
        DesktopSystemSettings.Engine.journalKeys.allSatisfy { equal(cached($0), persisted[$0]) }
    }

    // NSDictionary considers 1, true and 1.0 equal. They do not have the same
    // meaning in a preference record, including inside the originals map.
    static func equal(_ a: Any?, _ b: Any?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        if let n = a as? NSNumber, let m = b as? NSNumber {
            guard CFGetTypeID(n) == CFGetTypeID(m) else { return false }
            if CFGetTypeID(n) == CFNumberGetTypeID(), CFNumberIsFloatType(n) != CFNumberIsFloatType(m) { return false }
            return n.isEqual(to: m)
        }
        if let d = a as? [String: Any], let e = b as? [String: Any] {
            return d.count == e.count && d.allSatisfy { equal($0.value, e[$0.key]) }
        }
        if let x = a as? [Any], let y = b as? [Any] {
            return x.count == y.count && zip(x, y).allSatisfy { equal($0.0, $0.1) }
        }
        return (a as? NSObject)?.isEqual(b) == true
    }

    public static func live(_ defaults: UserDefaults) -> Self {
        let suite = defaults === Settings.launchStore ? TestEnvironment.defaultsSuite.value() : nil
        return live(defaults, suite: suite, directory: Settings.supportFolder)
    }

    static func live(_ defaults: UserDefaults, suite: String?, directory: URL) -> Self {
        var descriptor: Int32 = -1
        var fileJournal: DesktopJournalFile?
        // A read must never synchronize a superseded process's defaults.
        // Compare only journal entries so unrelated pending UI changes do
        // not block teardown. Reject stale or dirty cached journal values.
        func refreshLegacy() -> Bool {
            if suite == nil && defaults !== UserDefaults.standard { return true }
            guard let domain = suite ?? Bundle.main.bundleIdentifier,
                !domain.isEmpty, !domain.contains("/")
            else { return false }
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(domain).plist")
            let disk: [String: Any]
            do {
                guard
                    let contents = try PropertyListSerialization.propertyList(
                        from: Data(contentsOf: file), format: nil) as? [String: Any]
                else { return false }
                disk = contents
            } catch CocoaError.fileReadNoSuchFile { disk = [:] } catch { return false }
            return matchesPersistedJournal(cached: defaults.object(forKey:), persisted: disk)
        }
        func hasLegacyObligations() -> Bool {
            DesktopSystemSettings.Engine.journalKeys.contains { $0 != DesktopJournalFile.consent && defaults.object(forKey: $0) != nil }
        }
        func refresh() -> Bool {
            fileJournal = nil
            guard refreshLegacy() else { return false }
            // Explicit private defaults in unit tests have no shared persistent domain.
            if suite == nil && defaults !== UserDefaults.standard { return true }
            guard let domain = suite ?? Bundle.main.bundleIdentifier else { return false }
            let consent = defaults.object(forKey: DesktopJournalFile.consent)
            let file = DesktopJournalFile(directory: directory, domain: domain, legacyConsent: consent)
            do { try file.load() } catch { return false }
            // Leave an outstanding legacy restore under its original owner. After
            // retirement, only a consent flag can remain. Import it exactly once.
            if hasLegacyObligations() { return !file.exists }
            fileJournal = file
            return true
        }
        return Self(
            read: { key in
                if let fileJournal { return fileJournal.values[key] }
                return defaults.object(forKey: key)
            },
            write: { key, value in
                if let fileJournal { fileJournal.write(key, value) } else { defaults.set(value, forKey: key) }
            },
            synchronize: {
                if let fileJournal {
                    guard refreshLegacy(), !hasLegacyObligations(),
                        equal(fileJournal.legacyConsent, defaults.object(forKey: DesktopJournalFile.consent))
                    else { return false }
                    return fileJournal.synchronize()
                }
                return defaults.synchronize() && refreshLegacy()
            }, refresh: refresh,
            acquire: {
                let url = directory
                do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch { return false }
                let fd = open(url.appendingPathComponent("desktop.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { return false }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
                descriptor = fd
                return true
            },
            release: {
                close(descriptor); descriptor = -1
            },
            ownerGone: { pid in kill(pid, 0) == -1 && errno == ESRCH })
    }
}

@MainActor public final class DesktopRecoveryController {
    public struct Ambiguity: Equatable, Sendable {
        public let key: String
        public let original: Bool?
        public let current: Bool?
        public let restoring: Bool
        private let token = UUID()

        init(key: String, original: Bool?, current: Bool?, restoring: Bool) {
            self.key = key
            self.original = original
            self.current = current
            self.restoring = restoring
        }
    }

    public enum Resolution: Sendable { case keepCurrent, restoreOriginal }
    public var ambiguity: Ambiguity? { engine.ambiguity }

    public func resolve(_ proposal: Ambiguity, as choice: Resolution) {
        guard let evidence = engine.consume(proposal), engine.j.acquire() else { return }
        defer { engine.j.release() }
        if let id = generation {
            guard engine.owns(owner, id) else { return }
        } else if !canRecoverPriorOwner() {
            return
        }
        guard engine.valid(proposal, evidence: evidence) else { return }
        hasPendingRecovery = !engine.restore(decision: (proposal, choice))
        if !hasPendingRecovery { retire() }
    }

    public typealias Event = @MainActor () -> Void
    private let engine: DesktopSystemSettings.Engine
    private let owner: Int32
    private let startGuard: (UUID, @escaping Event) -> Bool
    private let startWatch: (@escaping Event, @escaping Event) -> Bool
    private let stopGuard: Event
    private let stopWatch: Event
    private let watchHealthy: () -> Bool
    private let guardHealthy: () -> Bool
    private let scheduleRetry: (@escaping Event) -> Void
    private var retryToken: UUID?
    private var guardToken: UUID?
    private var arming = false
    // A missed lock gives us no identity to compare on a later retry.
    private var unverifiedStartup = false
    private var abandoned: DesktopSystemSettings.Engine.RecoveryIdentity?
    private var interruptedSave: DesktopSystemSettings.Engine.InterruptedSave?
    private static let retryLimit = 10
    private var retries = 0
    public private(set) var monitorFailed = false
    public var isProtected: Bool {
        guard let id = generation, guardToken != nil, guardHealthy(), engine.j.acquire() else { return false }
        defer { engine.j.release() }
        return engine.matches(owner, id) && guardHealthy()
    }
    private let setActive: (Bool) -> Void
    private var generation: UUID?
    private var starting = false
    private var interrupted = false
    private var retired = false
    public private(set) var isActive = false
    public var scheduledRetryFinished: Event?
    public private(set) var hasPendingRecovery = false

    public init(
        preferences: DesktopPreferences, store: DesktopRecoveryStore, owner: Int32,
        startGuard: @escaping (UUID, @escaping Event) -> Bool, stopGuard: @escaping Event,
        startWatch: @escaping (@escaping Event, @escaping Event) -> Bool, stopWatch: @escaping Event,
        watchHealthy: @escaping () -> Bool = { true },
        guardHealthy: @escaping () -> Bool,
        scheduleRetry: @escaping (@escaping Event) -> Void = { retry in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { retry() }
        }, setActive: @escaping (Bool) -> Void
    ) {
        self.watchHealthy = watchHealthy
        self.guardHealthy = guardHealthy
        self.scheduleRetry = scheduleRetry
        engine = .init(preferences, store)
        self.owner = owner
        self.startGuard = startGuard
        self.stopGuard = stopGuard
        self.startWatch = startWatch
        self.stopWatch = stopWatch
        self.setActive = setActive
    }

    public func setEnabled(_ enabled: Bool) { enabled ? activate(true) : stop() }
    public func startIfPreviouslyEnabled(_ enabled: Bool) { enabled ? activate(false) : stop() }

    // Called with a refreshed journal under lock. Check the process before
    // allowing either adoption or restoration from an independent backup.
    private func canRecoverPriorOwner() -> Bool {
        guard engine.pending else { return true }
        let pid = engine.ownerPID
        if let pid, let gone = engine.j.ownerGone, !gone(pid) { return false }
        guard unverifiedStartup else { return true }
        // Removal and compensation can each leave any subset of the old
        // evidence. The verified marker permits only journal cleanup, even
        // when neither copy of the originals can still be decoded.
        if engine.restorationVerified || engine.preparingInitialSave { return true }
        guard pid != nil else { return false }
        // A deployed legacy journal predates activation IDs and cannot be
        // a new activation by a competing controller.
        if engine.legacyOriginals() != nil { return true }
        // Injected stores without a process table have already established
        // coherence through the locked refresh above. Live stores also probe the PID.
        // A torn adoption can persist the new PID without its activation.
        // The PID was confirmed gone under this lock. Only trusted recovery
        // may use the digest-verified originals without an activation pair.
        if engine.j.read(DesktopSystemSettings.activationKey) == nil {
            return engine.originals() != nil
        }
        return engine.recoveryIdentity != nil
    }

    private func activate(_ fresh: Bool) {
        guard generation == nil, ambiguity == nil else { return }
        guard engine.j.acquire() else {
            if !retired && abandoned == nil { unverifiedStartup = true }
            hasPendingRecovery = true
            return
        }
        defer { engine.j.release() }
        if retired && !fresh && engine.pending { return }
        guard canRecoverPriorOwner() else { hasPendingRecovery = true; return }
        unverifiedStartup = false
        if engine.needsRecovery || (!fresh && engine.j.read(engine.pause) as? Bool == true) {
            _ = engine.matches(nil, nil)
            hasPendingRecovery = !engine.restore()
            return
        }
        // Startup can fail before adoption even with both monitors ready.
        // Retain only the identity observed under this lock for a manual retry.
        let prior = retired ? abandoned : engine.recoveryIdentity
        abandoned = nil
        interruptedSave = nil
        let id = UUID()
        generation = id
        starting = true
        retired = false
        interrupted = false
        retries = 0
        monitorFailed = false
        let changed: Event = { [weak self] in
            guard let self, self.generation == id else { return }
            self.reconcile()
        }
        let lost: Event = { [weak self] in
            guard let self, self.generation == id else { return }
            self.monitorLost()
        }
        let ready =
            arm(id) && !interrupted && startWatch(changed, lost) && !interrupted
            && guardHealthy() && watchHealthy()
        guard ready,
            engine.apply(
                owner, id, fresh: fresh, interruptedSave: { self.interruptedSave = $0 },
                ready: { !self.interrupted && self.guardHealthy() && self.watchHealthy() })
        else {
            monitorFailed = !ready || interrupted || !guardHealthy() || !watchHealthy()
            starting = false
            hasPendingRecovery = engine.pending
            if let prior, engine.recoveryIdentity == prior, canRecoverPriorOwner() {
                abandoned = prior
            }
            // A failed rollback still needs its parent-exit guard. A rejected
            // handshake or an unrelated journal does not belong to this pair.
            if !hasPendingRecovery || !engine.owns(owner, id) { retire() } else { protectPending(id) }
            return
        }
        starting = false
        hasPendingRecovery = false
        isActive = true
        setActive(true)
    }

    private func arm(_ id: UUID) -> Bool {
        arming = true
        defer { arming = false }
        let token = UUID()
        guardToken = token
        let launched = startGuard(id) { [weak self] in
            guard let self, self.generation == id, self.guardToken == token else { return }
            self.guardToken = nil
            self.monitorLost()
        }
        guard launched, guardToken == token, guardHealthy() else {
            guardToken = nil
            return false
        }
        return true
    }

    private func monitorLost() {
        interrupted = true
        monitorFailed = true
        guard !starting, !arming else { return }
        if isActive {
            stop()
        } else if let id = generation, hasPendingRecovery, guardToken == nil {
            // Replacement is independent of the bounded restoration budget.
            _ = arm(id)
        }
    }

    private func protectPending(_ id: UUID) {
        guard generation == id, hasPendingRecovery else { return }
        if interruptedSave?.adopting == false {
            // No preference mutation to protect. Disarm the child so it
            // cannot mistake the committed pair for a completed takeover.
            if guardToken != nil {
                guardToken = nil
                stopGuard()
            }
        } else if guardToken == nil || !guardHealthy() {
            _ = arm(id)
        }
        enqueueRetry(id)
    }

    private func enqueueRetry(_ id: UUID) {
        guard retryToken == nil, retries < Self.retryLimit else { return }
        retries += 1
        let token = UUID()
        retryToken = token
        scheduleRetry { [weak self] in
            guard let self, self.generation == id, self.retryToken == token else { return }
            self.retryToken = nil
            if self.isActive { self.reconcile() } else { self.stop() }
            self.scheduledRetryFinished?()
        }
    }

    public func reconcile() {
        guard isActive, let id = generation else { return }
        guard engine.j.acquire() else {
            if retryToken == nil && retries >= Self.retryLimit {
                hasPendingRecovery = true
                deactivate()
            } else {
                enqueueRetry(id)
            }
            return
        }
        let ok = engine.matches(owner, generation) && engine.unchanged()
        engine.j.release()
        if !ok { stop() } else { retries = 0 }
    }

    private func retire() {
        guard generation != nil else { return }
        generation = nil
        retired = true
        retryToken = nil
        guardToken = nil
        stopWatch()
        stopGuard()
    }

    public func stop() {
        guard let id = generation else {
            if !retired { restore(onlyFor: nil, activation: nil) }
            return
        }
        if starting { interrupted = true; return }
        deactivate()
        defer { protectPending(id) }
        guard engine.j.acquire() else {
            hasPendingRecovery = true
            return
        }
        defer { engine.j.release() }
        if let save = interruptedSave {
            retryInterruptedSave(save)
            return
        }
        guard engine.owns(owner, id) else {
            // Only a verified successor or a cleared record releases this pair.
            hasPendingRecovery = engine.pending && !engine.hasValidOwner
            if !hasPendingRecovery { retire() }
            return
        }
        finishRecovery()
    }

    private func deactivate() {
        guard isActive else { return }
        isActive = false
        setActive(false)
    }

    // Both scheduled teardown and trusted retry hold the refreshed lock.
    private func retryInterruptedSave(_ save: DesktopSystemSettings.Engine.InterruptedSave) {
        guard engine.matchesInterruptedSave(save) else {
            interruptedSave = nil
            hasPendingRecovery = false
            retire()
            return
        }
        // A retained predecessor PID may have been reused since adoption.
        if save.pid != owner, let gone = engine.j.ownerGone, !gone(save.pid) { return }
        hasPendingRecovery = !(save.adopting ? engine.restore() : engine.retireJournal())
        if !hasPendingRecovery {
            interruptedSave = nil
            retire()
        }
    }

    private func finishRecovery() {
        hasPendingRecovery = !engine.restore()
        if !hasPendingRecovery { retire() }
    }

    public func restore(onlyFor pid: Int32?, activation: UUID?) {
        guard !retired || (hasPendingRecovery && pid == nil && activation == nil) else { return }
        guard engine.j.acquire() else {
            if pid == nil && activation == nil {
                if generation == nil && !retired && abandoned == nil { unverifiedStartup = true }
                hasPendingRecovery = true
            }
            return
        }
        defer { engine.j.release() }
        guard engine.matches(pid, activation) else {
            if generation == nil { hasPendingRecovery = engine.pending }
            return
        }
        if let save = interruptedSave {
            guard pid == nil && activation == nil else { return }
            retryInterruptedSave(save)
            return
        }
        if let prior = abandoned {
            guard engine.recoveryIdentity == prior, canRecoverPriorOwner() else {
                abandoned = nil
                hasPendingRecovery = false
                return
            }
            finishRecovery()
            if !hasPendingRecovery || !engine.hasValidOwner { abandoned = nil }
            return
        }
        if generation == nil && pid == nil {
            // A torn transfer can leave the activation and verified originals
            // without a PID. Only a fresh trusted retry may repair this image.
            // Keep the startup restriction for subsequent attempts so a newly
            // installed owner must still pass the liveness check.
            if unverifiedStartup, !retired, engine.j.read(DesktopSystemSettings.ownerKey) == nil,
                let raw = engine.j.read(DesktopSystemSettings.activationKey) as? String,
                UUID(uuidString: raw)?.uuidString == raw, engine.originals() != nil
            {
                finishRecovery()
                return
            }
            guard canRecoverPriorOwner() else {
                hasPendingRecovery = true
                return
            }
            unverifiedStartup = false
        }
        if retired && engine.hasValidOwner {
            hasPendingRecovery = false
            return
        }
        // Even a trusted UI retry from this process must not undo a successor.
        if let id = generation, !engine.owns(owner, id) {
            guard pid == nil && activation == nil else { return }
            if engine.hasValidOwner || !engine.pending {
                hasPendingRecovery = false
                deactivate()
                retire()
                return
            }
            // Only an explicit trusted retry may repair an incomplete owner record.
            guard hasPendingRecovery, !isActive, canRecoverPriorOwner() else { return }
        }
        deactivate()
        finishRecovery()
    }
}

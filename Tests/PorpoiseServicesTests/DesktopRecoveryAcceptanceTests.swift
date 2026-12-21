#if M11_ISOLATED
import CoreFoundation
import Foundation
import Testing

@testable import PorpoiseFileSystem
@testable import PorpoiseServices

/// Exercise the production controller with two independent, volatile/durable stores.
/// A crash discards the controller, all callback registrations and all unsynced journal writes.
@MainActor @Suite(.serialized)
struct DesktopRecoveryAcceptanceTests {
    private static let finder = "CreateDesktop"
    private static let keys = [
        finder, "StandardHideDesktopIcons", "HideDesktop", "StandardHideWidgets", "StageManagerHideWidgets",
    ]
    private static let original = ["CreateDesktop": true, "StandardHideDesktopIcons": false, "GloballyEnabled": true]
    private static let savedKey = DesktopSystemSettings.savedKey
    private static let ownerKey = DesktopSystemSettings.ownerKey
    private static let activationKey = DesktopSystemSettings.activationKey
    private static let consentKey = "desktopRequiresConsent"
    private static let preparingKey = "desktopPreparingActivation"
    private static let pendingKey = "desktopPendingSetting"
    private static let completedKey = "desktopCompletedSettings"
    private static let retiredKey = "desktopRetiredSettings"
    private static let restoringKey = "desktopRestoringSetting"

    private static func receiptKey(_ key: String) -> String { "desktopCompletionActivation." + key }

    private static func bound(_ journal: [String: Any], _ key: String) -> Bool {
        guard let id = journal[activationKey] as? String, UUID(uuidString: id) != nil else { return false }
        return journal[receiptKey(key)] as? String == id
    }

    private struct Image {
        let domain: [String: Bool]
        let journal: [String: Any]
    }

    @MainActor
    private final class Effects {
        enum JournalFault {
            case none, rejectSave, commitThenReject, ignoreSave, loseOwner, loseActivation, loseOriginals, corruptOne
            case rejectClear, ignoreClear, dropBaseline, markerRemoval, markerOnlyFlush, retainActivation, retainOwner
            case decisionSync, decisionReadback, decisionCommitted
        }
        enum WriteFailure { case denied, synchronization, invalidReadback }
        struct Requested {
            let value: Bool?
            let hiding: Bool
        }
        enum PreferenceFault { case none, unreadable, syncAfterWrite, ignoreWrites }
        enum Monitor { case sentinel, preferences }
        enum Step: CaseIterable { case bind, record, clear }
        enum SaveFailure: CaseIterable { case reject, commitThenReject, partial, ignored }
        enum RetirementFailure: CaseIterable { case reject, ignore, commitThenReject, badReadback, staleEarlier }
        enum IntentFailure: CaseIterable { case ignore, reject, corrupt, badReadback }
        struct CompletionCut {
            let image: Image
            let dispatched: [String]
        }

        final class ProcessCache {
            var values: [String: Any]
            var refreshes = 0
            var failed = false
            var unsaved = false
            var synchronizations = 0
            var requireFreshReads = false
            var refreshedUnderLock = false
            var compareOnly = false

            init(_ values: [String: Any]) { self.values = values }
        }

        var domain: [String: Bool]
        // Preserve the deployed numeric representation through the write and independent readback.
        var numericValues: [String: NSNumber] = [:]
        var pending: [String: Any]
        var durable: [String: Any]
        var journalFault = JournalFault.none
        var live: Set<Int32>?
        var probes: [Int32] = []
        var partialClear = false
        var rejectCompensation = false
        var compensationSyncs = 0
        var compensationReads: Set<String> = []
        var traceRetirement = false
        var retirementCuts: [Image] = []
        var removed: Set<String> = []
        var compensated: Set<String> = []
        var disturbedKey: String?
        var readsAtDisturbance = 0
        var disturbEarlierRestore = false
        var preferenceFault = PreferenceFault.none
        var corruptKey: String?
        var corruptWhenOwnedBy: Int?
        var interruptedSave: Image?
        var checkpoints: [Image] = []
        var faultAtWrite: (position: Int, hiding: Bool, failure: WriteFailure)?
        var injectedFailures = 0
        var attemptedHides: [String] = []
        var activationWrites: [String] = []
        var attemptedRestores: [String] = []
        private var expected: [String: Requested] = [:]
        private var failedActivation = false
        private var failNextSync = false
        private var invalidNextRead: String?
        var sustainFailure = false
        private(set) var blockedRestore: String?
        private(set) var verifiedRestores: Set<String> = []
        private(set) var invalidRestores: Set<String> = []
        func liftFailure() {
            sustainFailure = false
            failNextSync = false
            invalidNextRead = nil
            ignoredKey = nil
        }
        var invalidKey: String?
        var activations: [UUID] = []
        var changes: [@MainActor () -> Void] = []
        var retries: [@MainActor () -> Void] = []
        var beforeJournalWrite: (@MainActor () -> Void)?
        var afterSave: (@MainActor () -> Void)?
        var afterWrite: (@MainActor () -> Void)?
        var acquiredBy: UUID?
        var collisions = 0
        var acquisitions = 0
        var checkOwnershipInterval = false
        private var journalReads: Set<String> = []
        var ignoredKey: String?
        var failStart: Monitor?
        var failAtHandshake: Monitor?
        var failed: [Monitor: [@MainActor () -> Void]] = [:]
        var running: Set<Monitor> = []
        var starts: [Monitor] = []
        var streamReadiness: [Bool] = []
        var stops: [Monitor] = []
        var presented = false
        var visibility: [Bool] = []
        var writes: [String] = []
        var restarts = 0
        var crashes: [Image] = []
        var traceRestore = false
        var retirementFailure: (position: Int, failure: RetirementFailure)?
        private(set) var failedRetirement: Image?
        private(set) var confirmedRetirements: [Image] = []
        private(set) var mismatchedRetirement = false
        private var awaitingRetirement: String?
        private var restoreIntentEpoch: Int?
        private var restoreIntentRead: String?
        var restoreIntentFailure: (position: Int, failure: RetirementFailure)?
        private(set) var failedRestoreIntent: Image?
        private(set) var wrongRestoreIntent = false
        private var retirementSaved = false
        var dispatchCuts: [Image] = []
        var syncCuts: [Image] = []
        var readbackCuts: [Image] = []
        var violations: [String] = []
        var syncFailures = 0
        var journalFaults = 0
        var journalWrites = 0
        var corruptReadback = false
        var observedCorruption = false
        var traceCompletion = false
        var completionCuts: [CompletionCut] = []
        var verifiedCompletionCuts: [CompletionCut] = []
        private var receiptSyncEpoch: Int?
        private var receiptRead = false
        private var completionSyncEpoch: Int?
        var completionFault: (position: Int, step: Step, failure: SaveFailure)?
        var corruptBindingAt: Int?
        private(set) var failedBinding: String?
        private func rejectBinding(_ key: String) {
            failedBinding = key
            traceRetirement = true
        }
        var interruptedCompletion: CompletionCut?
        var failedVerification: CompletionCut?
        private var verifiedHides: Set<String> = []
        private var synchronizedHides: Set<String> = []
        private var intentSynchronized: String?
        private var intentReadBack = false
        private var intentEpoch: Int?
        private var intentActivation: UUID?
        private var preparedEpoch: Int?
        private var preparationReadBack = false
        var preparedIntent: String?
        var intentFault: (position: Int, failure: IntentFailure)?
        var failedIntent: (key: String, cut: CompletionCut)?
        var journalIntents: [String] = []
        var publishedCompletions: Set<String> = []
        var changeDuringIntent: (position: Int, preparing: Bool)?
        var changedIntentCut: CompletionCut?
        var changeVisibilityOnly = false
        private var externalTarget: String?
        private var pauseVerified = false
        private var pauseSynchronized = false
        var preferenceReads: [String: Int] = [:]
        var readsBeforeChange = 0
        var corruptFirstIntent = false
        var rejectedIntent: Image?
        private var completing: String?
        private var recordedAndRead = false
        private var clearedAndRead = true
        var completionVerified: Bool { completing == nil && clearedAndRead }
        private var journalDirty = false
        private var unsynced: Set<String> = []
        private var unverified: Set<String> = []

        init(_ initial: [String: Bool], journal: [String: Any] = [:]) {
            domain = initial
            pending = journal
            durable = journal
        }

        convenience init(_ image: Image) {
            self.init(image.domain, journal: image.journal)
        }

        var image: Image { Image(domain: domain, journal: durable) }
        var owner: Int? { durable[ownerKey] as? Int }
        var activation: UUID? { (durable[activationKey] as? String).flatMap(UUID.init(uuidString:)) }
        var originals: [String: [String: Any]] {
            (durable[savedKey] as? [String: [String: Any]]) ?? [:]
        }
        var canonicalRemoved: Bool {
            durable[savedKey] == nil && durable[ownerKey] == nil && durable[activationKey] == nil
        }

        // This injected store starts empty. No backup, digest, monitoring baseline,
        // compensation or retirement marker may survive successful recovery.
        var cleared: Bool {
            guard pending.keys.allSatisfy({ $0 == consentKey }), durable.keys.allSatisfy({ $0 == consentKey }),
                pending.keys.count == durable.keys.count
            else { return false }
            if durable.isEmpty { return true }
            guard let cached = pending[consentKey] as? NSNumber, let persisted = durable[consentKey] as? NSNumber,
                CFGetTypeID(cached) == CFBooleanGetTypeID(), CFGetTypeID(persisted) == CFBooleanGetTypeID()
            else { return false }
            return cached.boolValue == persisted.boolValue
        }

        var pausedAfterRecovery: Bool { cleared && durable[consentKey] as? Bool == true }

        func retains(_ previous: Image) -> Bool {
            guard let saved = previous.journal[savedKey] as? NSDictionary, saved.count > 0,
                let process = previous.journal[ownerKey] as? Int,
                let identity = previous.journal[activationKey] as? String
            else { return false }
            return owner == process && activation?.uuidString == identity && saved.isEqual(to: originals)
        }

        func requireLock(_ actor: UUID) {
            if acquiredBy != actor { violations.append("Recovery access outside the shared lock") }
        }
        func requireDecision(_ actor: UUID) {
            requireLock(actor)
            if checkOwnershipInterval && !cleared && !Set([ownerKey, activationKey, savedKey]).isSubset(of: journalReads) {
                violations.append("Lost serialization between ownership read and mutation")
            }
        }

        var checked: Bool { unsynced.isEmpty && unverified.isEmpty && invalidRestores.isEmpty }
        var protected: Bool { running == [.sentinel, .preferences] }

        func checkDomain(_ name: String, _ key: String) {
            let expected = key == finder ? "com.apple.finder" : "com.apple.WindowManager"
            if name != expected { violations.append("Wrong domain for " + key) }
        }

        func start(_ monitor: Monitor, lost: @escaping @MainActor () -> Void) -> Bool {
            starts.append(monitor)
            failed[monitor, default: []].append(lost)
            if failStart == monitor { return false }
            if !running.insert(monitor).inserted { violations.append("Duplicate registration") }
            if failAtHandshake == monitor {
                running.remove(monitor)
                lost()
            }
            return true
        }

        func stop(_ monitor: Monitor) {
            running.remove(monitor)
            stops.append(monitor)
        }

        func interrupt(_ monitor: Monitor) {
            guard let callback = failed[monitor]?.last, running.remove(monitor) != nil else {
                violations.append("Missing monitor at interruption")
                return
            }
            callback()
        }

        func lose(_ monitor: Monitor) throws {
            let callback = try #require(failed[monitor]?.last)
            running.remove(monitor)
            callback()
        }

        func runRetry() throws {
            try #require(retries.count == 1)
            retries.removeFirst()()
        }

        func changeExternally(_ key: String) {
            externalTarget = key
            traceRetirement = true
            // Equivalent visible defaults are distinct choices: nil versus false
            // for Window Manager, nil versus true for Finder.
            if changeVisibilityOnly {
                domain[key] = domain[key] == nil ? key == finder : nil
            } else {
                domain[key] = key != finder
            }
        }

        private func observeAbort(_ key: String, _ value: Any?) {
            guard let target = externalTarget else { return }
            if key == consentKey {
                pauseSynchronized = false
                pauseVerified = false
            }
            // A completed earlier hide can drop its redundant in-flight intent.
            // Removing preparation while the pending target remains is not retirement.
            let ordinaryCompletion =
                key == pendingKey
                && (durable[pendingKey] as? String).map {
                    $0 != target && completionIn(durable, key: $0)
                } == true
            let prepared =
                key == preparingKey && durable[pendingKey] as? String == target
                && pending[pendingKey] as? String == target && pending["desktopRestorationVerified"] == nil
            let removed = value == nil && pending[key] != nil && !ordinaryCompletion && !prepared
            let verifiedRetirement = key == "desktopRestorationVerified" && value as? Bool == true
            if (removed || verifiedRetirement) && (!pauseVerified || durable[consentKey] as? Bool != true) {
                violations.append("Recovery evidence retired before durable consent pause")
            }
        }

        private func completionIn(_ journal: [String: Any], key: String) -> Bool {
            bound(journal, key) && (journal[completedKey] as? [String])?.contains(key) == true
        }

        // Every journal prefix is a potential crash cut, including an independently
        // persisted list entry before the old pending intent has been removed.
        private func captureCompletion(_ journal: [String: Any]) {
            guard completing != nil else { return }
            completionCuts.append(CompletionCut(image: Image(domain: domain, journal: journal), dispatched: activationWrites))
        }

        private func interruptCompletionSync() -> Bool? {
            guard let key = completing, let fault = completionFault, fault.position == activationWrites.count else { return nil }
            let field: String
            switch fault.step {
            case .bind:
                guard bound(pending, key) && !bound(durable, key) else { return nil }
                field = receiptKey(key)
            case .record:
                guard completionIn(pending, key: key) && !completionIn(durable, key: key) else { return nil }
                field = completedKey
            case .clear:
                guard pending[pendingKey] == nil && durable[pendingKey] as? String == key else { return nil }
                field = pendingKey
            }
            switch fault.failure {
            case .reject: break
            case .commitThenReject: durable = pending
            case .partial, .ignored:
                let old = durable[field]
                durable = pending
                durable[field] = old
            }
            pending = durable
            journalDirty = false
            interruptedCompletion = CompletionCut(image: image, dispatched: activationWrites)
            if fault.step == .bind { rejectBinding(key) }
            completionFault = nil
            completing = nil
            return fault.failure == .ignored
        }

        // Ordinary restoration must verify the whole cumulative record, not
        // just the newest entry. These faults stay armed until an explicit retry.
        private var retirementMap: [String: String] {
            guard let identity = activation?.uuidString else { return [:] }
            return Dictionary(uniqueKeysWithValues: verifiedRestores.map { ($0, identity) })
        }

        private func interruptRestoreIntent() -> Bool? {
            guard let fault = restoreIntentFailure, fault.position == attemptedRestores.count + 1,
                let intent = pending[restoringKey] as? [String: String], intent.count == 1,
                let target = intent.first, target.value == activation?.uuidString,
                !verifiedRestores.contains(target.key)
            else { return nil }
            switch fault.failure {
            case .ignore, .reject: pending = durable
            case .commitThenReject, .badReadback: durable = pending
            case .staleEarlier: return nil
            }
            journalDirty = false
            if failedRestoreIntent == nil { failedRestoreIntent = image }
            return fault.failure == .ignore || fault.failure == .badReadback
        }

        private func interruptRetirement() -> Bool? {
            guard let fault = retirementFailure, fault.position == attemptedRestores.count,
                awaitingRetirement != nil, pending[retiredKey] as? [String: String] == retirementMap
            else { return nil }
            switch fault.failure {
            case .reject, .ignore: pending = durable
            case .commitThenReject, .badReadback, .staleEarlier: durable = pending
            }
            journalDirty = false
            if failedRetirement == nil { failedRetirement = image }
            return fault.failure != .reject && fault.failure != .commitThenReject
        }

        private func saveJournal() -> Bool {
            guard journalDirty else { return true }
            if let fault = intentFault, fault.failure != .badReadback, fault.position == activationWrites.count + 1,
                let intent = pending[pendingKey] as? String, durable[pendingKey] == nil
            {
                switch fault.failure {
                case .ignore: pending = durable
                case .reject: break
                case .corrupt:
                    pending[pendingKey] = "unknown preference"
                    durable = pending
                case .badReadback: break
                }
                journalDirty = fault.failure == .reject
                failedIntent = (intent, CompletionCut(image: image, dispatched: activationWrites))
                intentFault = nil
                return fault.failure != .reject
            }
            if let completed = pending[completedKey] as? [String],
                !completed.isEmpty && !checked && completed != durable[completedKey] as? [String]
            {
                violations.append("Completed a preference before synchronization and readback")
            }
            if partialClear, interruptedSave == nil, durable[savedKey] != nil, pending[savedKey] == nil {
                // A failed sync removed the originals but left the old owner on stable storage.
                let oldOwner = durable[ownerKey]
                durable = pending
                durable[ownerKey] = oldOwner
                pending = durable
                interruptedSave = image
                journalFaults += 1
                return false
            }
            if partialClear, interruptedSave != nil {
                compensationSyncs += 1
                compensationReads.removeAll()
                if rejectCompensation { return false }
            }
            let clearing = pending[savedKey] == nil && pending[ownerKey] == nil && pending[activationKey] == nil
            var capture = false
            var acknowledged = true
            // Scope adoption faults to the first transfer attempt, never the independent backup or repair.
            let adopting = corruptWhenOwnedBy.map { pending[ownerKey] as? Int == $0 && interruptedSave == nil } ?? true
            switch adopting ? journalFault : .none {
            case .decisionSync where interruptedSave == nil:
                interruptedSave = image
                journalFaults += 1
                return false
            case .decisionCommitted where interruptedSave == nil:
                journalFaults += 1
                capture = true
                acknowledged = false
            case .decisionReadback where clearing && interruptedSave == nil:
                journalFaults += 1
                capture = true
                corruptReadback = true
            case .markerRemoval where interruptedSave == nil && durable[preparingKey] != nil && pending[preparingKey] == nil:
                journalFaults += 1
                capture = true
                acknowledged = false
            case .markerOnlyFlush where interruptedSave == nil && durable[preparingKey] != nil && pending[preparingKey] == nil:
                // Only removal reaches durable storage. Any intent in this same batch is lost.
                journalFaults += 1
                durable.removeValue(forKey: preparingKey)
                interruptedSave = image
                return false
            case .dropBaseline where interruptedSave == nil && pending[savedKey] != nil:
                journalFaults += 1
                pending.removeValue(forKey: "desktopVisibilityBaseline")
                capture = true
            case .retainActivation, .retainOwner:
                let key = journalFault == .retainActivation ? activationKey : ownerKey
                pending[key] = durable[key]
                journalFaults += 1
                capture = true
            case .rejectSave where !clearing, .rejectClear where clearing:
                journalFaults += 1
                if interruptedSave == nil { interruptedSave = image }
                return false
            case .commitThenReject where !clearing:
                journalFaults += 1
                capture = true
                acknowledged = false
            case .ignoreSave where !clearing:
                journalFaults += 1
                capture = true
                pending = durable
            case .ignoreClear where clearing && !cleared:
                journalFaults += 1
                pending = durable
            case .corruptOne where !clearing:
                if interruptedSave == nil, let key = corruptKey,
                    let process = pending[ownerKey] as? Int, corruptWhenOwnedBy == nil || process == corruptWhenOwnedBy,
                    let id = pending[activationKey] as? String, UUID(uuidString: id) != nil,
                    var entries = pending[savedKey] as? [String: [String: Any]], let entry = entries[key]
                {
                    // A well-formed but incorrect original. Missing and explicit defaults must not be conflated.
                    entries[key] = entry.isEmpty ? ["value": key == finder] : [:]
                    pending[savedKey] = entries
                    journalFaults += 1
                    capture = true
                }
            case .loseActivation where !clearing:
                journalFaults += 1
                capture = true
                pending.removeValue(forKey: activationKey)
            case .loseOwner where !clearing:
                journalFaults += 1
                capture = true
                pending.removeValue(forKey: ownerKey)
            case .loseOriginals where !clearing:
                journalFaults += 1
                capture = true
                pending.removeValue(forKey: savedKey)
            default:
                break
            }
            durable = pending
            checkpoints.append(image)
            // Crash cut immediately after persistence and before any readback or attempted rollback.
            if capture { interruptedSave = image }
            journalDirty = false
            if !originals.isEmpty, owner != nil, activation != nil, let hook = afterSave {
                afterSave = nil
                hook()
            }
            return acknowledged
        }

        func controller(
            owner process: Int32 = 120, stream: FolderWatcher.Startup? = nil, monitors: Effects? = nil,
            cache: ProcessCache? = nil
        ) -> DesktopRecoveryController {
            // Separate app launches share preferences and the locked journal, but not child
            // processes, callbacks, delayed retries or surface visibility.
            let local = monitors ?? self
            let actorID = UUID()
            let store = DesktopRecoveryStore(
                read: { [self] key in
                    requireLock(actorID)
                    journalReads.insert(key)
                    if key == restoringKey, restoreIntentEpoch == acquisitions, !journalDirty,
                        let returned = (cache?.values ?? pending)[key] as? [String: String],
                        returned == durable[key] as? [String: String], returned.count == 1,
                        let entry = returned.first, entry.value == activation?.uuidString
                    {
                        if restoreIntentFailure?.failure == .badReadback && failedRestoreIntent != nil {
                            wrongRestoreIntent = true
                            return [entry.key: UUID().uuidString]
                        }
                        restoreIntentRead = entry.key
                    }
                    if key == retiredKey, let current = awaitingRetirement, retirementSaved, !journalDirty,
                        let returned = (cache?.values ?? pending)[key] as? [String: String],
                        returned == retirementMap, returned == durable[key] as? [String: String]
                    {
                        if let fault = retirementFailure, failedRetirement != nil,
                            fault.failure == .badReadback || fault.failure == .staleEarlier
                        {
                            var stale = returned
                            let target = fault.failure == .badReadback ? current : attemptedRestores[0]
                            stale[target] = UUID().uuidString
                            mismatchedRetirement = true
                            return stale
                        }
                        confirmedRetirements.append(image)
                        awaitingRetirement = nil
                        retirementSaved = false
                    }
                    if key == consentKey && pauseSynchronized && !journalDirty && (cache?.values ?? pending)[key] as? Bool == true {
                        pauseVerified = true
                    }
                    if let intent = intentSynchronized, intentEpoch == acquisitions, intentActivation == activation, !journalDirty {
                        let source = cache?.values ?? pending
                        if let fault = intentFault, fault.failure == .badReadback,
                            fault.position == activationWrites.count + 1, key == pendingKey,
                            !activationWrites.contains(intent)
                        {
                            failedIntent = (intent, CompletionCut(image: image, dispatched: activationWrites))
                            intentFault = nil
                            return "unknown preference"
                        }
                        if corruptFirstIntent && key == pendingKey && rejectedIntent == nil {
                            rejectedIntent = image
                            return "unrecognized setting"
                        }
                        if key == pendingKey && source[key] as? String == intent { intentReadBack = true }
                        if key == preparingKey, let marker = source[key] as? String,
                            marker == durable[preparingKey] as? String
                        {
                            preparationReadBack = true
                        }
                    }
                    if let setting = completing, !journalDirty {
                        if key == receiptKey(setting), receiptSyncEpoch == acquisitions,
                            bound(durable, setting), bound(cache?.values ?? pending, setting),
                            durable[pendingKey] as? String == setting, verifiedHides.contains(setting)
                        {
                            if corruptBindingAt == activationWrites.count {
                                corruptBindingAt = nil
                                rejectBinding(setting)
                                interruptedCompletion = CompletionCut(image: image, dispatched: activationWrites)
                                completing = nil
                                return UUID().uuidString
                            }
                            receiptRead = true
                        }
                        if key == completedKey, !recordedAndRead, completionSyncEpoch == acquisitions,
                            let returned = (cache?.values ?? pending)[key] as? [String],
                            returned == durable[key] as? [String], returned.sorted() == activationWrites.sorted(),
                            durable[pendingKey] as? String == setting, verifiedHides.contains(setting)
                        {
                            // Capture the successful readback itself. The pending key
                            // has not been removed and the next setting has not begun.
                            verifiedCompletionCuts.append(CompletionCut(image: image, dispatched: activationWrites))
                            recordedAndRead = true
                        }
                        if key == pendingKey && recordedAndRead && durable[pendingKey] == nil {
                            clearedAndRead = true
                            completing = nil
                        }
                    }
                    if corruptReadback && key == savedKey {
                        corruptReadback = false
                        observedCorruption = true
                        return "unexpected originals after removal"
                    }
                    if compensationSyncs > 0 { compensationReads.insert(key) }
                    if let cache {
                        if cache.requireFreshReads && !cache.refreshedUnderLock {
                            violations.append("Ownership read without successful locked refresh")
                        }
                        return cache.values[key]
                    }
                    return pending[key]
                },
                write: { [self] key, value in
                    requireLock(actorID)
                    if let hook = beforeJournalWrite {
                        beforeJournalWrite = nil
                        hook()
                    }
                    requireDecision(actorID)
                    journalWrites += 1
                    if key == restoringKey {
                        restoreIntentEpoch = nil
                        restoreIntentRead = nil
                    }
                    if key == retiredKey, value != nil {
                        if !checked || (traceRestore && value as? [String: String] != retirementMap) {
                            violations.append("Published incorrect or unverified per-setting retirement")
                        }
                        retirementSaved = false
                    }
                    if awaitingRetirement != nil && (value == nil || key == "desktopRestorationVerified" && value as? Bool == true) {
                        violations.append("Cleared evidence before confirming per-setting retirement")
                    }
                    observeAbort(key, value)
                    if value == nil && !checked { violations.append("Cleared before synchronized readback") }
                    if !checked && key == "desktopRestorationVerified" && value as? Bool == true {
                        violations.append("Retired restoration before verified readback")
                    }
                    if let setting = completing, key == receiptKey(setting), value != nil,
                        !verifiedHides.contains(setting) || value as? String != activation?.uuidString
                    {
                        violations.append("Invalid or premature completion activation for " + setting)
                    }
                    if key == completedKey, let receipts = value as? [String] {
                        if let setting = completing, receipts.contains(setting),
                            !receiptRead || !bound(durable, setting) || !bound(pending, setting)
                        {
                            violations.append("Published completion before verifying its activation")
                        }
                        // This remains armed even when the interrupted activation has
                        // stopped and a compensating write or delayed callback takes over.
                        if let failedBinding, receipts.contains(failedBinding) {
                            violations.append("Published completion after failed binding for " + failedBinding)
                        }
                        publishedCompletions.formUnion(receipts)
                        // A single set can reach disk before synchronize(). A later successful
                        // preference read must never retroactively legitimize this prefix.
                        for receipt in receipts where !completionIn(pending, key: receipt) && (traceCompletion || activationWrites.contains(receipt))
                        {
                            if !verifiedHides.contains(receipt) {
                                violations.append("Published an unverified completion for " + receipt)
                            }
                        }
                    }
                    if key == preparingKey && value == nil && durable[preparingKey] != nil && durable["desktopRestorationVerified"] as? Bool != true
                        && !originals.isEmpty
                    {
                        if let intent = intentSynchronized, intentReadBack && preparationReadBack,
                            intentEpoch == acquisitions, intentActivation == activation,
                            durable[pendingKey] as? String == intent, pending[pendingKey] as? String == intent,
                            durable[preparingKey] as? String == activation?.uuidString,
                            originals[intent] != nil
                        {
                            preparedIntent = intent
                            preparedEpoch = acquisitions
                        } else {
                            violations.append("Removed preparation without independently verified intent")
                        }
                    }
                    if key == preparingKey || key == pendingKey {
                        if key == pendingKey, let intent = value as? String { journalIntents.append(intent) }
                        intentSynchronized = nil
                        intentReadBack = false
                        intentEpoch = nil
                        intentActivation = nil
                        preparationReadBack = false
                    }
                    pending[key] = value
                    cache?.values[key] = value
                    if let setting = completing {
                        if key == pendingKey && value == nil && (!recordedAndRead || !completionIn(durable, key: setting)) {
                            violations.append("Dropped intent before durable verified completion")
                        }
                        captureCompletion(pending)
                    }
                    if traceRetirement {
                        // Defaults can persist any prefix of a batch, before the next synchronize.
                        retirementCuts.append(Image(domain: domain, journal: pending))
                        if value == nil { removed.insert(key) }
                        if value != nil && interruptedSave != nil { compensated.insert(key) }
                    }
                    journalDirty = true
                },
                synchronize: { [self] in
                    requireLock(actorID)
                    // The injecting save has its own crash image; verifyAbortCuts
                    // also examines every subsequent sync, including no-ops.
                    let traceThisSync = traceRetirement
                    if let cache {
                        cache.synchronizations += 1
                        if cache.unsaved {
                            violations.append("Flushed stale process writes")
                            return false
                        }
                    }
                    // A partial flush may persist metadata removals first. Preserve any
                    // separately synchronized retirement marker from the actual protocol.
                    if traceRetirement && durable[savedKey] != nil && pending[savedKey] == nil {
                        var lateCanonical = pending
                        for key in [savedKey, ownerKey, activationKey] { lateCanonical[key] = durable[key] }
                        retirementCuts.append(Image(domain: domain, journal: lateCanonical))
                    }
                    if let result = interruptCompletionSync() { return result }
                    let result = interruptRestoreIntent() ?? interruptRetirement() ?? saveJournal()
                    if result && durable[restoringKey] != nil && restoreIntentEpoch != acquisitions {
                        restoreIntentEpoch = acquisitions
                        restoreIntentRead = nil
                    }
                    if awaitingRetirement != nil {
                        retirementSaved = result && durable[retiredKey] as? [String: String] == retirementMap
                    }
                    if result, let setting = completing, bound(durable, setting),
                        durable[pendingKey] as? String == setting, !completionIn(durable, key: setting)
                    {
                        receiptSyncEpoch = acquisitions
                    }
                    if result, let setting = completing, completionIn(durable, key: setting),
                        durable[pendingKey] as? String == setting
                    {
                        completionSyncEpoch = acquisitions
                    }
                    if result && durable[consentKey] as? Bool == true { pauseSynchronized = true }
                    if result, let intent = durable[pendingKey] as? String {
                        if intentSynchronized != intent || intentEpoch != acquisitions || intentActivation != activation {
                            intentReadBack = false
                            preparationReadBack = false
                        }
                        intentSynchronized = intent
                        intentEpoch = acquisitions
                        intentActivation = activation
                        // The save really succeeded. Simulate an independent system settings
                        // change before synchronize returns to the activation loop.
                        if let change = changeDuringIntent, change.position == activationWrites.count + 1,
                            change.preparing == (durable[preparingKey] != nil),
                            !activationWrites.contains(intent), keys.contains(intent)
                        {
                            changeDuringIntent = nil
                            readsBeforeChange = preferenceReads[intent, default: 0]
                            if domain[intent] == (intent != finder) { violations.append("Target was already hidden") }
                            changeExternally(intent)
                            changedIntentCut = CompletionCut(image: image, dispatched: activationWrites)
                        }
                    }
                    captureCompletion(durable)
                    if traceThisSync { retirementCuts.append(image) }
                    return result
                },
                refresh: { [self] in
                    requireLock(actorID)
                    guard let cache else {
                        // A new, clean, locked refresh can re-establish evidence of
                        // a committed change whose acknowledgment was lost.
                        if retirementFailure == nil && awaitingRetirement != nil && !journalDirty {
                            retirementSaved = durable[retiredKey] as? [String: String] == retirementMap
                        }
                        return true
                    }
                    cache.refreshes += 1
                    guard !cache.failed && !cache.unsaved && !journalDirty else { return false }
                    if cache.compareOnly {
                        guard
                            DesktopRecoveryStore.matchesPersistedJournal(
                                cached: { cache.values[$0] }, persisted: durable
                            )
                        else { return false }
                    } else {
                        cache.values = durable
                    }
                    cache.refreshedUnderLock = true
                    return true
                },
                acquire: { [self] in
                    guard acquiredBy == nil else {
                        collisions += 1
                        return false
                    }
                    acquisitions += 1
                    journalReads.removeAll()
                    cache?.refreshedUnderLock = false
                    acquiredBy = actorID
                    return true
                },
                release: { [self] in
                    requireLock(actorID)
                    acquiredBy = nil
                },
                ownerGone: live == nil
                    ? nil
                    : { [self] pid in
                        requireLock(actorID)
                        probes.append(pid)
                        return live?.contains(pid) == false
                    })
            let preferences = DesktopPreferences(
                read: { [self] name, key in
                    checkDomain(name, key)
                    preferenceReads[key, default: 0] += 1
                    if key == invalidKey { return 7 }
                    if !unsynced.contains(key), unverified.contains(key), let request = expected[key] {
                        if invalidNextRead == key {
                            // A malformed result is not a readback. Keep both the
                            // request and its verification debt across callbacks.
                            if !sustainFailure { invalidNextRead = nil }
                            if !request.hiding { invalidRestores.insert(key) }
                            injectedFailures += 1
                            if request.hiding {
                                failedActivation = true
                                failedVerification = CompletionCut(image: Image(domain: domain, journal: pending), dispatched: activationWrites)
                            }
                            return 7
                        }
                        if request.hiding && request.value != domain[key] { failedActivation = true }
                        if !request.hiding && request.value == domain[key] {
                            if traceRestore {
                                readbackCuts.append(image)
                                awaitingRetirement = key
                                retirementSaved = false
                            }
                            verifiedRestores.insert(key)
                            invalidRestores.remove(key)
                        }
                        unverified.remove(key)
                        expected.removeValue(forKey: key)
                    }
                    if synchronizedHides.contains(key) && domain[key] == (key != finder) { verifiedHides.insert(key) }
                    if let numeric = numericValues[key] { return numeric }
                    return domain[key]
                },
                write: { [self] name, key, value in
                    checkDomain(name, key)
                    requireDecision(actorID)
                    if awaitingRetirement != nil {
                        violations.append("New preference mutation before retirement readback")
                    }
                    let requested = value as? Bool
                    if !keys.contains(key) || (value != nil && requested == nil) {
                        violations.append("Unexpected write " + key)
                    }
                    let hiding = requested == (key != finder)
                    synchronizedHides.remove(key)
                    if !checked { violations.append("Another write before synchronized readback: " + key) }
                    if hiding {
                        verifiedHides.remove(key)
                        if traceCompletion {
                            if !clearedAndRead || interruptedCompletion != nil {
                                violations.append("Continued hiding after unverified completion")
                            }
                            completing = key
                            receiptRead = false
                            receiptSyncEpoch = nil
                            recordedAndRead = false
                            completionSyncEpoch = nil
                            clearedAndRead = false
                        }
                        let completed = durable[completedKey] as? [String] ?? []
                        let verified =
                            activationWrites.isEmpty
                            ? preparedIntent == key && preparedEpoch == acquisitions
                            : intentSynchronized == key && intentReadBack && intentEpoch == acquisitions && intentActivation == activation
                        if !verified || failedIntent != nil {
                            violations.append("Hid without successful synchronized intent readback for " + key)
                        }
                        if durable[pendingKey] as? String != key || durable[preparingKey] != nil || completed.sorted() != activationWrites.sorted() {
                            violations.append("Missing durable per-setting intent or completion")
                        }
                        activationWrites.append(key)
                        attemptedHides.append(key)
                        if failedActivation { violations.append("Continued activation after refused write") }
                        if !local.protected { violations.append("No ready watcher pair") }
                        if owner != Int(process) || activation == nil || activation != local.activations.last || originals[key] == nil {
                            violations.append("Missing durable owner or original for " + key)
                        }
                    } else if local.presented {
                        violations.append("Restoration began with visible surfaces")
                    }
                    if !hiding {
                        if traceRestore {
                            if verifiedRestores != Set(attemptedRestores) {
                                violations.append("Later restore dispatched before earlier readback")
                            }
                            if restoreIntentEpoch != acquisitions || restoreIntentRead != key
                                || (durable[restoringKey] as? [String: String]) != [key: activation?.uuidString ?? ""]
                            {
                                violations.append("Restoration dispatched without verified restore intent")
                            }
                            restoreIntentRead = nil
                            dispatchCuts.append(image)
                        }
                        attemptedRestores.append(key)
                    }
                    var refused = false
                    if let fault = faultAtWrite, fault.hiding == hiding,
                        fault.position == (hiding ? attemptedHides.count : attemptedRestores.count)
                    {
                        faultAtWrite = nil
                        if !hiding { blockedRestore = key }
                        switch fault.failure {
                        case .denied:
                            if sustainFailure { ignoredKey = key }
                            refused = true
                            injectedFailures += 1
                        case .synchronization: failNextSync = true
                        case .invalidReadback: invalidNextRead = key
                        }
                    }
                    writes.append(key)
                    unsynced.insert(key)
                    expected[key] = Requested(value: requested, hiding: hiding)
                    if !refused && preferenceFault != .ignoreWrites && key != ignoredKey {
                        domain[key] = requested
                        let number = value as? NSNumber
                        numericValues[key] = number.flatMap { CFGetTypeID($0) == CFNumberGetTypeID() ? $0 : nil }
                    }
                    if disturbEarlierRestore && !hiding && attemptedRestores.count == 2,
                        let earlier = attemptedRestores.first, earlier != key
                    {
                        disturbedKey = earlier
                        readsAtDisturbance = preferenceReads[earlier, default: 0]
                        domain[earlier] = earlier != finder
                    }
                    // macOS may expose the change before the synchronizer returns.
                    crashes.append(image)
                    if let hook = afterWrite {
                        afterWrite = nil
                        hook()
                    }
                },
                synchronize: { [self] in
                    if !unsynced.isEmpty { requireLock(actorID) }
                    if failNextSync && !unsynced.isEmpty {
                        if !sustainFailure { failNextSync = false }
                        injectedFailures += 1
                        if unsynced.contains(where: { expected[$0]?.hiding == true }) {
                            failedActivation = true
                            failedVerification = CompletionCut(image: Image(domain: domain, journal: pending), dispatched: activationWrites)
                        }
                        syncFailures += 1
                        return false
                    }
                    if preferenceFault == .unreadable || (preferenceFault == .syncAfterWrite && !unsynced.isEmpty) {
                        syncFailures += 1
                        return false
                    }
                    synchronizedHides.formUnion(unsynced.filter { expected[$0]?.hiding == true })
                    if traceRestore && unsynced.contains(where: { expected[$0]?.hiding == false }) {
                        syncCuts.append(image)
                    }
                    unverified.formUnion(unsynced)
                    unsynced.removeAll()
                    return true
                },
                relaunchFinder: { [self] in
                    if unsynced.contains(finder) || unverified.contains(finder) {
                        violations.append("Finder restarted before verified synchronization")
                    }
                    restarts += 1
                })
            return DesktopRecoveryController(
                preferences: preferences, store: store, owner: process,
                startGuard: { [self] identity, lost in
                    if local.activations.last != identity {
                        activationWrites.removeAll()
                        verifiedHides.removeAll()
                        synchronizedHides.removeAll()
                        preparedIntent = nil
                        preparedEpoch = nil
                    }
                    local.activations.append(identity)
                    return local.start(.sentinel, lost: lost)
                },
                stopGuard: { local.stop(.sentinel) },
                startWatch: { [local] changed, lost in
                    local.changes.append(changed)
                    if let stream {
                        let ready = stream.start(
                            changed,
                            { [weak local] in
                                local?.running.remove(.preferences)
                                lost()
                            })
                        local.streamReadiness.append(ready)
                        guard ready else { return false }
                    }
                    return local.start(.preferences, lost: lost)
                },
                stopWatch: {
                    stream?.stop()
                    local.stop(.preferences)
                },
                guardHealthy: { local.running.contains(.sentinel) },
                scheduleRetry: { retry in local.retries.append(retry) },
                setActive: { [self] active in
                    if active && (!local.protected || !checked) { violations.append("Premature presentation") }
                    local.visibility.append(active)
                    local.presented = active
                })
        }
    }

    @Test func durableJournalPrecedesEveryWrite() throws {
        let effects = Effects(Self.original)
        let controller = effects.controller()
        controller.setEnabled(true)
        #expect(controller.isActive && effects.presented && effects.protected)
        #expect(effects.violations.isEmpty)
        #expect(effects.owner == 120)
        #expect(effects.writes.sorted() == Self.keys.sorted())
        for snapshot in effects.crashes {
            let saved = try #require(snapshot.journal[Self.savedKey] as? [String: [String: Any]])
            #expect(snapshot.journal[Self.ownerKey] as? Int == 120)
            for key in Self.keys where snapshot.domain[key] != Self.original[key] {
                let entry = try #require(saved[key])
                if let original = Self.original[key] {
                    #expect(entry["value"] as? Bool == original)
                } else {
                    #expect(entry.isEmpty)
                }
            }
        }
        controller.stop()
        #expect(effects.cleared && effects.violations.isEmpty)
        for fault in [Effects.JournalFault.rejectSave, .ignoreSave, .commitThenReject, .loseOwner, .loseActivation, .loseOriginals] {
            let broken = Effects(Self.original)
            broken.journalFault = fault
            let blocked = broken.controller()
            blocked.setEnabled(true)
            #expect(broken.journalFaults > 0)
            #expect(!blocked.isActive && !broken.visibility.contains(true))
            #expect(broken.writes.isEmpty && broken.domain == Self.original && broken.restarts == 0)
            let interrupted = try #require(broken.interruptedSave)
            broken.journalFault = .none
            let restart = Effects(interrupted)
            for (state, recovery) in [(broken, blocked), (restart, restart.controller(owner: 240))] {
                recovery.restore(onlyFor: nil, activation: nil)
                recovery.restore(onlyFor: nil, activation: nil)
                #expect(state.writes.isEmpty && state.restarts == 0)
                requireRecovered(state, recovery)
            }
        }
    }

    private func refuseEnableWhileUnresolved(_ controller: DesktopRecoveryController, _ state: Effects) {
        let before = state.image
        let saves = state.journalWrites
        let writes = state.writes
        let restarts = state.restarts
        let guards = state.activations
        controller.setEnabled(true)
        #expect(controller.hasPendingRecovery && !controller.isActive && !state.presented)
        #expect(state.activations == guards && !state.visibility.contains(true))
        #expect(state.domain == before.domain && state.writes == writes && state.restarts == restarts)
        #expect(state.journalWrites == saves && !state.cleared)
        #expect(NSDictionary(dictionary: before.journal).isEqual(to: state.durable))
        #expect(NSDictionary(dictionary: before.journal).isEqual(to: state.pending))
        #expect(state.acquiredBy == nil && state.violations.isEmpty)
    }

    // A preference domain and the recovery defaults are not one atomic store. A crash
    // inside write() can look exactly like a user changing that setting independently.
    private func verifyInterruptedWrite(_ cut: Image, initial: [String: Bool], key: String) throws {
        let completed = Self.keys.filter { $0 != key && cut.domain[$0] != initial[$0] }
        try #require(cut.journal[Self.pendingKey] as? String == key)
        #expect((cut.journal[Self.completedKey] as? [String] ?? []).sorted() == completed.sorted())
        var preserved = initial
        preserved[key] = cut.domain[key]
        // The first request after a crash can itself be an explicit enable.
        // Earlier verified changes may be recovered without adopting the journal.
        let direct = Effects(cut)
        let request = direct.controller(owner: 600)
        request.setEnabled(true)
        #expect(!request.isActive && request.hasPendingRecovery && !direct.visibility.contains(true))
        #expect(direct.activations.isEmpty && direct.attemptedHides.isEmpty)
        #expect(direct.writes.sorted() == completed.sorted() && direct.domain == preserved)
        #expect(direct.restarts == (completed.contains(Self.finder) ? 1 : 0))
        #expect(direct.activation == Effects(cut).activation && direct.owner == 120)
        #expect(direct.durable[Self.pendingKey] as? String == key)
        let choice = try #require(request.ambiguity)
        #expect(choice.key == key && choice.original == initial[key] && choice.current == preserved[key])
        request.resolve(choice, as: .keepCurrent)
        #expect(!request.hasPendingRecovery && direct.pausedAfterRecovery && direct.domain == preserved)
        #expect(direct.writes.sorted() == completed.sorted() && direct.checked && direct.violations.isEmpty)
        for sentinel in [true, false] {
            let state = Effects(cut)
            let controller = state.controller(owner: 240)
            let identity = try #require(state.activation)
            if sentinel { controller.restore(onlyFor: 120, activation: identity) } else { controller.startIfPreviouslyEnabled(true) }
            #expect(!controller.isActive && !state.presented && controller.hasPendingRecovery)
            #expect(state.writes.sorted() == completed.sorted() && state.domain == preserved)
            #expect(state.restarts == (completed.contains(Self.finder) ? 1 : 0))
            #expect(state.checked && state.violations.isEmpty && !state.cleared)
            #expect(state.durable[Self.pendingKey] as? String == key)
            let evidence = state.image
            refuseEnableWhileUnresolved(controller, state)
            // A plain Retry, cancellation (no resolve call), or another crash is not consent.
            controller.restore(onlyFor: nil, activation: nil)
            #expect(state.writes.sorted() == completed.sorted() && state.domain == preserved && !state.cleared)
            for restore in [true, false] {
                let cold = Effects(evidence)
                let trusted = cold.controller(owner: 360)
                trusted.restore(onlyFor: nil, activation: nil)
                refuseEnableWhileUnresolved(trusted, cold)
                let proposal = try #require(trusted.ambiguity)
                #expect(proposal.key == key && proposal.original == initial[key] && proposal.current == preserved[key])
                #expect(trusted.hasPendingRecovery && cold.writes.isEmpty && cold.restarts == 0)
                #expect(!cold.cleared && cold.domain == preserved)
                trusted.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                #expect(cold.writes == (restore ? [key] : []))
                #expect(cold.domain == (restore ? initial : preserved))
                #expect(cold.restarts == (restore && key == Self.finder ? 1 : 0))
                #expect(cold.checked && cold.pausedAfterRecovery && cold.violations.isEmpty)
                #expect(!trusted.hasPendingRecovery && trusted.ambiguity == nil)
                let final = cold.image
                trusted.resolve(proposal, as: .restoreOriginal)
                #expect(cold.writes == (restore ? [key] : []) && cold.domain == final.domain)
                let paused = Effects(final)
                paused.controller(owner: 480).startIfPreviouslyEnabled(true)
                #expect(!paused.presented && paused.writes.isEmpty && paused.domain == final.domain)
            }
            refuseEnableWhileUnresolved(controller, state)
            let decision = try #require(controller.ambiguity)
            #expect(decision.key == key && decision.original == initial[key] && decision.current == preserved[key])
            controller.resolve(decision, as: .keepCurrent)
            #expect(!controller.hasPendingRecovery && state.pausedAfterRecovery && state.domain == preserved)
            #expect(state.writes.sorted() == completed.sorted() && state.checked && state.violations.isEmpty)
        }
    }

    private func verifyRestoredChoice(
        _ cut: Image, initial: [String: Bool], pending: String, initiallySentinel: Bool
    ) throws {
        for earlier in Self.keys where earlier != pending && cut.domain[earlier] != initial[earlier] {
            for sentinel in [true, false] {
                for restart in [true, false] {
                    for restore in [true, false] {
                        let original = Effects(cut)
                        let first = original.controller(owner: 240)
                        if initiallySentinel {
                            let identity = try #require(original.activation)
                            first.restore(onlyFor: 120, activation: identity)
                        } else {
                            first.restore(onlyFor: nil, activation: nil)
                            try #require(first.ambiguity?.key == pending)
                        }
                        try #require(first.hasPendingRecovery && original.durable[Self.pendingKey] as? String == pending)
                        try #require(original.writes.filter { $0 == earlier }.count == 1)
                        var expected = initial
                        expected[pending] = cut.domain[pending]
                        try #require(original.domain == expected && original.checked && original.violations.isEmpty)
                        // The user independently picks the same hidden value. Once the
                        // earlier restoration finished, that setting belongs to them.
                        original.domain[earlier] = earlier != Self.finder
                        expected[earlier] = earlier != Self.finder
                        let state = restart ? Effects(original.image) : original
                        let controller = restart ? state.controller(owner: 360) : first
                        let writes = state.writes
                        let restarts = state.restarts
                        if sentinel {
                            let identity = try #require(state.activation)
                            try #require(state.owner == 120)
                            controller.restore(onlyFor: 120, activation: identity)
                            #expect(state.writes == writes && state.restarts == restarts && state.domain == expected)
                            #expect(!state.cleared && controller.hasPendingRecovery)
                        }
                        controller.restore(onlyFor: nil, activation: nil)
                        let proposal = try #require(controller.ambiguity)
                        #expect(proposal.key == pending && proposal.original == initial[pending])
                        #expect(proposal.current == expected[pending] && state.domain == expected)
                        #expect(state.writes == writes && state.restarts == restarts && state.checked)
                        controller.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                        if restore { expected[pending] = initial[pending] }
                        #expect(state.domain == expected && state.writes == writes + (restore ? [pending] : []))
                        #expect(state.restarts == restarts + (restore && pending == Self.finder ? 1 : 0))
                        #expect(state.pausedAfterRecovery && !controller.hasPendingRecovery && controller.ambiguity == nil)
                        #expect(!controller.isActive && !state.presented && state.checked && state.violations.isEmpty)
                        let later = Effects(state.image)
                        let startup = later.controller(owner: 480)
                        startup.startIfPreviouslyEnabled(true)
                        #expect(later.domain == expected && later.writes.isEmpty && later.restarts == 0)
                        #expect(!startup.isActive && !startup.hasPendingRecovery && later.pausedAfterRecovery)
                        #expect(later.violations.isEmpty && !later.visibility.contains(true))
                    }
                }
            }
        }
    }

    @Test func crashRestoresMissingAndExplicitValues() throws {
        for initial in [Self.original, [:]] {
            let effects = Effects(initial)
            let controller = effects.controller()
            controller.setEnabled(true)
            #expect(controller.isActive && effects.crashes.count == Self.keys.count)
            for (key, snapshot) in zip(effects.writes, effects.crashes) {
                try verifyInterruptedWrite(snapshot, initial: initial, key: key)
                for initiallySentinel in [true, false] {
                    try verifyRestoredChoice(snapshot, initial: initial, pending: key, initiallySentinel: initiallySentinel)
                }
            }
            // A later key may independently end up hidden before its turn.
            // Only completed writes and the single in-flight setting carry any authority.
            let first = try #require(effects.crashes.first)
            let lastKey = try #require(effects.writes.last)
            let unrelated = Effects(first)
            unrelated.domain[lastKey] = lastKey != Self.finder
            let independent = unrelated.domain
            let trusted = unrelated.controller(owner: 240)
            trusted.restore(onlyFor: nil, activation: nil)
            let proposal = try #require(trusted.ambiguity)
            #expect(proposal.key == effects.writes.first && unrelated.writes.isEmpty)
            trusted.resolve(proposal, as: .keepCurrent)
            #expect(unrelated.domain == independent && unrelated.writes.isEmpty && unrelated.restarts == 0)
            #expect(unrelated.pausedAfterRecovery && unrelated.violations.isEmpty)
            controller.stop()
        }
    }

    private func verifyMissingCompletions(_ active: Image, initial: [String: Bool]) throws {
        let all = try #require(active.journal[Self.completedKey] as? [String])
        try #require(all.count == Self.keys.count && active.journal[Self.pendingKey] == nil)
        for key in all { try #require(Self.bound(active.journal, key)) }
        for kept in [0, 1, all.count - 1] {
            var damaged = active.journal
            let confirmed = Array(all.prefix(kept))
            let missing = Set(all.dropFirst(kept))
            damaged[Self.completedKey] = kept == 0 ? nil : confirmed
            for restore in [true, false] {
                let state = Effects(active.domain, journal: damaged)
                let sentinel = state.controller(owner: 240)
                let id = try #require(state.activation)
                sentinel.restore(onlyFor: 120, activation: id)
                try #require(sentinel.hasPendingRecovery && !state.cleared)
                #expect(state.writes.sorted() == confirmed.sorted() && state.retains(active))
                #expect(state.restarts == (confirmed.contains(Self.finder) ? 1 : 0))
                var expected = initial
                for key in missing { expected[key] = active.domain[key] }
                #expect(state.domain == expected && state.violations.isEmpty)
                var remaining = missing
                var image = state.image
                while !remaining.isEmpty {
                    let cold = Effects(image)
                    let recovery = cold.controller(owner: 360)
                    recovery.startIfPreviouslyEnabled(true)
                    try #require(recovery.hasPendingRecovery && cold.retains(active))
                    #expect(cold.writes.isEmpty && cold.restarts == 0 && cold.domain == expected)
                    refuseEnableWhileUnresolved(recovery, cold)
                    let proposal = try #require(recovery.ambiguity)
                    let key = proposal.key
                    try #require(remaining.remove(key) != nil)
                    #expect(!proposal.restoring && proposal.current == expected[key] && proposal.original == initial[key])
                    recovery.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                    if restore { expected[key] = initial[key] }
                    #expect(cold.writes == (restore ? [key] : []) && cold.domain == expected)
                    #expect(cold.restarts == (restore && key == Self.finder ? 1 : 0))
                    #expect(cold.checked && cold.violations.isEmpty && !cold.presented)
                    #expect(recovery.hasPendingRecovery == !remaining.isEmpty)
                    #expect(remaining.isEmpty ? cold.pausedAfterRecovery : cold.retains(active))
                    image = cold.image
                }
                let later = Effects(image)
                later.controller(owner: 480).startIfPreviouslyEnabled(true)
                #expect(later.pausedAfterRecovery && later.writes.isEmpty && later.restarts == 0 && later.domain == expected)
            }
        }
    }

    @Test func completedSettingsRestoreAutomatically() throws {
        for initial in [Self.original, [:]] {
            let state = Effects(initial)
            let controller = state.controller()
            controller.setEnabled(true)
            try #require(controller.isActive && state.writes.count == Self.keys.count)
            try verifyMissingCompletions(state.image, initial: initial)
            for count in 1...state.writes.count {
                let keys = Array(state.writes.prefix(count))
                let cut = try #require(
                    state.checkpoints.first {
                        ($0.journal[Self.completedKey] as? [String])?.sorted() == keys.sorted()
                            && $0.journal[Self.pendingKey] == nil
                    })
                let cold = Effects(cut)
                let trusted = cold.controller(owner: 360)
                let identity = try #require(cold.activation)
                trusted.restore(onlyFor: 120, activation: identity)
                #expect(cold.domain == initial && cold.checked && cold.cleared)
                #expect(cold.writes.sorted() == keys.sorted() && cold.violations.isEmpty)
                #expect(cold.restarts == (keys.contains(Self.finder) ? 1 : 0))
                #expect(trusted.ambiguity == nil && !trusted.hasPendingRecovery)
                trusted.restore(onlyFor: 120, activation: identity)
                #expect(cold.writes.count == count)
            }
            controller.stop()
        }
    }

    private func verifyCompletionCut(_ cut: Effects.CompletionCut, initial: [String: Bool]) throws {
        let current = try #require(cut.dispatched.last)
        let earlier = Array(cut.dispatched.dropLast())
        let completed = cut.image.journal[Self.completedKey] as? [String] ?? []
        let pending = cut.image.journal[Self.pendingKey] as? String
        let recorded = completed.contains(current) && Self.bound(cut.image.journal, current)
        try #require(recorded || pending == current)
        #expect(pending == nil || pending == current)
        #expect(completed.sorted() == (completed.contains(current) ? cut.dispatched : earlier).sorted())
        for key in earlier { try #require(Self.bound(cut.image.journal, key)) }
        var hidden = initial
        for key in cut.dispatched { hidden[key] = key != Self.finder }
        try #require(cut.image.domain == hidden)
        for sentinel in [true, false] {
            let state = Effects(cut.image)
            let controller = state.controller(owner: 240)
            let identity = try #require(state.activation)
            controller.restore(onlyFor: sentinel ? 120 : nil, activation: sentinel ? identity : nil)
            #expect(!controller.isActive && !state.presented && state.attemptedHides.isEmpty)
            if !recorded {
                // Only an intent without a verified completion is ambiguous.
                try #require(pending == current && controller.hasPendingRecovery && !state.cleared)
                var preserved = initial
                preserved[current] = hidden[current]
                #expect(state.writes.sorted() == earlier.sorted() && state.domain == preserved)
                #expect(state.restarts == (earlier.contains(Self.finder) ? 1 : 0))
                let retry = Effects(state.image)
                let trusted = retry.controller(owner: 360)
                trusted.restore(onlyFor: nil, activation: nil)
                let proposal = try #require(trusted.ambiguity)
                #expect(proposal.key == current && proposal.original == initial[current] && proposal.current == hidden[current])
                #expect(retry.writes.isEmpty && retry.domain == preserved && retry.restarts == 0)
                trusted.resolve(proposal, as: .restoreOriginal)
                #expect(retry.writes == [current] && retry.domain == initial && retry.pausedAfterRecovery)
                #expect(retry.restarts == (current == Self.finder ? 1 : 0))
                #expect(!trusted.hasPendingRecovery && retry.checked && retry.violations.isEmpty)
            } else {
                // A valid completion is authoritative even when the intent survived.
                #expect(!controller.hasPendingRecovery && controller.ambiguity == nil)
                #expect(state.cleared && state.domain == initial)
                #expect(state.writes.sorted() == cut.dispatched.sorted())
                #expect(state.restarts == (cut.dispatched.contains(Self.finder) ? 1 : 0))
                let later = Effects(state.image)
                let retry = later.controller(owner: 360)
                retry.restore(onlyFor: nil, activation: nil)
                #expect(later.domain == initial && later.cleared && later.writes.isEmpty && later.restarts == 0)
                #expect(!retry.hasPendingRecovery && retry.ambiguity == nil && later.violations.isEmpty)
            }
            #expect(state.violations.isEmpty && state.checked && state.acquiredBy == nil)
        }
    }

    @Test func everyIntentRequiresVerifiedReadback() throws {
        for initial in [Self.original, [:]] {
            for position in 2...Self.keys.count {
                for failure in Effects.IntentFailure.allCases {
                    let state = Effects(initial)
                    state.intentFault = (position, failure)
                    let controller = state.controller()
                    controller.setEnabled(true)
                    let (key, cut) = try #require(state.failedIntent)
                    try #require(cut.dispatched.count == position - 1 && !cut.dispatched.contains(key))
                    let completed = try #require(cut.image.journal[Self.completedKey] as? [String])
                    #expect(completed.sorted() == cut.dispatched.sorted())
                    #expect(cut.image.domain[key] == initial[key] && !state.publishedCompletions.contains(key))
                    #expect(state.attemptedHides == cut.dispatched && !state.writes.contains(key))
                    #expect(!controller.isActive && !state.visibility.contains(true) && state.violations.isEmpty)
                    let pending = cut.image.journal[Self.pendingKey] as? String
                    switch failure {
                    case .ignore, .reject: #expect(pending == nil)
                    case .corrupt: #expect(pending == "unknown preference")
                    case .badReadback: #expect(pending == key)
                    }
                    for sentinel in [true, false] {
                        let cold = Effects(cut.image)
                        let recovery = cold.controller(owner: 360)
                        let id = try #require(cold.activation)
                        recovery.restore(onlyFor: sentinel ? 120 : nil, activation: sentinel ? id : nil)
                        #expect(cold.writes.sorted() == completed.sorted() && cold.domain == initial)
                        #expect(cold.restarts == (completed.contains(Self.finder) ? 1 : 0))
                        #expect(cold.attemptedHides.isEmpty && cold.checked && cold.violations.isEmpty)
                        #expect(cold.cleared && !recovery.hasPendingRecovery && recovery.ambiguity == nil)
                        recovery.restore(onlyFor: nil, activation: nil)
                        #expect(cold.writes.sorted() == completed.sorted() && cold.domain == initial)
                    }
                    // The original controller can roll back immediately or on retry.
                    controller.restore(onlyFor: nil, activation: nil)
                    #expect(state.attemptedHides == cut.dispatched && state.attemptedRestores.sorted() == completed.sorted())
                    #expect(state.domain == initial && state.cleared && state.checked && !controller.hasPendingRecovery)
                    #expect(!state.writes.contains(key) && !state.publishedCompletions.contains(key))
                    #expect(state.acquiredBy == nil && state.violations.isEmpty)
                }
            }
        }
    }

    private var externalChoices: [([String: Bool], Bool)] {
        let visible = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, $0 == Self.finder) })
        return [(Self.original, false), ([:], false), ([:], true), (visible, true)]
    }

    private func verifyAbortCuts(
        _ state: Effects, key: String, expected: [String: Bool], including firstCut: Image? = nil
    ) throws {
        try #require(!state.retirementCuts.isEmpty && state.removed.contains(Self.savedKey))
        // A crash before any cleanup call cannot rely on its future pause write.
        // Relaunch the exact injecting image first, with prior opt-in still enabled.
        let images = [firstCut].compactMap { $0 } + state.retirementCuts
        for image in images {
            #expect(image.domain[key] == expected[key])
            if image.journal[Self.savedKey] == nil || image.journal["desktopRestorationVerified"] as? Bool == true {
                #expect(image.journal[Self.consentKey] as? Bool == true)
            }
            let cold = Effects(image)
            let startup = cold.controller(owner: 360)
            startup.startIfPreviouslyEnabled(true)
            #expect(!startup.isActive && !cold.visibility.contains(true) && cold.attemptedHides.isEmpty)
            #expect(cold.domain[key] == expected[key] && !cold.writes.contains(key))
            #expect(!cold.publishedCompletions.contains(key))
            let pending = image.journal[Self.pendingKey] as? String
            if let target = uncertainRestore(image), target != pending {
                try decideRestore(cold, startup, key: target, initial: expected)
            }
            let completed = image.journal[Self.completedKey] as? [String] ?? []
            if let pending, image.journal[Self.preparingKey] == nil,
                image.journal["desktopRestorationVerified"] as? Bool != true,
                image.domain[pending] == (pending != Self.finder), (!completed.contains(pending) || !Self.bound(image.journal, pending))
            {
                #expect(startup.hasPendingRecovery && !cold.writes.contains(pending))
                let decision = try #require(startup.ambiguity)
                #expect(decision.key == pending && decision.current == image.domain[pending])
                startup.resolve(decision, as: pending == key ? .keepCurrent : .restoreOriginal)
            } else {
                #expect(startup.ambiguity == nil && !startup.hasPendingRecovery)
            }
            let remaining = Self.keys.filter { image.domain[$0] != expected[$0] }
            #expect(cold.writes.sorted() == remaining.sorted() && !cold.writes.contains(key))
            #expect(cold.restarts == (remaining.contains(Self.finder) ? 1 : 0))
            #expect(cold.domain == expected && cold.pausedAfterRecovery && cold.checked)
            #expect(!startup.hasPendingRecovery && !cold.presented && cold.violations.isEmpty)
            let later = Effects(cold.image)
            let next = later.controller(owner: 480)
            next.startIfPreviouslyEnabled(true)
            #expect(!next.isActive && later.writes.isEmpty && !later.visibility.contains(true))
            #expect(later.domain == expected && later.pausedAfterRecovery && later.violations.isEmpty)
            #expect(!next.hasPendingRecovery && later.restarts == 0 && later.running.isEmpty)
        }
    }

    @Test func firstChoiceChangesBeforeIntent() throws {
        // A single eligible setting fixes the first key independently of iteration order.
        // Also probe the ordinary, multi-setting path using its actual first write.
        let hidden = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, $0 != Self.finder) })
        for only in [nil, Self.finder, "StandardHideWidgets", "StageManagerHideWidgets"] {
            for (base, visibleChange) in externalChoices {
                var initial = base
                if let only {
                    initial = hidden
                    // The two hidden-value controls start from explicit visibility
                    // and absence respectively, even for widget-only activations.
                    initial[only] = base.isEmpty ? nil : only == Self.finder
                }
                let control = Effects(initial)
                let ordinary = control.controller()
                ordinary.setEnabled(true)
                let key = try #require(control.attemptedHides.first)
                try #require(ordinary.isActive && (only == nil || control.attemptedHides == [key] && only == key))
                ordinary.stop()
                try #require(control.domain == initial && control.cleared && control.violations.isEmpty)

                let state = Effects(initial)
                state.changeVisibilityOnly = visibleChange
                var cut: Image?
                state.afterSave = {
                    #expect(state.journalIntents.isEmpty && state.writes.isEmpty && state.publishedCompletions.isEmpty)
                    #expect(state.durable[Self.preparingKey] as? String == state.activation?.uuidString && state.activation != nil)
                    #expect(state.durable[Self.pendingKey] == nil && state.originals[key] != nil)
                    #expect(state.originals[key]?["value"] as? Bool == initial[key])
                    #expect(state.domain == initial && state.acquiredBy != nil)
                    state.changeExternally(key)
                    cut = state.image
                }
                let controller = state.controller()
                controller.setEnabled(true)
                let interrupted = try #require(cut)
                var expected = initial
                expected[key] = visibleChange ? (initial[key] == nil ? key == Self.finder : nil) : key != Self.finder
                try #require(expected[key] != initial[key] && interrupted.domain == expected)
                #expect(!controller.isActive && !state.visibility.contains(true))
                if only != nil { #expect(state.journalIntents.isEmpty && state.writes.isEmpty && state.publishedCompletions.isEmpty) }
                #expect(!state.journalIntents.contains(key) && !state.writes.contains(key))
                #expect(!state.publishedCompletions.contains(key))
                controller.stop()
                #expect(state.domain == expected && state.pausedAfterRecovery && state.checked)
                #expect(!controller.hasPendingRecovery && controller.ambiguity == nil && state.running.isEmpty)
                #expect(!state.journalIntents.contains(key) && !state.publishedCompletions.contains(key))
                #expect(!state.writes.contains(key) && state.attemptedRestores.sorted() == state.attemptedHides.sorted())
                #expect(state.restarts == (state.attemptedHides.contains(Self.finder) ? 2 : 0))
                #expect(state.violations.isEmpty && state.acquiredBy == nil)
                try verifyAbortCuts(state, key: key, expected: expected, including: interrupted)
                let cold = Effects(state.image)
                let paused = cold.controller(owner: 480)
                paused.startIfPreviouslyEnabled(true)
                #expect(!paused.isActive && cold.writes.isEmpty && cold.domain == expected && cold.pausedAfterRecovery)
                paused.setEnabled(true)
                #expect(paused.isActive && cold.protected && cold.presented)
                paused.stop()
                #expect(cold.domain == expected && cold.cleared && cold.violations.isEmpty)
            }
        }
    }

    @Test func userHidesLaterSettingDuringActivation() throws {
        for (initial, visibleChange) in externalChoices {
            // Choose among the remaining settings at dispatch time, independently
            // of the order in which the production controller visits them.
            for index in 0..<(Self.keys.count - 1) {
                let state = Effects(initial)
                state.changeVisibilityOnly = visibleChange
                var target: String?
                state.afterWrite = {
                    let remaining = Self.keys.filter { !state.activationWrites.contains($0) }
                    guard remaining.indices.contains(index) else { return }
                    let key = remaining[index]
                    target = key
                    state.changeExternally(key)
                }
                let controller = state.controller()
                controller.setEnabled(true)
                let key = try #require(target)
                let first = try #require(state.attemptedHides.first)
                var expected = initial
                expected[key] = visibleChange ? (initial[key] == nil ? key == Self.finder : nil) : key != Self.finder
                #expect(expected[key] != initial[key])
                #expect(first != key && !state.writes.contains(key) && !state.journalIntents.contains(key))
                #expect(!state.publishedCompletions.contains(key) && !controller.isActive && !state.visibility.contains(true))
                let earlier = try #require(
                    state.checkpoints.first {
                        ($0.journal[Self.completedKey] as? [String]) == [first] && $0.journal[Self.pendingKey] == nil
                    })
                try #require(earlier.domain[key] == expected[key] && earlier.domain[first] != initial[first])
                controller.stop()
                #expect(state.domain == expected && state.pausedAfterRecovery && state.checked)
                #expect(state.attemptedRestores.sorted() == state.attemptedHides.sorted())
                #expect(!state.writes.contains(key) && !state.publishedCompletions.contains(key))
                #expect(state.restarts == (state.attemptedHides.contains(Self.finder) ? 2 : 0))
                #expect(state.violations.isEmpty && state.running.isEmpty && !controller.hasPendingRecovery)
                try verifyAbortCuts(state, key: key, expected: expected)
                // Crash just after the earlier verified change or after full teardown.
                for image in [earlier, state.image] {
                    let cold = Effects(image)
                    let recovery = cold.controller(owner: 360)
                    recovery.startIfPreviouslyEnabled(true)
                    #expect(!recovery.isActive && !cold.visibility.contains(true) && cold.attemptedHides.isEmpty)
                    #expect(cold.domain == expected && cold.pausedAfterRecovery && cold.violations.isEmpty)
                    #expect(cold.writes == (image.domain == expected ? [] : [first]))
                    #expect(cold.restarts == (image.domain != expected && first == Self.finder ? 1 : 0))
                    let later = Effects(cold.image)
                    let next = later.controller(owner: 480)
                    next.startIfPreviouslyEnabled(true)
                    #expect(!next.isActive && later.writes.isEmpty && later.domain == expected)
                    next.setEnabled(true)
                    #expect(next.isActive && later.presented && later.protected)
                    next.stop()
                    #expect(later.domain == expected && later.cleared && later.violations.isEmpty)
                    if !visibleChange { #expect(!later.writes.contains(key) && !later.publishedCompletions.contains(key)) }
                }
            }
        }
    }

    @Test func userHidesSettingDuringIntentSync() throws {
        for (initial, visibleChange) in externalChoices {
            for position in 1...Self.keys.count {
                // The first intent is saved before preparation is removed. Test the
                // interval on either side of that boundary and every later intent.
                for preparing in (position == 1 ? [true, false] : [false]) {
                    let state = Effects(initial)
                    state.changeVisibilityOnly = visibleChange
                    state.changeDuringIntent = (position, preparing)
                    let controller = state.controller()
                    controller.setEnabled(true)
                    let cut = try #require(state.changedIntentCut)
                    let key = try #require(cut.image.journal[Self.pendingKey] as? String)
                    try #require((cut.image.journal[Self.preparingKey] != nil) == preparing)
                    try #require(cut.dispatched.count == position - 1 && !cut.dispatched.contains(key))
                    var expected = initial
                    expected[key] = visibleChange ? (initial[key] == nil ? key == Self.finder : nil) : key != Self.finder
                    try #require(cut.image.domain[key] == expected[key] && expected[key] != initial[key])
                    #expect(state.journalIntents.contains(key) && state.readsBeforeChange > 0)
                    #expect(state.preferenceReads[key, default: 0] > state.readsBeforeChange)
                    #expect(!controller.isActive && !state.visibility.contains(true))
                    #expect(!state.writes.contains(key) && !state.publishedCompletions.contains(key))

                    // This controller knows it did not send the target write. It must
                    // preserve that choice without requiring a decision from the user.
                    controller.stop()
                    #expect(state.attemptedHides == cut.dispatched && state.attemptedRestores.sorted() == cut.dispatched.sorted())
                    #expect(!state.writes.contains(key) && !state.publishedCompletions.contains(key))
                    #expect(state.domain == expected && state.pausedAfterRecovery && state.checked)
                    #expect(state.restarts == (cut.dispatched.contains(Self.finder) ? 2 : 0))
                    #expect(!controller.hasPendingRecovery && controller.ambiguity == nil && state.running.isEmpty)
                    #expect(state.violations.isEmpty && state.acquiredBy == nil)
                    try verifyAbortCuts(state, key: key, expected: expected, including: cut.image)
                    let restart = Effects(state.image)
                    let paused = restart.controller(owner: 360)
                    paused.startIfPreviouslyEnabled(true)
                    #expect(!paused.isActive && !restart.visibility.contains(true) && restart.pausedAfterRecovery)
                    #expect(restart.domain == expected && restart.writes.isEmpty && restart.restarts == 0)
                    paused.setEnabled(true)
                    #expect(paused.isActive && restart.presented && restart.protected)
                    paused.stop()
                    #expect(restart.domain == expected && restart.cleared && restart.violations.isEmpty)
                    if !visibleChange { #expect(!restart.writes.contains(key) && !restart.publishedCompletions.contains(key)) }

                    // An independent process sees the durable intent, not the live
                    // controller's knowledge of whether a preference write was sent.
                    if preparing || visibleChange {
                        let cold = Effects(cut.image)
                        let trusted = cold.controller(owner: 480)
                        trusted.restore(onlyFor: nil, activation: nil)
                        #expect(cold.writes.sorted() == cut.dispatched.sorted() && !cold.writes.contains(key))
                        #expect(cold.restarts == (cut.dispatched.contains(Self.finder) ? 1 : 0) && cold.domain == expected)
                        #expect(cold.pausedAfterRecovery)
                        #expect(cold.cleared && !trusted.hasPendingRecovery && trusted.ambiguity == nil)
                        #expect(cold.violations.isEmpty)
                    } else {
                        try verifyInterruptedWrite(cut.image, initial: initial, key: key)
                    }
                }
            }
        }
    }

    // A previous launch under the same PID can have an identical completed list.
    // Replace only this key's evidence. Earlier receipts still belong to this launch.
    private func verifyForeignCompletion(
        pending: Image, verified: Effects.CompletionCut, donor: Image, initial: [String: Bool]
    ) throws {
        let current = try #require(verified.dispatched.last)
        let field = Self.receiptKey(current)
        let earlier = Array(verified.dispatched.dropLast())
        let owner = try #require(pending.journal[Self.activationKey] as? String)
        let foreign = try #require(donor.journal[field] as? String)
        try #require(Self.bound(donor.journal, current) && owner != foreign)
        let foreignList = try #require(donor.journal[Self.completedKey] as? [String])
        let transplanted = foreignList.filter { verified.dispatched.contains($0) }
        try #require(transplanted.sorted() == verified.dispatched.sorted())
        try #require(pending.journal[Self.ownerKey] as? Int == donor.journal[Self.ownerKey] as? Int)
        try #require(pending.journal[Self.pendingKey] as? String == current && pending.journal[field] == nil)
        try #require((pending.journal[Self.completedKey] as? [String] ?? []).sorted() == earlier.sorted())
        try #require(pending.domain == verified.image.domain && Self.bound(verified.image.journal, current))
        for receipt in [nil, foreign, "not a UUID", owner] as [String?] {
            for listed in [true, false] {
                var journal = pending.journal
                journal[field] = receipt
                if listed { journal[Self.completedKey] = transplanted }
                let mixed = Image(domain: pending.domain, journal: journal)
                try verifyCompletionCut(.init(image: mixed, dispatched: verified.dispatched), initial: initial)
            }
        }
    }

    private func verifyRejectedBinding(
        _ state: Effects, _ controller: DesktopRecoveryController, initial: [String: Bool]
    ) throws {
        let target = try #require(state.failedBinding)
        let interrupted = try #require(state.interruptedCompletion)
        try #require(interrupted.dispatched.last == target)
        func noPublication() {
            #expect(!state.publishedCompletions.contains(target))
            #expect(state.attemptedHides == interrupted.dispatched && !controller.isActive)
            #expect(!state.visibility.contains(true) && state.acquiredBy == nil && state.violations.isEmpty)
        }
        noPublication()
        let staleRetries = state.retries
        for callback in state.changes {
            callback()
            noPublication()
        }
        for monitor in [Effects.Monitor.preferences, .sentinel] {
            let callbacks = state.failed[monitor] ?? []
            if state.running.contains(monitor) {
                try state.lose(monitor)
                noPublication()
            }
            for callback in callbacks {
                callback()
                noPublication()
            }
        }
        for _ in 0..<10 where !state.retries.isEmpty {
            try state.runRetry()
            noPublication()
        }
        #expect(state.retries.isEmpty)
        controller.stop()
        noPublication()
        for callback in staleRetries {
            callback()
            noPublication()
        }

        // Include transient compensation writes even when final cleanup succeeds.
        // An unresolved hide can be undone only by an informed choice on a cold launch.
        for image in [interrupted.image] + state.retirementCuts + [state.image] {
            let entries = image.journal[Self.completedKey] as? [String] ?? []
            #expect(!entries.contains(target))
            let cold = Effects(image)
            let trusted = cold.controller(owner: 600)
            trusted.restore(onlyFor: nil, activation: nil)
            if let other = uncertainRestore(image), other != target {
                try decideRestore(cold, trusted, key: other, initial: initial)
            }
            var preserved = initial
            preserved[target] = image.domain[target]
            let remaining = Self.keys.filter { image.domain[$0] != preserved[$0] }
            #expect(cold.domain == preserved && cold.writes.sorted() == remaining.sorted())
            #expect(cold.restarts == (remaining.contains(Self.finder) ? 1 : 0))
            #expect(!cold.publishedCompletions.contains(target) && cold.attemptedHides.isEmpty)
            if preserved[target] != initial[target] {
                let proposal = try #require(trusted.ambiguity)
                #expect(trusted.hasPendingRecovery && proposal.key == target)
                #expect(proposal.original == initial[target] && proposal.current == preserved[target])
                trusted.resolve(proposal, as: .keepCurrent)
                #expect(cold.pausedAfterRecovery)
            }
            #expect(cold.domain == preserved && cold.writes.sorted() == remaining.sorted())
            #expect(cold.restarts == (remaining.contains(Self.finder) ? 1 : 0))
            #expect(!trusted.hasPendingRecovery && cold.cleared && !cold.publishedCompletions.contains(target))
            #expect(cold.checked && cold.violations.isEmpty && !cold.presented)
        }
    }

    @Test func interruptedCompletionKeepsEvidence() throws {
        for initial in [Self.original, [:]] {
            let healthy = Effects(initial)
            healthy.traceCompletion = true
            let controller = healthy.controller()
            controller.setEnabled(true)
            try #require(controller.isActive && healthy.activationWrites.count == Self.keys.count)
            #expect(healthy.completionVerified && healthy.violations.isEmpty)
            try #require(healthy.verifiedCompletionCuts.count == healthy.activationWrites.count)
            try #require(healthy.crashes.count == healthy.activationWrites.count)
            let previous = Effects(initial)
            let previousController = previous.controller()
            previousController.setEnabled(true)
            try #require(previousController.isActive && previous.violations.isEmpty)
            let donor = previous.image
            previousController.stop()
            for position in 1...Self.keys.count {
                let current = healthy.activationWrites[position - 1]
                let verified = healthy.verifiedCompletionCuts[position - 1]
                try #require(verified.dispatched == Array(healthy.activationWrites.prefix(position)))
                try #require(verified.image.journal[Self.pendingKey] as? String == current)
                try #require((verified.image.journal[Self.completedKey] as? [String])?.sorted() == verified.dispatched.sorted())
                try verifyCompletionCut(verified, initial: initial)
                try verifyForeignCompletion(
                    pending: healthy.crashes[position - 1], verified: verified, donor: donor, initial: initial)
                // The verified record is not permission to overwrite a later visible
                // choice, including an explicit value where the original was absent.
                for sentinel in [true, false] {
                    let changed = Effects(verified.image)
                    var expected = initial
                    expected[current] = initial[current] == nil ? current == Self.finder : nil
                    changed.domain[current] = expected[current]
                    let recovery = changed.controller(owner: 480)
                    let identity = try #require(changed.activation)
                    recovery.restore(onlyFor: sentinel ? 120 : nil, activation: sentinel ? identity : nil)
                    let earlier = Array(verified.dispatched.dropLast())
                    #expect(changed.writes.sorted() == earlier.sorted() && changed.domain == expected)
                    #expect(changed.restarts == (earlier.contains(Self.finder) ? 1 : 0))
                    #expect(changed.pausedAfterRecovery && !recovery.hasPendingRecovery && recovery.ambiguity == nil)
                    #expect(changed.checked && changed.violations.isEmpty)
                }
                let prefixes = healthy.completionCuts.filter { $0.dispatched.count == position }
                try #require(
                    prefixes.contains {
                        ($0.image.journal[Self.completedKey] as? [String])?.contains(current) == true
                            && $0.image.journal[Self.pendingKey] as? String == current
                    })
                try #require(prefixes.contains { $0.image.journal[Self.pendingKey] == nil })
                for cut in prefixes { try verifyCompletionCut(cut, initial: initial) }
                for failure in [Effects.WriteFailure.synchronization, .invalidReadback] {
                    let state = Effects(initial)
                    state.faultAtWrite = (position, true, failure)
                    let failed = state.controller()
                    failed.setEnabled(true)
                    // Pending journal writes might already be on disk at the instant
                    // preference verification fails, before any compensation is attempted.
                    let cut = try #require(state.failedVerification)
                    let key = try #require(cut.dispatched.last)
                    #expect(cut.dispatched.count == position && state.attemptedHides == cut.dispatched)
                    #expect(state.injectedFailures == 1 && !failed.isActive && !state.visibility.contains(true))
                    #expect(state.violations.isEmpty && state.acquiredBy == nil)
                    try #require(cut.image.journal[Self.pendingKey] as? String == key)
                    let receipts = cut.image.journal[Self.completedKey] as? [String] ?? []
                    try #require(receipts.sorted() == cut.dispatched.dropLast().sorted())
                    try verifyCompletionCut(cut, initial: initial)
                }
                let mismatch = Effects(initial)
                mismatch.traceCompletion = true
                mismatch.corruptBindingAt = position
                let refused = mismatch.controller()
                refused.setEnabled(true)
                let rejected = try #require(mismatch.interruptedCompletion)
                try #require(rejected.dispatched.count == position)
                let target = try #require(rejected.dispatched.last)
                #expect(!mismatch.publishedCompletions.contains(target) && !refused.isActive)
                #expect(mismatch.attemptedHides == rejected.dispatched && !mismatch.visibility.contains(true))
                #expect(mismatch.violations.isEmpty && mismatch.acquiredBy == nil)
                try verifyCompletionCut(rejected, initial: initial)
                try verifyRejectedBinding(mismatch, refused, initial: initial)
                for step in Effects.Step.allCases {
                    for failure in Effects.SaveFailure.allCases {
                        let state = Effects(initial)
                        state.traceCompletion = true
                        state.completionFault = (position, step, failure)
                        let failed = state.controller()
                        failed.setEnabled(true)
                        let cut = try #require(state.interruptedCompletion)
                        #expect(cut.dispatched.count == position && state.attemptedHides == cut.dispatched)
                        #expect(!failed.isActive && !state.visibility.contains(true) && state.violations.isEmpty)
                        try verifyCompletionCut(cut, initial: initial)
                        // The surviving process may have compensated. Its final image
                        // must also support a cold retry without any further takeover.
                        let cold = Effects(state.image)
                        let retry = cold.controller(owner: 360)
                        retry.restore(onlyFor: nil, activation: nil)
                        if let proposal = retry.ambiguity {
                            let receipts = state.durable[Self.completedKey] as? [String] ?? []
                            #expect(
                                proposal.key == cut.dispatched.last && (!receipts.contains(proposal.key) || !Self.bound(state.durable, proposal.key)))
                            retry.resolve(proposal, as: .restoreOriginal)
                        }
                        #expect(!retry.hasPendingRecovery && cold.cleared && cold.domain == initial)
                        #expect(cold.attemptedHides.isEmpty && cold.violations.isEmpty && cold.checked)
                        if step == .bind {
                            try verifyRejectedBinding(state, failed, initial: initial)
                        } else {
                            for callback in state.retries { callback() }
                        }
                        #expect(state.attemptedHides == cut.dispatched && !failed.isActive)
                        #expect(!state.visibility.contains(true) && state.violations.isEmpty)
                    }
                }
            }
            controller.stop()
        }
    }

    @Test func ambiguityRequiresRevalidation() throws {
        enum Change: CaseIterable {
            case preference, owner, activation, evidence, locked, dirty, failed, live, pending, completed, binding, retirement, restoring
        }
        let source = Effects(Self.original)
        let first = source.controller()
        first.setEnabled(true)
        let cut = try #require(source.crashes.first)
        let key = try #require(source.writes.first)
        for change in Change.allCases {
            for restore in [true, false] {
                let state = Effects(cut)
                state.live = []
                let cache = Effects.ProcessCache(cut.journal)
                let controller = state.controller(owner: 240, cache: cache)
                controller.restore(onlyFor: nil, activation: nil)
                let proposal = try #require(controller.ambiguity)
                try #require(proposal.key == key && state.writes.isEmpty)
                let approved = state.image
                switch change {
                case .preference: state.domain[key] = Self.original[key]
                case .owner: state.durable[Self.ownerKey] = 720
                case .activation: state.durable[Self.activationKey] = UUID().uuidString
                case .evidence: state.durable["desktopFirstOriginalsSHA256"] = Data([7])
                case .locked: state.acquiredBy = UUID()
                case .dirty: cache.unsaved = true
                case .failed: cache.failed = true
                case .live: state.live = [120]
                case .pending: state.durable[Self.pendingKey] = "HideDesktop" == key ? Self.finder : "HideDesktop"
                case .completed: state.durable[Self.completedKey] = [key]
                case .binding: state.durable[Self.receiptKey(key)] = UUID().uuidString
                case .retirement: state.durable[Self.retiredKey] = [key: UUID().uuidString]
                case .restoring: state.durable[Self.restoringKey] = [key: UUID().uuidString]
                }
                let before = state.image
                let saves = state.journalWrites
                let refreshes = cache.refreshes
                let held = state.acquiredBy
                cache.requireFreshReads = true
                controller.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                #expect(state.acquiredBy == held && state.violations.isEmpty)
                #expect(change == .locked || cache.refreshes > refreshes)
                #expect(state.writes.isEmpty && state.restarts == 0 && state.domain == before.domain)
                #expect(state.journalWrites == saves && NSDictionary(dictionary: before.journal).isEqual(to: state.durable))
                #expect(!state.cleared && !state.presented)
                // Recreate the exact reviewed state. The rejected proposal is still spent,
                // including when the failed attempt never obtained the lock.
                state.acquiredBy = nil
                state.durable = approved.journal
                state.domain = approved.domain
                state.live = []
                cache.failed = false
                cache.unsaved = false
                cache.values = approved.journal
                controller.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                controller.resolve(proposal, as: restore ? .keepCurrent : .restoreOriginal)
                #expect(state.journalWrites == saves && state.writes.isEmpty && state.restarts == 0)
                #expect(state.domain == approved.domain && NSDictionary(dictionary: approved.journal).isEqual(to: state.durable))
                controller.restore(onlyFor: nil, activation: nil)
                let renewed = try #require(controller.ambiguity)
                #expect(renewed != proposal && renewed.key == key && renewed.current == proposal.current)
                #expect(renewed.original == proposal.original && controller.hasPendingRecovery)
                #expect(state.writes.isEmpty && state.restarts == 0)
                let refreshed = state.image
                let refreshedWrites = state.journalWrites
                let refreshedSyncs = cache.synchronizations
                for staleChoice in [DesktopRecoveryController.Resolution.keepCurrent, .restoreOriginal] {
                    controller.resolve(proposal, as: staleChoice)
                    #expect(controller.ambiguity == renewed && controller.hasPendingRecovery)
                    #expect(state.domain == refreshed.domain && state.writes.isEmpty && state.restarts == 0)
                    #expect(state.journalWrites == refreshedWrites && cache.synchronizations == refreshedSyncs)
                    #expect(NSDictionary(dictionary: refreshed.journal).isEqual(to: state.durable))
                    #expect(NSDictionary(dictionary: refreshed.journal).isEqual(to: state.pending))
                    #expect(!state.presented && state.acquiredBy == nil && state.violations.isEmpty)
                }
                controller.resolve(renewed, as: restore ? .restoreOriginal : .keepCurrent)
                #expect(state.writes == (restore ? [key] : []) && !controller.hasPendingRecovery)
                #expect(state.domain == (restore ? Self.original : approved.domain))
                #expect(state.pausedAfterRecovery && state.acquiredBy == nil && state.violations.isEmpty)
            }
        }
        // A refused restoration cannot silently count as a successful decision.
        let retry = Effects(cut)
        let trusted = retry.controller(owner: 240)
        trusted.restore(onlyFor: nil, activation: nil)
        let original = try #require(trusted.ambiguity)
        retry.preferenceFault = .ignoreWrites
        trusted.resolve(original, as: .restoreOriginal)
        #expect(retry.writes == [key] && retry.domain == cut.domain && !retry.cleared && trusted.hasPendingRecovery)
        retry.preferenceFault = .none
        trusted.restore(onlyFor: nil, activation: nil)
        let current = try #require(trusted.ambiguity)
        trusted.resolve(current, as: .restoreOriginal)
        requireRecovered(retry, trusted)
    }

    // Cold and surviving controllers must finish the same decision. A preference
    // already restored is not another permission to rewrite it or restart Finder.
    private func finishDecision(
        _ state: Effects, _ controller: DesktopRecoveryController, original: [String: Bool],
        reviewed: [String: Bool], key: String, restore: Bool
    ) throws {
        let before = state.domain
        let writes = state.writes.count
        let restarts = state.restarts
        controller.restore(onlyFor: nil, activation: nil)
        #expect(state.writes.count == writes && state.restarts == restarts && state.domain == before)
        if let retry = controller.ambiguity {
            try #require(retry.key == key && retry.current == reviewed[key] && retry.original == original[key])
            try #require(before == reviewed && controller.hasPendingRecovery)
            controller.resolve(retry, as: restore ? .restoreOriginal : .keepCurrent)
        }
        let needed = restore && before != original
        #expect(Array(state.writes.dropFirst(writes)) == (needed ? [key] : []))
        #expect(state.restarts == restarts + (needed && key == Self.finder ? 1 : 0))
        #expect(state.domain == (restore ? original : reviewed))
        #expect(!controller.hasPendingRecovery && controller.ambiguity == nil && state.pausedAfterRecovery)
        #expect(state.checked && state.violations.isEmpty && state.acquiredBy == nil)
        let restart = Effects(state.image)
        let disabled = restart.controller(owner: 720)
        disabled.startIfPreviouslyEnabled(true)
        #expect(!disabled.isActive && restart.writes.isEmpty && restart.restarts == 0)
        #expect(restart.domain == state.domain && restart.pausedAfterRecovery && restart.violations.isEmpty)
    }

    @Test func decisionsSurvivePersistenceFailures() throws {
        let source = Effects(Self.original)
        let active = source.controller()
        active.setEnabled(true)
        try #require(active.isActive && source.crashes.count == Self.keys.count)
        // Capture every key, including absent preferences and Finder's restart boundary.
        for (key, cut) in zip(source.writes, source.crashes) {
            var reviewed = Self.original
            reviewed[key] = cut.domain[key]
            let faults: [Effects.JournalFault] = [
                .decisionSync, .decisionCommitted, .rejectClear, .ignoreClear, .decisionReadback,
            ]
            for restore in [true, false] {
                for fault in faults {
                    let state = Effects(cut)
                    let controller = state.controller(owner: 240)
                    controller.restore(onlyFor: nil, activation: nil)
                    let proposal = try #require(controller.ambiguity)
                    try #require(proposal.key == key && state.domain == reviewed && !state.cleared)
                    state.traceRetirement = true
                    state.journalFault = fault
                    controller.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                    try #require(state.journalFaults > 0)
                    if fault == .decisionReadback { #expect(state.observedCorruption) }
                    #expect(controller.hasPendingRecovery && !state.presented && state.violations.isEmpty)
                    if !restore { #expect(state.domain == reviewed && !state.writes.contains(key)) }
                    let cuts = state.retirementCuts + [state.image]
                    try #require(cuts.count > 1)
                    for image in cuts {
                        // A trusted retry must not be needed to manufacture the pause.
                        // Relaunch directly from the persisted prefix, with opt-in still set.
                        let startup = Effects(image)
                        let automatic = startup.controller(owner: 480)
                        automatic.startIfPreviouslyEnabled(true)
                        #expect(!automatic.isActive && !startup.visibility.contains(true))
                        #expect(startup.domain == image.domain && startup.writes.isEmpty && startup.restarts == 0)
                        #expect(automatic.hasPendingRecovery || startup.pausedAfterRecovery)
                        #expect(startup.violations.isEmpty)
                        let cold = Effects(image)
                        let recovery = cold.controller(owner: 360)
                        try finishDecision(cold, recovery, original: Self.original, reviewed: reviewed, key: key, restore: restore)
                    }
                    state.journalFault = .none
                    state.traceRetirement = false
                    let saves = state.journalWrites
                    let writes = state.writes.count
                    controller.resolve(proposal, as: restore ? .restoreOriginal : .keepCurrent)
                    #expect(state.writes.count == writes && state.journalWrites == saves)
                    try finishDecision(state, controller, original: Self.original, reviewed: reviewed, key: key, restore: restore)
                }
            }

            for fault in [Effects.WriteFailure.synchronization, .invalidReadback] {
                let state = Effects(cut)
                let controller = state.controller(owner: 240)
                controller.restore(onlyFor: nil, activation: nil)
                let proposal = try #require(controller.ambiguity)
                let restarts = state.restarts
                state.faultAtWrite = (state.attemptedRestores.count + 1, false, fault)
                controller.resolve(proposal, as: .restoreOriginal)
                try #require(state.injectedFailures == 1 && state.writes.last == key)
                #expect(controller.hasPendingRecovery && !state.cleared && state.restarts == restarts)
                #expect(state.violations.isEmpty && !state.presented)
                // A failed sync can expose either the previous or the new value after process loss.
                for domain in [reviewed, Self.original] {
                    let cold = Effects(domain, journal: state.durable)
                    let recovery = cold.controller(owner: 360)
                    try finishDecision(cold, recovery, original: Self.original, reviewed: reviewed, key: key, restore: true)
                }
                try finishDecision(state, controller, original: Self.original, reviewed: reviewed, key: key, restore: true)
            }
        }
        active.stop()
    }

    private func verifyRetirementRefresh() throws {
        let session = Effects(Self.original)
        let controller = session.controller()
        controller.setEnabled(true)
        try #require(controller.isActive)
        let active = session.image
        let identity = try #require(session.activation)
        session.traceRestore = true
        controller.stop()
        try #require(session.confirmedRetirements.count == Self.keys.count && session.violations.isEmpty)
        let order = session.attemptedRestores
        for position in 1...order.count {
            let partial = session.confirmedRetirements[position - 1]
            let receipts = try #require(partial.journal[Self.retiredKey] as? [String: String])
            try #require(receipts.keys.sorted() == order.prefix(position).sorted())
            var pairs = [(partial, active), (active, partial)]
            if position > 1 {
                let prior = session.confirmedRetirements[position - 2]
                pairs += [(prior, partial), (partial, prior)]
            }
            for (disk, other) in pairs {
                #expect(!DesktopRecoveryStore.matchesPersistedJournal(cached: { other.journal[$0] }, persisted: disk.journal))
                // No second changed field may disguise a missing live refresh comparison.
                for field in Set(disk.journal.keys).union(other.journal.keys) {
                    var isolated = disk.journal
                    isolated[field] = other.journal[field]
                    if NSDictionary(dictionary: disk.journal).isEqual(to: isolated) { continue }
                    #expect(!DesktopRecoveryStore.matchesPersistedJournal(cached: { isolated[$0] }, persisted: disk.journal))
                    #expect(!DesktopRecoveryStore.matchesPersistedJournal(cached: { disk.journal[$0] }, persisted: isolated))
                }
                var stale = disk.journal
                stale[Self.retiredKey] = other.journal[Self.retiredKey]
                let settled = disk.journal[Self.retiredKey] as? [String: String] ?? [:]
                for route in [RestoreRoute.trusted, .sentinel, .startup] {
                    let state = Effects(disk)
                    let choice = order.last { settled[$0] != nil }
                    if let choice { state.domain[choice] = choice != Self.finder }
                    let before = state.domain
                    let cache = Effects.ProcessCache(stale)
                    cache.compareOnly = true
                    cache.requireFreshReads = true
                    let recovery = state.controller(owner: 360, cache: cache)
                    switch route {
                    case .trusted: recovery.restore(onlyFor: nil, activation: nil)
                    case .sentinel: recovery.restore(onlyFor: 120, activation: identity)
                    case .startup: recovery.startIfPreviouslyEnabled(true)
                    }
                    #expect(cache.refreshes > 0 && cache.synchronizations == 0 && state.journalWrites == 0)
                    #expect(state.writes.isEmpty && state.restarts == 0 && state.domain == before)
                    #expect(!recovery.isActive && !state.visibility.contains(true) && state.activations.isEmpty)
                    #expect(state.acquiredBy == nil && state.violations.isEmpty)
                    #expect(NSDictionary(dictionary: disk.journal).isEqual(to: state.durable))
                    #expect(NSDictionary(dictionary: disk.journal).isEqual(to: state.pending))
                    #expect(NSDictionary(dictionary: stale).isEqual(to: cache.values))
                    let attempts = cache.refreshes
                    cache.values = disk.journal
                    try finishOrdinaryRestore(state, recovery, initial: Self.original, preserve: choice)
                    #expect(cache.refreshes > attempts)
                }
            }
        }
    }

    @Test func liveRefreshComparesAllTypedEvidence() throws {
        try verifyRetirementRefresh()
        func matches(_ cached: [String: Any], _ persisted: [String: Any]) -> Bool {
            DesktopRecoveryStore.matchesPersistedJournal(cached: { cached[$0] }, persisted: persisted)
        }
        let active = try activeImage()
        let journal = active.journal
        let encoded = try PropertyListSerialization.data(fromPropertyList: journal, format: .binary, options: 0)
        let disk = try #require(PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        #expect(matches(journal, disk) && matches(disk, journal))
        var unrelated = disk
        unrelated["independentPreference"] = true
        #expect(matches(journal, unrelated) && matches(unrelated, journal))
        var all = journal
        all[Self.preparingKey] = UUID().uuidString
        all[Self.pendingKey] = Self.finder
        all[Self.completedKey] = ["StandardHideDesktopIcons", "HideDesktop"]
        all["desktopRestorationVerified"] = true
        all[Self.consentKey] = false
        for key in all.keys {
            var other = all
            other.removeValue(forKey: key)
            #expect(!matches(all, other) && !matches(other, all))
        }
        let mismatches: [(String, Any, Any)] = [
            (Self.ownerKey, NSNumber(value: 1), true),
            (Self.ownerKey, 120, NSNumber(value: 120.0)),
            (Self.savedKey, [Self.finder: ["value": true]], [Self.finder: ["value": 1]]),
            ("desktopVisibilityBaseline", ["HideDesktop": false], ["HideDesktop": 0]),
            (Self.completedKey, ["one", "two"], ["two", "one"]),
            (Self.completedKey, [true], [1]),
            (Self.retiredKey, [Self.finder: true], [Self.finder: 1]),
            (Self.restoringKey, [Self.finder: true], [Self.finder: 1]),
            (Self.restoringKey, [Self.finder: UUID().uuidString], [Self.finder: UUID().uuidString]),
            (Self.retiredKey, [Self.finder: UUID().uuidString], [Self.finder: UUID().uuidString]),
            (Self.pendingKey, Self.finder, "HideDesktop"),
            (Self.consentKey, false, 0),
        ]
        for (field, a, b) in mismatches {
            var left = journal, right = journal
            left[field] = a
            right[field] = b
            #expect(!matches(left, right) && !matches(right, left))
        }

        // Exercise the same comparator on the controller's locked live-refresh path.
        let receiptFields = Self.keys.map { Self.receiptKey($0) }
        for field in [Self.ownerKey, Self.savedKey, Self.completedKey, Self.pendingKey, Self.restoringKey] + receiptFields {
            let state = Effects(Self.original)
            let cache = Effects.ProcessCache([:])
            cache.compareOnly = true
            let controller = state.controller(owner: 1, cache: cache)
            controller.setEnabled(true)
            try #require(controller.isActive && controller.isProtected)
            let valid = state.image
            let writes = state.writes.count
            let saves = state.journalWrites
            if field == Self.ownerKey { state.durable[field] = true }
            if field == Self.savedKey {
                var entries = state.originals
                entries[Self.finder] = ["value": NSNumber(value: 1)]
                state.durable[field] = entries
            }
            if field == Self.completedKey { state.durable[field] = [Self.finder] }
            if field == Self.pendingKey { state.durable[field] = Self.finder }
            if field == Self.restoringKey { state.durable[field] = [Self.finder: state.activation?.uuidString ?? ""] }
            if receiptFields.contains(field) { state.durable[field] = UUID().uuidString }
            let attempts = cache.refreshes
            let synchronizations = cache.synchronizations
            cache.requireFreshReads = true
            #expect(!controller.isProtected)
            controller.stop()
            #expect(cache.refreshes >= attempts + 2 && cache.synchronizations == synchronizations)
            #expect(!controller.isActive && controller.hasPendingRecovery)
            #expect(state.writes.count == writes && state.journalWrites == saves && state.domain == valid.domain)
            #expect(state.violations.isEmpty && state.acquiredBy == nil)
            state.durable = valid.journal
            controller.restore(onlyFor: nil, activation: nil)
            requireRecovered(state, controller)
        }
    }

    private func contend(_ state: Effects, _ controller: DesktopRecoveryController) throws {
        state.acquiredBy = UUID()
        controller.startIfPreviouslyEnabled(true)
        state.acquiredBy = nil
        try #require(state.collisions > 0 && controller.hasPendingRecovery)
        try #require(state.writes.isEmpty && state.journalWrites == 0)
    }

    private func activeImage(_ owner: Int32 = 120) throws -> Image {
        let state = Effects(Self.original)
        let controller = state.controller(owner: owner)
        controller.setEnabled(true)
        try #require(controller.isActive && state.protected && state.owner == Int(owner))
        try #require(state.activation != nil && state.violations.isEmpty)
        return state.image
    }

    @Test func contendedStartupAndDamagedOwner() throws {
        for explicit in [true, false] {
            let state = Effects(try legacyImage(finderWasExplicit: explicit))
            state.live = []
            let controller = state.controller(owner: 240)
            try contend(state, controller)
            controller.restore(onlyFor: nil, activation: nil)
            var expected = [
                "StandardHideDesktopIcons": false, "HideDesktop": true, "StageManagerHideWidgets": false,
                "GloballyEnabled": true, "EnableStandardClickToShowDesktop": false,
            ]
            if explicit { expected[Self.finder] = true }
            #expect(state.probes.contains(120) && state.restarts == 1)
            #expect(!controller.hasPendingRecovery && state.domain == expected && state.cleared)
            #expect(state.checked && state.violations.isEmpty)
        }
        let active = try activeImage()
        for contention in [false, true] {
            for missing in [false, true] {
                let state = Effects(active)
                state.live = [120]
                if missing { state.durable.removeValue(forKey: Self.savedKey) } else { state.durable[Self.savedKey] = "malformed" }
                state.pending = state.durable
                let before = state.image
                let controller = state.controller(owner: 240)
                if contention { try contend(state, controller) } else { controller.startIfPreviouslyEnabled(true) }
                controller.restore(onlyFor: nil, activation: nil)
                #expect(!controller.isActive && state.probes.contains(120))
                #expect(state.writes.isEmpty && state.journalWrites == 0 && state.restarts == 0)
                #expect(before.domain == state.domain && NSDictionary(dictionary: before.journal).isEqual(to: state.durable))
                state.live = []
                controller.restore(onlyFor: nil, activation: nil)
                requireRecovered(state, controller)
            }
        }
        for key in [Self.ownerKey, Self.activationKey] {
            let state = Effects(active)
            state.live = []
            state.durable.removeValue(forKey: key)
            state.pending = state.durable
            let controller = state.controller(owner: 240)
            try contend(state, controller)
            controller.restore(onlyFor: nil, activation: nil)
            #expect(state.restarts == 1)
            requireRecovered(state, controller)
        }
    }

    @Test func failedTransferRetainsExactAuthority() throws {
        let active = try activeImage()
        let faults: [Effects.JournalFault] = [.loseActivation, .retainActivation, .retainOwner]
        for adopting in [false, true] {
            for fault in faults where adopting || fault == .loseActivation {
                for successor: Int32? in [nil, 240, 360] {
                    let state = adopting ? Effects(active) : Effects(Self.original)
                    let prior = state.activation
                    let previous = state.domain
                    state.live = [240]
                    state.corruptWhenOwnedBy = 240
                    state.journalFault = fault
                    if adopting { state.preferenceFault = .ignoreWrites }
                    let controller = state.controller(owner: 240)
                    controller.setEnabled(true)
                    try #require(state.journalFaults == 1 && !controller.isActive && controller.hasPendingRecovery)
                    try #require(state.domain == previous && state.restarts == 0 && !state.presented)
                    try #require(state.owner == (fault == .retainOwner ? 120 : 240))
                    if fault == .loseActivation { try #require(state.activation == nil) }
                    if fault == .retainActivation { try #require(state.activation == prior) }
                    if fault == .retainOwner { try #require(state.activation != nil && state.activation != prior) }
                    if adopting { try #require(!state.attemptedRestores.isEmpty) } else { try #require(state.writes.isEmpty) }
                    state.journalFault = .none
                    state.preferenceFault = .none
                    if let successor {
                        let replacement = try activeImage(successor)
                        state.domain = replacement.domain
                        state.pending = replacement.journal
                        state.durable = replacement.journal
                        state.live?.insert(successor)
                        let writes = state.writes.count
                        let saves = state.journalWrites
                        for _ in 0..<2 {
                            controller.restore(onlyFor: nil, activation: nil)
                            #expect(state.domain == replacement.domain && state.writes.count == writes && state.restarts == 0)
                            #expect(state.journalWrites == saves && state.violations.isEmpty)
                            #expect(NSDictionary(dictionary: replacement.journal).isEqual(to: state.durable))
                            #expect(NSDictionary(dictionary: replacement.journal).isEqual(to: state.pending))
                        }
                    } else {
                        if fault == .retainOwner {
                            let torn = state.image
                            let saves = state.journalWrites
                            let writes = state.writes.count
                            state.live?.insert(120)
                            controller.restore(onlyFor: nil, activation: nil)
                            #expect(state.writes.count == writes && state.journalWrites == saves)
                            #expect(controller.hasPendingRecovery && state.domain == torn.domain)
                            #expect(NSDictionary(dictionary: torn.journal).isEqual(to: state.durable))
                            state.live?.remove(120)
                        }
                        controller.restore(onlyFor: nil, activation: nil)
                        #expect(state.restarts == (adopting ? 1 : 0))
                        if !adopting { #expect(state.writes.isEmpty) }
                        requireRecovered(state, controller)
                    }
                }
            }
        }
    }

    @Test func failedPreparationPreservesUserChoices() throws {
        enum Route { case automatic, explicit, cold, startup, sentinel }
        let invalid = Effects(Self.original)
        invalid.corruptFirstIntent = true
        let initial = invalid.controller()
        initial.setEnabled(true)
        let rejected = try #require(invalid.rejectedIntent)
        let intended = try #require(rejected.journal[Self.pendingKey] as? String)
        try #require(rejected.journal[Self.preparingKey] != nil && Self.keys.contains(intended))
        #expect(!initial.isActive && invalid.writes.isEmpty && invalid.restarts == 0)
        #expect(!invalid.visibility.contains(true) && invalid.violations.isEmpty)
        let cold = Effects(rejected)
        cold.domain[intended] = intended != Self.finder
        let choice = cold.domain
        let cleanup = cold.controller(owner: 240)
        cleanup.restore(onlyFor: nil, activation: nil)
        #expect(cold.writes.isEmpty && cold.restarts == 0 && cold.domain == choice)
        #expect(!cleanup.hasPendingRecovery && cold.cleared && cold.violations.isEmpty)
        for fault in [Effects.JournalFault.commitThenReject, .dropBaseline, .markerRemoval, .markerOnlyFlush] {
            let removing = fault == .markerRemoval || fault == .markerOnlyFlush
            for route in [Route.automatic, .explicit, .cold, .startup, .sentinel] {
                let state = Effects(Self.original)
                state.live = [120]
                state.corruptWhenOwnedBy = 120
                state.journalFault = fault
                let controller = state.controller()
                controller.setEnabled(true)
                let cut = try #require(state.interruptedSave)
                try #require(!controller.isActive && state.journalFaults == 1)
                try #require(state.writes.isEmpty && state.restarts == 0 && state.domain == Self.original)
                try #require(cut.journal[Self.savedKey] != nil && cut.journal[Self.ownerKey] as? Int == 120)
                if fault == .dropBaseline { try #require(cut.journal["desktopVisibilityBaseline"] == nil) }
                let pending = cut.journal[Self.pendingKey] as? String
                if removing {
                    try #require(cut.journal[Self.preparingKey] == nil && pending != nil && pending == state.preparedIntent)
                    let prepared = try #require(state.checkpoints.last(where: { $0.journal[Self.preparingKey] != nil }))
                    #expect(prepared.journal[Self.pendingKey] as? String == pending)
                    #expect(prepared.journal[Self.preparingKey] as? String == cut.journal[Self.activationKey] as? String)
                    if fault == .markerOnlyFlush {
                        var flushed = prepared.journal
                        flushed.removeValue(forKey: Self.preparingKey)
                        #expect(NSDictionary(dictionary: flushed).isEqual(to: cut.journal))
                    }
                } else {
                    try #require(cut.journal[Self.preparingKey] != nil)
                }
                state.journalFault = .none
                var choices = Self.original
                // A single independent change can exactly mimic a crash during write().
                // Exercise that case as well as a wider set of unrelated user edits.
                if !removing || route != .cold {
                    choices[Self.finder] = false
                    choices["StandardHideWidgets"] = true
                    choices["StandardHideDesktopIcons"] = nil
                }
                if let pending { choices[pending] = pending != Self.finder }
                let live = route == .automatic || route == .explicit
                let target = live ? state : Effects(cut)
                target.domain = choices
                if !live { target.live = [] }
                let recovery = live ? controller : target.controller(owner: 240)
                switch route {
                case .automatic:
                    if controller.hasPendingRecovery { try state.runRetry() } else { #expect(state.cleared && state.retries.isEmpty) }
                case .explicit, .cold: recovery.restore(onlyFor: nil, activation: nil)
                case .startup: recovery.startIfPreviouslyEnabled(true)
                case .sentinel:
                    let id = try #require(target.activation)
                    recovery.restore(onlyFor: 120, activation: id)
                }
                #expect(target.writes.isEmpty && target.restarts == 0 && target.domain == choices)
                #expect(!recovery.isActive && !target.presented && target.violations.isEmpty)
                let later = Effects(target.image)
                later.live = []
                let again = later.controller(owner: 360)
                again.restore(onlyFor: nil, activation: nil)
                if removing && !live {
                    let proposal = try #require(again.ambiguity)
                    #expect(again.hasPendingRecovery && proposal.key == pending && !later.cleared)
                    #expect(proposal.current == choices[proposal.key] && proposal.original == Self.original[proposal.key])
                    again.resolve(proposal, as: .keepCurrent)
                }
                #expect(later.domain == choices && later.writes.isEmpty && later.restarts == 0)
                #expect(later.cleared && !again.hasPendingRecovery && later.violations.isEmpty)
            }
        }
    }

    @Test func failedRestoreRetainsEvidenceForRetry() throws {
        for fault in [Effects.PreferenceFault.unreadable, .syncAfterWrite, .ignoreWrites] {
            let effects = Effects(Self.original)
            let controller = effects.controller()
            controller.setEnabled(true)
            #expect(controller.isActive)
            let before = effects.image
            effects.preferenceFault = fault
            controller.stop()
            #expect(!controller.isActive && !effects.presented)
            #expect(effects.retains(before) && controller.hasPendingRecovery)
            #expect(effects.restarts == 1 && effects.violations.isEmpty)
            if fault != .ignoreWrites { #expect(effects.syncFailures > 0) }
            // If synchronization failed, the prior externally visible values may still be on disk.
            let restarted = Effects(before.domain, journal: effects.durable)
            let recovery = restarted.controller(owner: 240)
            recovery.restore(onlyFor: nil, activation: nil)
            if let key = uncertainRestore(Image(domain: before.domain, journal: effects.durable)) {
                try decideRestore(restarted, recovery, key: key, initial: Self.original)
            }
            requireRecovered(restarted, recovery)
            effects.preferenceFault = .none
            controller.restore(onlyFor: nil, activation: nil)
            requireRecovered(effects, controller)
        }
        let effects = Effects(Self.original)
        let controller = effects.controller()
        controller.setEnabled(true)
        effects.journalFault = .rejectClear
        controller.stop()
        #expect(effects.journalFaults > 0 && !effects.cleared && effects.domain == Self.original)
        let retry = Effects(effects.image)
        let recovery = retry.controller(owner: 240)
        recovery.restore(onlyFor: nil, activation: nil)
        #expect(retry.cleared && retry.writes.isEmpty && retry.restarts == 0)
    }

    @Test func guardAndWatchMustBeReady() {
        for monitor in [Effects.Monitor.sentinel, .preferences] {
            for duringHandshake in [false, true] {
                let effects = Effects(Self.original)
                if duringHandshake { effects.failAtHandshake = monitor } else { effects.failStart = monitor }
                let controller = effects.controller()
                controller.setEnabled(true)
                #expect(effects.starts.contains(monitor))
                #expect(!controller.isActive && effects.running.isEmpty && !effects.visibility.contains(true))
                #expect(effects.cleared && effects.writes.isEmpty && effects.domain == Self.original)
                #expect(effects.restarts == 0 && effects.violations.isEmpty)
                effects.failAtHandshake = nil
                effects.failStart = nil
                controller.setEnabled(true)
                #expect(controller.isActive && effects.presented && effects.protected)
                controller.stop()
                #expect(effects.domain == Self.original && effects.running.isEmpty)
            }
        }
    }

    @Test func lateFailureRestoresAndDisables() throws {
        for monitor in [Effects.Monitor.sentinel, .preferences] {
            let effects = Effects(Self.original)
            let controller = effects.controller()
            controller.setEnabled(true)
            #expect(controller.isActive && effects.protected)
            let old = try #require(effects.failed[monitor]?.last)
            try effects.lose(monitor)
            #expect(!controller.isActive && !effects.presented && effects.running.isEmpty)
            #expect(effects.domain == Self.original && effects.cleared && effects.restarts == 2)
            #expect(effects.violations.isEmpty)
            controller.setEnabled(true)
            let writes = effects.writes.count
            old()
            #expect(controller.isActive && effects.protected && effects.presented)
            #expect(effects.writes.count == writes && effects.owner == 120)
            controller.stop()
        }
    }

    @Test func sentinelLossRearmsUntilRestored() throws {
        for busy in [true, false] {
            let state = Effects(Self.original)
            let controller = state.controller()
            controller.setEnabled(true)
            let active = state.image
            let id = try #require(state.activation)
            let retired = try #require(state.failed[.sentinel]?.last)
            if busy { state.acquiredBy = UUID() }
            state.preferenceFault = .ignoreWrites
            try state.lose(.sentinel)
            #expect(!controller.isActive && !state.presented && controller.hasPendingRecovery)
            #expect(state.running.contains(.sentinel) && state.activations == [id, id])
            #expect(state.retains(active) && state.domain == active.domain && state.retries.count == 1)
            if busy {
                #expect(state.collisions > 0 && state.attemptedRestores.isEmpty)
                state.acquiredBy = nil
            }
            let scheduled = try #require(state.retries.first)
            try state.runRetry()
            #expect(!state.attemptedRestores.isEmpty && state.retains(active))
            #expect(state.running.contains(.sentinel) && !state.presented && state.retries.count == 1)
            state.preferenceFault = .none
            try state.runRetry()
            requireRecovered(state, controller)
            #expect(state.retries.isEmpty)
            controller.setEnabled(true)
            let replacement = state.image
            let writes = state.writes.count
            scheduled()
            retired()
            #expect(state.activation != id && state.retains(replacement) && state.writes.count == writes)
            #expect(state.protected && state.presented && state.retries.isEmpty && state.violations.isEmpty)
            controller.stop()
        }

        let stuck = Effects(Self.original)
        let controller = stuck.controller()
        controller.setEnabled(true)
        let active = stuck.image
        stuck.preferenceFault = .ignoreWrites
        try stuck.lose(.sentinel)
        #expect(stuck.retries.count == 1)
        for _ in 0..<10 where !stuck.retries.isEmpty { try stuck.runRetry() }
        #expect(stuck.retries.isEmpty && stuck.running.contains(.sentinel) && stuck.retains(active))
        #expect(controller.hasPendingRecovery && !stuck.presented && stuck.violations.isEmpty)
        stuck.preferenceFault = .none
        controller.restore(onlyFor: nil, activation: nil)
        requireRecovered(stuck, controller)
    }

    @Test func failedRearmReportsUnprotectedRecovery() throws {
        for launchFails in [true, false] {
            for exhaust in [true, false] {
                let state = Effects(Self.original)
                let controller = state.controller()
                controller.setEnabled(true)
                let active = state.image
                let id = try #require(state.activation)
                try #require(controller.isActive && controller.isProtected && state.protected)
                state.preferenceFault = .ignoreWrites
                if launchFails { state.failStart = .sentinel } else { state.failAtHandshake = .sentinel }
                let exited = try #require(state.failed[.sentinel]?.last)
                state.running.remove(.sentinel)
                #expect(!controller.isProtected)
                exited()
                #expect(state.activations == [id, id] && !state.attemptedRestores.isEmpty)
                #expect(controller.hasPendingRecovery && !controller.isProtected && !controller.isActive)
                #expect(!state.presented && !state.running.contains(.sentinel) && state.retains(active))
                let stale = try #require(state.failed[.sentinel]?.last)
                try state.runRetry()
                #expect(state.activations.count >= 3 && state.activations.allSatisfy { $0 == id })
                #expect(!controller.isProtected && controller.hasPendingRecovery && state.retains(active))
                #expect(!state.presented && !state.running.contains(.sentinel) && state.retries.count == 1)
                if exhaust {
                    for _ in 1..<10 where !state.retries.isEmpty {
                        try state.runRetry()
                        #expect(!controller.isProtected && !controller.isActive && controller.hasPendingRecovery)
                        #expect(!state.presented && state.retains(active) && !state.running.contains(.sentinel))
                    }
                    #expect(state.retries.isEmpty && state.activations.count <= 12)
                    state.preferenceFault = .none
                    controller.restore(onlyFor: nil, activation: nil)
                } else {
                    state.failStart = nil
                    state.failAtHandshake = nil
                    try state.runRetry()
                    #expect(controller.isProtected && state.running.contains(.sentinel) && state.activations.last == id)
                    #expect(controller.hasPendingRecovery && !controller.isActive && !state.presented)
                    stale()
                    #expect(controller.isProtected && state.running.contains(.sentinel) && state.retains(active))
                    state.preferenceFault = .none
                    try state.runRetry()
                }
                requireRecovered(state, controller)
                #expect(!controller.isProtected && state.retries.isEmpty && state.restarts == 2)
            }
        }
    }

    @Test func preferenceContentionRetriesSingleChange() throws {
        for notifications in [1, 4] {
            let state = Effects(Self.original)
            let controller = state.controller()
            controller.setEnabled(true)
            let changed = try #require(state.changes.last)
            let key = "StageManagerHideWidgets"
            state.domain[key] = false
            let writes = state.writes.count
            state.acquiredBy = UUID()
            for _ in 0..<notifications { changed() }
            #expect(state.collisions > 0 && state.writes.count == writes && state.retries.count == 1)
            let stale = try #require(state.retries.first)
            try state.runRetry()
            #expect(state.writes.count == writes && state.retries.count == 1)
            state.acquiredBy = nil
            try state.runRetry()
            var expected = Self.original
            expected[key] = false
            #expect(state.domain == expected && state.cleared && state.checked && state.retries.isEmpty)
            #expect(!state.writes.dropFirst(writes).contains(key) && !state.presented && !controller.isActive)
            #expect(state.running.isEmpty && state.violations.isEmpty)
            let restart = Effects(state.image)
            let next = restart.controller(owner: 240)
            next.startIfPreviouslyEnabled(true)
            #expect(!next.isActive && restart.domain == expected && restart.writes.isEmpty)
            controller.setEnabled(true)
            let replacement = state.image
            let attempts = state.acquisitions
            stale()
            changed()
            #expect(controller.isActive && state.protected && state.retains(replacement))
            #expect(state.acquisitions == attempts && state.retries.isEmpty && state.violations.isEmpty)
            controller.stop()
        }
    }

    @Test func optInAndTeardownAreIdempotent() {
        let effects = Effects(Self.original)
        let controller = effects.controller()
        controller.setEnabled(false)
        #expect(effects.starts.isEmpty && effects.writes.isEmpty && !effects.presented)
        controller.setEnabled(true)
        controller.setEnabled(true)
        #expect(effects.starts.count == 2 && effects.protected && effects.presented)
        #expect(effects.restarts == 1 && effects.writes.sorted() == Self.keys.sorted())
        #expect(effects.domain[Self.finder] == false)
        #expect(DesktopEnvironment.inspect(read: { _, key in effects.domain[key] }).isReady)
        for key in Self.keys.dropFirst() { #expect(effects.domain[key] == true) }
        controller.setEnabled(false)
        #expect(!controller.isActive && !effects.presented && effects.running.isEmpty)
        #expect(effects.stops.count == 2 && effects.cleared && effects.domain == Self.original)
        let writes = effects.writes.count
        controller.stop()
        controller.stop()
        #expect(effects.stops.count == 2 && effects.restarts == 2 && effects.writes.count == writes)
        #expect(effects.violations.isEmpty)
    }

    // Literal keys and an in-memory property list preserve the pre-UUID wire format across upgrades.
    // The old engine never recorded HideDesktop here because it was already hidden.
    private func legacyImage(
        finderWasExplicit: Bool, includeOwner: Bool = true, numeric: (finder: NSNumber, icons: NSNumber)? = nil
    ) throws -> Image {
        var saved: [String: [String: Any]] = [
            "CreateDesktop": finderWasExplicit ? ["value": true] : [:],
            "StandardHideDesktopIcons": ["value": false],
            "StandardHideWidgets": [:],
            "StageManagerHideWidgets": ["value": false],
        ]
        if let numeric {
            saved["CreateDesktop"] = ["value": numeric.finder]
            saved["StandardHideDesktopIcons"] = ["value": numeric.icons]
        }
        var journal: [String: Any] = ["desktopModeReplacedSettings": saved]
        if includeOwner { journal["desktopModeReplacedSettingsOwner"] = 120 }
        let bytes = try PropertyListSerialization.data(fromPropertyList: journal, format: .binary, options: 0)
        let decoded = try PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)
        let hidden = [
            "CreateDesktop": false, "StandardHideDesktopIcons": true, "HideDesktop": true,
            "StandardHideWidgets": true, "StageManagerHideWidgets": true,
            "GloballyEnabled": true, "EnableStandardClickToShowDesktop": false,
        ]
        return Image(domain: hidden, journal: try #require(decoded as? [String: Any]))
    }

    private func verifySentinelRefusal(_ image: Image, requests: [(Int32?, UUID?)]) {
        for (pid, activation) in requests {
            let state = Effects(image)
            let retired = state.controller(owner: 480)
            retired.restore(onlyFor: pid, activation: activation)
            #expect(state.writes.isEmpty && state.restarts == 0 && state.journalWrites == 0)
            #expect(state.domain == image.domain && NSDictionary(dictionary: image.journal).isEqual(to: state.durable))
            #expect(NSDictionary(dictionary: image.journal).isEqual(to: state.pending))
            #expect(state.starts.isEmpty && state.stops.isEmpty && state.visibility.isEmpty)
            #expect(state.acquiredBy == nil && state.violations.isEmpty)
        }
    }

    private func verifyLegacySentinelRefusal(_ image: Image) {
        verifySentinelRefusal(
            image,
            requests: [
                (120, nil), (120, UUID()), (240, nil), (240, UUID()), (nil, UUID()),
            ])
    }

    @Test func legacyJournalRecoversWithoutSentinelAuthority() throws {
        for explicit in [false, true] {
            let old = try legacyImage(finderWasExplicit: explicit)
            #expect(Set(old.journal.keys) == ["desktopModeReplacedSettings", "desktopModeReplacedSettingsOwner"])
            verifyLegacySentinelRefusal(old)
            var expected = [
                "StandardHideDesktopIcons": false, "HideDesktop": true, "StageManagerHideWidgets": false,
                "GloballyEnabled": true, "EnableStandardClickToShowDesktop": false,
            ]
            if explicit { expected["CreateDesktop"] = true }
            for disabledStartup in [true, false] {
                let state = Effects(old)
                let recovery = state.controller(owner: 240)
                if disabledStartup {
                    recovery.startIfPreviouslyEnabled(false)
                } else {
                    recovery.restore(onlyFor: nil, activation: nil)
                }
                #expect(!recovery.isActive && !recovery.hasPendingRecovery && state.acquisitions > 0)
                #expect(state.domain == expected && state.restarts == 1)
                #expect(state.writes.sorted() == Self.keys.filter { $0 != "HideDesktop" }.sorted())
                #expect(state.attemptedHides.isEmpty && state.starts.isEmpty && !state.visibility.contains(true))
                #expect(state.durable["desktopModeReplacedSettings"] == nil)
                #expect(state.durable["desktopModeReplacedSettingsOwner"] == nil)
                #expect(state.cleared && state.checked && state.violations.isEmpty)
                let restart = Effects(state.image)
                let again = restart.controller(owner: 360)
                again.restore(onlyFor: nil, activation: nil)
                #expect(restart.domain == expected && restart.writes.isEmpty && restart.restarts == 0)
                #expect(restart.cleared && !again.hasPendingRecovery)
            }
        }

        // The previous engine saved its PID last, so a crash could also leave only the originals.
        let partial = try legacyImage(finderWasExplicit: false, includeOwner: false)
        verifyLegacySentinelRefusal(partial)
        let state = Effects(partial)
        let recovery = state.controller(owner: 240)
        recovery.restore(onlyFor: nil, activation: nil)
        if recovery.hasPendingRecovery {
            let prior = try #require(partial.journal["desktopModeReplacedSettings"] as? NSDictionary)
            #expect(prior.isEqual(to: state.originals) && state.domain == partial.domain)
            #expect(state.writes.isEmpty && state.restarts == 0)
        } else {
            #expect(
                state.domain == [
                    "StandardHideDesktopIcons": false, "HideDesktop": true, "StageManagerHideWidgets": false,
                    "GloballyEnabled": true, "EnableStandardClickToShowDesktop": false,
                ])
            #expect(state.cleared && state.checked && state.restarts == 1)
        }
        #expect(!state.visibility.contains(true) && state.violations.isEmpty)
    }

    @Test func legacyNumericOriginalsSurviveUpgrade() throws {
        let inputs: [(NSNumber, NSNumber)] = [
            (NSNumber(value: 1), NSNumber(value: 0)), (NSNumber(value: 1.0), NSNumber(value: 0.0)),
        ]
        for (one, zero) in inputs {
            let image = try legacyImage(finderWasExplicit: true, numeric: (one, zero))
            verifyLegacySentinelRefusal(image)
            let state = Effects(image)
            let recovery = state.controller(owner: 240)
            let originals = state.originals
            recovery.restore(onlyFor: nil, activation: nil)
            #expect(state.cleared && state.checked && !recovery.hasPendingRecovery)
            #expect(
                state.domain == [
                    "CreateDesktop": true, "StandardHideDesktopIcons": false, "HideDesktop": true,
                    "StageManagerHideWidgets": false, "GloballyEnabled": true, "EnableStandardClickToShowDesktop": false,
                ])
            #expect(state.restarts == 1 && state.violations.isEmpty && state.attemptedHides.isEmpty)
            #expect(state.writes.sorted() == Self.keys.filter { $0 != "HideDesktop" }.sorted())
            #expect(Set(state.numericValues.keys) == [Self.finder, "StandardHideDesktopIcons"])
            for key in [Self.finder, "StandardHideDesktopIcons"] {
                let original = try #require(originals[key]?["value"] as? NSNumber)
                let restored = try #require(state.numericValues[key])
                #expect(CFGetTypeID(original) == CFNumberGetTypeID())
                #expect(original.doubleValue == restored.doubleValue)
                #expect(CFNumberIsFloatType(original) == CFNumberIsFloatType(restored))
            }
        }
        for invalid in [NSNumber(value: 2), NSNumber(value: 0.5)] {
            let image = try legacyImage(finderWasExplicit: true, numeric: (1, invalid))
            let state = Effects(image)
            let recovery = state.controller(owner: 240)
            recovery.restore(onlyFor: nil, activation: nil)
            #expect(recovery.hasPendingRecovery && state.writes.isEmpty && state.restarts == 0)
            #expect(state.domain == image.domain && NSDictionary(dictionary: image.journal).isEqual(to: state.durable))
            #expect(state.violations.isEmpty)
        }
    }

    private func verifyLegacyRetirement() throws {
        let icons = "StandardHideDesktopIcons"
        let widget = "StandardHideWidgets"
        for one in [NSNumber(value: 1), NSNumber(value: 1.0)] {
            let old = try legacyImage(finderWasExplicit: true, numeric: (one, 0))
            let state = Effects(old)
            let live = state.controller(owner: 240)
            state.ignoredKey = widget
            live.restore(onlyFor: nil, activation: nil)
            try #require(live.hasPendingRecovery && state.domain[icons] == false && state.domain[widget] == true)
            #expect(state.writes.filter { $0 == icons }.count == 1 && state.verifiedRestores.contains(icons))
            #expect(state.activation == nil && state.owner == 120)
            #expect(DesktopRecoveryStore.equal(old.journal[Self.savedKey], state.durable[Self.savedKey]))
            state.domain[icons] = true
            state.numericValues[icons] = nil
            state.ignoredKey = nil
            verifyLegacySentinelRefusal(state.image)
            let cold = Effects(state.image)
            for (env, recovery) in [(state, live), (cold, cold.controller(owner: 360))] {
                let prior = env.writes.count
                recovery.restore(onlyFor: nil, activation: nil)
                #expect(!recovery.hasPendingRecovery && env.checked && env.pausedAfterRecovery)
                #expect(env.domain[icons] == true && !env.writes.dropFirst(prior).contains(icons))
                #expect(env.domain[widget] == nil && env.domain[Self.finder] == true && env.restarts == 1)
                let number = try #require(env.numericValues[Self.finder])
                #expect(CFGetTypeID(number) == CFNumberGetTypeID() && CFNumberIsFloatType(number) == CFNumberIsFloatType(one))
                #expect(env.violations.isEmpty)
                let next = Effects(env.image)
                next.controller(owner: 480).startIfPreviouslyEnabled(true)
                #expect(next.domain == env.domain && next.writes.isEmpty && next.restarts == 0 && next.pausedAfterRecovery)
            }
        }
    }

    @Test func legacyJournalPreservesChoicesAndRetry() throws {
        try verifyLegacyRetirement()
        let old = try legacyImage(finderWasExplicit: true)
        let prior = try #require(old.journal["desktopModeReplacedSettings"] as? NSDictionary)
        var changed = old.domain
        changed.removeValue(forKey: "CreateDesktop")
        changed.removeValue(forKey: "StandardHideDesktopIcons")
        changed["StandardHideWidgets"] = false
        var expected = changed
        expected["StageManagerHideWidgets"] = false
        for fault in [Effects.PreferenceFault.unreadable, .ignoreWrites] {
            let state = Effects(changed, journal: old.journal)
            state.preferenceFault = fault
            let recovery = state.controller(owner: 240)
            recovery.restore(onlyFor: nil, activation: nil)
            #expect(recovery.hasPendingRecovery && !recovery.isActive && state.restarts == 0)
            #expect(state.domain == changed && prior.isEqual(to: state.originals))
            #expect(state.writes.allSatisfy { $0 == "StageManagerHideWidgets" })
            if fault == .unreadable {
                #expect(state.syncFailures > 0 && state.writes.isEmpty)
            } else {
                #expect(!state.writes.isEmpty)
            }
            let restart = Effects(state.image)
            state.preferenceFault = .none
            for (env, retry) in [(state, recovery), (restart, restart.controller(owner: 360))] {
                let count = env.writes.count
                retry.restore(onlyFor: nil, activation: nil)
                #expect(env.domain == expected && env.cleared && env.checked && !retry.hasPendingRecovery)
                #expect(Array(env.writes.dropFirst(count)) == ["StageManagerHideWidgets"])
                #expect(env.restarts == 0 && env.starts.isEmpty && env.violations.isEmpty)
                let paused = Effects(env.image)
                let startup = paused.controller(owner: 480)
                startup.startIfPreviouslyEnabled(true)
                #expect(!startup.isActive && !paused.visibility.contains(true) && paused.domain == expected)
                #expect(paused.writes.isEmpty && paused.restarts == 0)
                startup.setEnabled(true)
                #expect(startup.isActive && paused.protected)
                startup.stop()
                #expect(paused.domain == expected && paused.cleared && paused.violations.isEmpty)
            }
        }
    }

    @Test func activationPairSurvivesProcessTakeover() throws {
        let original = Effects(Self.original)
        let first = original.controller(owner: 100)
        first.setEnabled(true)
        let retired = try #require(original.activation)
        let takeover = Effects(original.image)
        let next = takeover.controller(owner: 200)
        next.startIfPreviouslyEnabled(true)
        let current = try #require(takeover.activation)
        #expect(next.isActive && current != retired && takeover.owner == 200)
        #expect(takeover.originals["StandardHideDesktopIcons"]?["value"] as? Bool == false)
        #expect(takeover.violations.isEmpty && original.violations.isEmpty)
        let active = takeover.image
        verifySentinelRefusal(
            active,
            requests: [
                (100, nil), (200, nil), (nil, current), (100, retired), (100, current), (200, retired),
            ])
        var altered = active.journal
        var entries = takeover.originals
        entries["StandardHideDesktopIcons"] = ["value": NSNumber(value: 0)]
        altered[Self.savedKey] = entries
        verifySentinelRefusal(Image(domain: active.domain, journal: altered), requests: [(200, current)])
        let watcher = Effects(active)
        let guardProcess = watcher.controller(owner: 480)
        guardProcess.restore(onlyFor: 200, activation: current)
        #expect(watcher.domain == Self.original && watcher.cleared && watcher.checked)
        #expect(watcher.restarts == 1 && watcher.violations.isEmpty && !guardProcess.hasPendingRecovery)

        var changed = active.domain
        changed["StandardHideDesktopIcons"] = false
        let restart = Effects(changed, journal: active.journal)
        let recovery = restart.controller(owner: 300)
        recovery.startIfPreviouslyEnabled(true)
        #expect(!recovery.isActive && restart.domain == Self.original && restart.cleared)
        #expect(!restart.writes.contains("StandardHideDesktopIcons") && restart.attemptedHides.isEmpty)
        #expect(restart.violations.isEmpty && !restart.visibility.contains(true))
    }

    @Test func staleOwnerCannotRestore() {
        let effects = Effects(Self.original)
        let first = effects.controller()
        first.setEnabled(true)
        let next = Effects(effects.image)
        let second = next.controller(owner: 240)
        second.setEnabled(true)
        #expect(second.isActive && next.owner == 240)
        let owners: [Any?] = [240, nil, "120"]
        for owner in owners {
            var journal = next.durable
            journal[Self.ownerKey] = owner
            let oldWatcher = Effects(next.domain, journal: journal)
            let stale = oldWatcher.controller()
            stale.restore(onlyFor: 120, activation: oldWatcher.activation)
            #expect(oldWatcher.writes.isEmpty && oldWatcher.journalWrites == 0 && oldWatcher.restarts == 0)
            #expect(!oldWatcher.originals.isEmpty && oldWatcher.domain == next.domain)
        }
        second.stop()
        #expect(next.domain == Self.original && next.cleared && next.violations.isEmpty)
        first.stop()
    }

    private func recoverUnverifiedHide(_ state: Effects, _ controller: DesktopRecoveryController, key: String) throws {
        let before = state.domain
        let writes = state.writes.count
        controller.restore(onlyFor: nil, activation: nil)
        if before[key] != Self.original[key] {
            #expect(state.domain[key] == before[key] && !state.writes.dropFirst(writes).contains(key))
            let proposal = try #require(controller.ambiguity)
            #expect(controller.hasPendingRecovery && proposal.key == key && proposal.original == Self.original[key])
            #expect(proposal.current == before[key] && !state.cleared)
            controller.resolve(proposal, as: .restoreOriginal)
        }
        requireRecovered(state, controller)
    }

    @Test func synchronizationAndReadbackAreRequired() throws {
        for fault in [Effects.PreferenceFault.unreadable, .syncAfterWrite, .ignoreWrites] {
            let effects = Effects(Self.original)
            effects.preferenceFault = fault
            let controller = effects.controller()
            controller.setEnabled(true)
            #expect(!controller.isActive && !effects.visibility.contains(true))
            #expect(effects.restarts == 0 && effects.violations.isEmpty)
            switch fault {
            case .unreadable:
                #expect(effects.syncFailures > 0 && effects.writes.isEmpty && effects.cleared)
            case .syncAfterWrite:
                #expect(effects.syncFailures > 0 && !effects.writes.isEmpty && !effects.cleared)
            case .ignoreWrites:
                #expect(!effects.writes.isEmpty && effects.domain == Self.original)
            case .none:
                Issue.record("Expected an injected preference failure")
            }
            let restart = Effects(effects.image)
            effects.preferenceFault = .none
            let cold = restart.controller(owner: 240)
            if fault == .syncAfterWrite {
                let key = try #require(effects.attemptedHides.first)
                try recoverUnverifiedHide(restart, cold, key: key)
            } else {
                cold.restore(onlyFor: nil, activation: nil)
                requireRecovered(restart, cold)
            }
            // Only the original controller observed actual dispatch. It may retry
            // verified rollback under the original lock and ownership checks.
            controller.restore(onlyFor: nil, activation: nil)
            if let proposal = controller.ambiguity { controller.resolve(proposal, as: .restoreOriginal) }
            requireRecovered(effects, controller)
        }
        // Finder being off masks this item key in the aggregate environment.
        // An accepted sync and a ready aggregate cannot replace per-key verification.
        let partial = Effects(Self.original)
        partial.ignoredKey = "HideDesktop"
        let refused = partial.controller()
        refused.setEnabled(true)
        #expect(partial.writes.contains("HideDesktop"))
        #expect(!refused.isActive && !partial.visibility.contains(true))
        #expect(partial.domain == Self.original && partial.violations.isEmpty)

        let invalid = Effects(Self.original)
        invalid.invalidKey = "StandardHideWidgets"
        let controller = invalid.controller()
        controller.setEnabled(true)
        #expect(!controller.isActive && invalid.writes.isEmpty && invalid.cleared && invalid.restarts == 0)
    }

    @Test func userChangesSurviveRecovery() {
        let effects = Effects([:])
        let controller = effects.controller()
        controller.setEnabled(true)
        #expect(controller.isActive)
        let restart = Effects(effects.image)
        restart.domain[Self.finder] = true
        restart.domain["StandardHideWidgets"] = false
        restart.domain["HideDesktop"] = nil
        let recovery = restart.controller(owner: 240)
        recovery.restore(onlyFor: 120, activation: restart.activation)
        #expect(restart.domain == [Self.finder: true, "StandardHideWidgets": false])
        #expect(Set(restart.writes) == ["StandardHideDesktopIcons", "StageManagerHideWidgets"])
        #expect(restart.restarts == 0 && restart.cleared && restart.violations.isEmpty)
        controller.stop()
    }

    private func verifyLiveChildRequiresOwnership(successorPID: Int32) throws {
        let shared = Effects(Self.original)
        let first = shared.controller()
        first.setEnabled(true)
        let prior = try #require(shared.activation)
        try #require(first.isActive && first.isProtected && shared.protected)
        let successor = Effects([:])
        let next = shared.controller(owner: successorPID, monitors: successor)
        next.startIfPreviouslyEnabled(true)
        let current = try #require(shared.activation)
        try #require(current != prior && shared.owner == Int(successorPID))
        try #require(next.isActive && successor.presented && shared.protected && successor.protected)
        #expect(shared.activations == [prior] && successor.activations == [current])
        let owned = shared.image
        let writes = shared.writes.count
        let saves = shared.journalWrites
        let restarts = shared.restarts
        let presentation = successor.visibility
        let queries = shared.acquisitions
        // Both children still acknowledge health. Only the exact owner may report protection.
        #expect(!first.isProtected)
        #expect(shared.acquisitions > queries && shared.acquiredBy == nil)
        #expect(next.isProtected && shared.protected && successor.protected)
        #expect(shared.domain == owned.domain && shared.writes.count == writes && shared.journalWrites == saves)
        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: shared.durable))
        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: shared.pending))
        first.stop()
        #expect(!first.isProtected && !first.isActive && !shared.presented)
        #expect(next.isProtected && next.isActive && successor.protected && successor.visibility == presentation)
        #expect(shared.domain == owned.domain && shared.writes.count == writes && shared.journalWrites == saves)
        #expect(shared.restarts == restarts && shared.acquiredBy == nil)
        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: shared.durable))
        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: shared.pending))

        // Isolate PID verification from the activation change. Do not grant protection
        // when ownership cannot be checked, even with a still-running acknowledged guard.
        shared.durable[Self.ownerKey] = 720
        shared.pending[Self.ownerKey] = 720
        #expect(shared.activation == current && !next.isProtected && successor.protected)
        #expect(shared.owner == 720 && shared.writes.count == writes && shared.journalWrites == saves)
        shared.durable = owned.journal
        shared.pending = owned.journal
        #expect(next.isProtected)
        let lock = UUID()
        shared.acquiredBy = lock
        #expect(!next.isProtected && shared.acquiredBy == lock)
        shared.acquiredBy = nil
        #expect(next.isProtected && successor.protected && successor.visibility == presentation)
        #expect(shared.writes.count == writes && shared.journalWrites == saves && shared.restarts == restarts)
        next.stop()
        #expect(!next.isProtected && shared.domain == Self.original && shared.cleared)
        #expect(successor.running.isEmpty && !successor.presented && shared.checked)
        #expect(shared.violations.isEmpty && successor.violations.isEmpty)
    }

    private func verifyProtectionRefreshesIndependentCaches() throws {
        let shared = Effects(Self.original)
        let firstCache = Effects.ProcessCache([:])
        let first = shared.controller(cache: firstCache)
        first.setEnabled(true)
        let prior = try #require(shared.activation)
        try #require(first.isActive && first.isProtected && shared.protected)

        let local = Effects([:])
        let nextCache = Effects.ProcessCache(shared.durable)
        let next = shared.controller(owner: 240, monitors: local, cache: nextCache)
        next.startIfPreviouslyEnabled(true)
        let current = try #require(shared.activation)
        try #require(next.isActive && current != prior && shared.owner == 240)
        let owned = shared.image
        let pending = shared.pending
        let writes = shared.writes.count
        let saves = shared.journalWrites
        let restarts = shared.restarts
        let visibility = shared.visibility
        let nextVisibility = local.visibility

        func check(_ controller: DesktopRecoveryController, _ cache: Effects.ProcessCache, expected: Bool) {
            let persisted = shared.durable
            let previous = cache.values
            let attempts = cache.refreshes
            let savesToDisk = cache.synchronizations
            let locks = shared.acquisitions
            cache.requireFreshReads = true
            let protected = controller.isProtected
            cache.requireFreshReads = false
            #expect(protected == expected && shared.acquisitions > locks && shared.acquiredBy == nil)
            #expect(cache.refreshes > attempts && cache.synchronizations == savesToDisk)
            let contents = cache.failed || cache.unsaved ? previous : persisted
            #expect(NSDictionary(dictionary: contents).isEqual(to: cache.values))
            #expect(NSDictionary(dictionary: persisted).isEqual(to: shared.durable))
            #expect(NSDictionary(dictionary: pending).isEqual(to: shared.pending))
            #expect(shared.domain == owned.domain && shared.writes.count == writes && shared.journalWrites == saves)
            #expect(shared.restarts == restarts && shared.visibility == visibility && local.visibility == nextVisibility)
            #expect(shared.protected && local.protected && shared.violations.isEmpty && local.violations.isEmpty)
        }

        // The takeover updated durable storage but not the old process's cached defaults.
        #expect(firstCache.values[Self.ownerKey] as? Int == 120)
        #expect(firstCache.values[Self.activationKey] as? String == prior.uuidString)
        check(first, firstCache, expected: false)
        check(next, nextCache, expected: true)
        for field in [Self.ownerKey, Self.activationKey] {
            // Only disk changes. Both caches still show the acknowledged second child.
            if field == Self.ownerKey { shared.durable[field] = 720 } else { shared.durable[field] = prior.uuidString }
            #expect(NSDictionary(dictionary: owned.journal).isEqual(to: nextCache.values))
            check(next, nextCache, expected: false)
            #expect(NSDictionary(dictionary: owned.journal).isEqual(to: firstCache.values))
            shared.durable = owned.journal
            check(next, nextCache, expected: true)
        }
        // Even a matching cached pair cannot prove ownership if the refresh fails.
        nextCache.failed = true
        check(next, nextCache, expected: false)
        nextCache.failed = false
        check(next, nextCache, expected: true)
        nextCache.unsaved = true
        nextCache.values["unsaved"] = "local edit"
        shared.durable[Self.ownerKey] = 720
        check(next, nextCache, expected: false)
        shared.durable = owned.journal
        nextCache.unsaved = false
        nextCache.values.removeValue(forKey: "unsaved")
        check(next, nextCache, expected: true)
        first.stop()
        #expect(local.protected && next.isProtected && shared.retains(owned))
        next.stop()
        #expect(shared.cleared && shared.domain == Self.original && shared.violations.isEmpty)
    }

    private func verifyDirectRecoveryAfterTakeover() throws {
        enum Route { case sentinel, stop, disable, retry, change }
        enum Refresh { case clean, failed, dirty }
        for pid: Int32 in [120, 240] {
            for route in [Route.sentinel, .stop, .disable, .retry, .change] {
                for refresh in [Refresh.clean, .failed, .dirty] {
                    // Begin each route with a fresh takeover. A preceding status query,
                    // notification or failed stop could otherwise refresh the old cache.
                    let shared = Effects(Self.original)
                    let parentCache = Effects.ProcessCache([:])
                    let first = shared.controller(cache: parentCache)
                    first.setEnabled(true)
                    try #require(first.isActive && shared.protected)
                    let prior = try #require(shared.activation)
                    let changed = try #require(shared.changes.last)
                    let oldExit = try #require(shared.failed[.sentinel]?.last)
                    let childCache = Effects.ProcessCache(shared.durable)
                    let child = shared.controller(owner: 480, monitors: Effects([:]), cache: childCache)
                    let cache = route == .sentinel ? childCache : parentCache
                    let successor = Effects([:])
                    let newCache = Effects.ProcessCache(shared.durable)
                    let next = shared.controller(owner: pid, monitors: successor, cache: newCache)
                    next.startIfPreviouslyEnabled(true)
                    let owned = shared.image
                    try #require(shared.owner == Int(pid) && shared.activation != nil && shared.activation != prior)
                    try #require(successor.protected && successor.presented)
                    try #require(cache.values[Self.ownerKey] as? Int == 120)
                    try #require(cache.values[Self.activationKey] as? String == prior.uuidString)
                    cache.failed = refresh == .failed
                    cache.unsaved = refresh == .dirty
                    if cache.unsaved { cache.values["unsaved"] = "local edit" }
                    let stale = cache.values
                    let attempts = cache.refreshes
                    let syncs = cache.synchronizations
                    let locks = shared.acquisitions
                    let writes = shared.writes.count
                    let saves = shared.journalWrites
                    let restarts = shared.restarts
                    let visibility = successor.visibility
                    let starts = successor.starts
                    let stops = successor.stops
                    cache.requireFreshReads = true
                    switch route {
                    case .sentinel: child.restore(onlyFor: 120, activation: prior)
                    case .stop: first.stop()
                    case .disable: first.setEnabled(false)
                    case .retry: first.restore(onlyFor: nil, activation: nil)
                    case .change: changed()
                    }
                    #expect(shared.acquisitions > locks && shared.acquiredBy == nil)
                    #expect(cache.refreshes > attempts && cache.synchronizations == syncs)
                    let expected = refresh == .clean ? owned.journal : stale
                    #expect(NSDictionary(dictionary: expected).isEqual(to: cache.values))
                    func verifySuccessor() {
                        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: shared.pending))
                        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: shared.durable))
                        #expect(NSDictionary(dictionary: owned.journal).isEqual(to: newCache.values))
                        #expect(shared.domain == owned.domain && shared.writes.count == writes)
                        #expect(shared.journalWrites == saves && shared.restarts == restarts)
                        #expect(successor.visibility == visibility && successor.starts == starts && successor.stops == stops)
                        #expect(successor.protected && successor.presented && successor.retries.isEmpty)
                        #expect(shared.acquiredBy == nil && cache.synchronizations == syncs)
                        #expect(shared.violations.isEmpty && successor.violations.isEmpty)
                    }
                    verifySuccessor()
                    if route == .stop || route == .disable || route == .retry || route == .change {
                        // Retain the same controller. Losing its activation must not confer the
                        // trusted nil/nil authority of a newly launched recovery process.
                        cache.failed = false
                        cache.unsaved = false
                        cache.values.removeValue(forKey: "unsaved")
                        let queued = shared.retries
                        if refresh == .clean && (route == .stop || route == .disable) {
                            #expect(!first.isActive && !shared.presented && shared.running.isEmpty)
                        }
                        first.restore(onlyFor: nil, activation: nil)
                        verifySuccessor()
                        if route == .disable { first.setEnabled(false) } else { first.stop() }
                        verifySuccessor()
                        #expect(!first.isActive && !shared.presented && shared.running.isEmpty)
                        first.restore(onlyFor: nil, activation: nil)
                        verifySuccessor()
                        first.restore(onlyFor: nil, activation: nil)
                        verifySuccessor()
                        first.startIfPreviouslyEnabled(false)
                        verifySuccessor()
                        changed()
                        oldExit()
                        for retry in queued { retry() }
                        verifySuccessor()
                        first.stop()
                        verifySuccessor()
                        #expect(!first.isProtected && !first.isActive && !shared.presented)
                    }
                    cache.requireFreshReads = false
                    // Only now consult the live owner and verify it can still complete restoration.
                    #expect(next.isActive && next.isProtected)
                    next.stop()
                    #expect(shared.domain == Self.original && shared.cleared && shared.checked)
                    #expect(shared.violations.isEmpty && successor.violations.isEmpty)
                }
            }
        }
    }

    @Test func sharedOwnershipSerializesSentinels() throws {
        try verifyDirectRecoveryAfterTakeover()
        try verifyProtectionRefreshesIndependentCaches()
        try verifyLiveChildRequiresOwnership(successorPID: 120)
        try verifyLiveChildRequiresOwnership(successorPID: 240)
        let shared = Effects(Self.original)
        let first = shared.controller()
        first.setEnabled(true)
        let oldActivation = try #require(shared.activation)
        #expect(first.isActive && shared.activations == [oldActivation])
        // The parent died. Its sentinel and the new activation see the same durable journal.
        shared.running.removeAll()
        shared.presented = false
        shared.checkOwnershipInterval = true
        let retired = shared.controller()
        let replacement = shared.controller()
        var overlapped = false
        shared.beforeJournalWrite = {
            overlapped = true
            let snapshot = shared.image
            let writes = shared.writes.count
            let saves = shared.journalWrites
            let restarts = shared.restarts
            retired.restore(onlyFor: 120, activation: oldActivation)
            #expect(shared.domain == snapshot.domain && shared.retains(snapshot))
            #expect(shared.writes.count == writes && shared.journalWrites == saves && shared.restarts == restarts)
        }
        replacement.setEnabled(true)
        let current = try #require(shared.activation)
        #expect(overlapped && shared.collisions > 0 && shared.acquiredBy == nil)
        #expect(replacement.isActive && current != oldActivation && shared.owner == 120)
        #expect(shared.activations.last == current && shared.violations.isEmpty)
        let active = shared.image
        // A UUID alone must never select the trusted nil/nil recovery path.
        verifySentinelRefusal(active, requests: [(nil, current), (nil, oldActivation), (nil, UUID())])
        let writes = shared.writes.count
        let saves = shared.journalWrites
        let attempts = shared.acquisitions
        retired.restore(onlyFor: 120, activation: oldActivation)
        retired.restore(onlyFor: 120, activation: nil)
        #expect(shared.acquisitions > attempts && shared.acquiredBy == nil)
        #expect(shared.retains(active) && shared.domain == active.domain)
        #expect(shared.writes.count == writes && shared.journalWrites == saves)
        #expect(shared.violations.isEmpty && shared.presented)
        for malformed: Any? in [nil, "invalid"] {
            var journal = active.journal
            journal[Self.activationKey] = malformed
            let invalid = Effects(active.domain, journal: journal)
            let sentinel = invalid.controller()
            sentinel.restore(onlyFor: 120, activation: current)
            #expect(invalid.writes.isEmpty && invalid.journalWrites == 0 && invalid.domain == active.domain)
        }
        let sentinelState = Effects(active)
        sentinelState.checkOwnershipInterval = true
        let liveSentinel = sentinelState.controller()
        liveSentinel.restore(onlyFor: 120, activation: current)
        #expect(sentinelState.cleared && sentinelState.domain == Self.original)
        #expect(sentinelState.violations.isEmpty && sentinelState.acquiredBy == nil)
        replacement.stop()
        #expect(shared.domain == Self.original && shared.cleared && shared.violations.isEmpty)
    }

    @Test func journalCorruptionAndClearRetry() {
        for key in Self.keys {
            let broken = Effects(Self.original)
            broken.journalFault = .corruptOne
            broken.corruptKey = key
            let controller = broken.controller()
            controller.setEnabled(true)
            #expect(broken.journalFaults > 0 && !controller.isActive && !broken.visibility.contains(true))
            #expect(broken.writes.isEmpty && broken.restarts == 0 && broken.domain == Self.original)
            #expect(broken.violations.isEmpty)
        }
        for fault in [Effects.JournalFault.rejectClear, .ignoreClear] {
            let effects = Effects(Self.original)
            let controller = effects.controller()
            controller.setEnabled(true)
            #expect(controller.isActive)
            let active = effects.image
            effects.journalFault = fault
            controller.stop()
            #expect(!controller.isActive && controller.hasPendingRecovery && effects.journalFaults > 0)
            #expect(effects.retains(active) && effects.domain == Self.original && effects.violations.isEmpty)
            let crash = Effects(effects.image)
            let writes = effects.writes.count
            let restarts = effects.restarts
            effects.journalFault = .none
            controller.restore(onlyFor: nil, activation: nil)
            #expect(effects.cleared && !controller.hasPendingRecovery && effects.checked)
            #expect(effects.writes.count == writes && effects.restarts == restarts && effects.violations.isEmpty)
            let relaunched = crash.controller(owner: 240)
            relaunched.restore(onlyFor: nil, activation: nil)
            #expect(crash.cleared && crash.writes.isEmpty && crash.restarts == 0 && !relaunched.hasPendingRecovery)
            #expect(crash.domain == Self.original && crash.violations.isEmpty)
        }
    }

    /// A valid journal left pending forever is not recovery. Check durable and cached state,
    /// then make sure a clean retry cannot repeat a restore or a Finder restart.
    private func requireRecovered(_ state: Effects, _ controller: DesktopRecoveryController) {
        #expect(state.domain == Self.original && state.cleared && state.checked)
        #expect(state.pending[Self.ownerKey] == nil && state.pending[Self.activationKey] == nil)
        #expect(state.pending[Self.savedKey] == nil && !controller.hasPendingRecovery)
        #expect(!controller.isActive && !state.presented && state.running.isEmpty)
        let writes = state.writes.count
        let restarts = state.restarts
        controller.restore(onlyFor: nil, activation: nil)
        #expect(state.domain == Self.original && state.cleared && !controller.hasPendingRecovery)
        #expect(state.writes.count == writes && state.restarts == restarts)
        #expect(state.violations.isEmpty && state.acquiredBy == nil)
    }

    @Test func verifiedRecoverySurvivesPartialRetirement() throws {
        let changed = Effects(Self.original)
        let controller = changed.controller()
        controller.setEnabled(true)
        let active = changed.image
        changed.disturbEarlierRestore = true
        controller.stop()
        let key = try #require(changed.disturbedKey)
        #expect(changed.domain[key] == (key != Self.finder))
        try #require(changed.verifiedRestores.contains(key))
        #expect(changed.preferenceReads[key, default: 0] > changed.readsAtDisturbance)
        #expect(changed.attemptedRestores.filter { $0 == key }.count == 1)
        #expect(!controller.isActive && !changed.presented && changed.violations.isEmpty)
        #expect(controller.hasPendingRecovery ? changed.retains(active) : changed.pausedAfterRecovery)
        let restart = Effects(changed.image)
        // The earlier setting was already verified before the independent change.
        // Its original remains evidence, but can no longer authorize another write.
        try finishOrdinaryRestore(restart, restart.controller(owner: 240), initial: Self.original, preserve: key)
        try finishOrdinaryRestore(changed, controller, initial: Self.original, preserve: key)

        for failAgain in [false, true] {
            let state = Effects(Self.original)
            let recovery = state.controller()
            recovery.setEnabled(true)
            let owned = state.image
            state.partialClear = true
            state.rejectCompensation = failAgain
            recovery.stop()
            let cut = try #require(state.interruptedSave)
            #expect(cut.domain == Self.original && cut.journal[Self.savedKey] == nil)
            #expect(cut.journal[Self.ownerKey] as? Int == 120)
            #expect(state.journalFaults == 1 && state.compensationSyncs > 0)
            #expect(recovery.hasPendingRecovery && !state.presented && state.violations.isEmpty)
            if !failAgain {
                #expect(state.retains(owned))
                #expect(Set([Self.savedKey, Self.ownerKey, Self.activationKey]).isSubset(of: state.compensationReads))
            }
            // Both the crash before compensation and the final durable state must be recoverable.
            for image in [cut, state.image] {
                let cold = Effects(image)
                let trusted = cold.controller(owner: 240)
                trusted.restore(onlyFor: nil, activation: nil)
                requireRecovered(cold, trusted)
                #expect(cold.writes.isEmpty && cold.restarts == 0)
            }
            state.partialClear = false
            let writes = state.writes.count
            let restarts = state.restarts
            recovery.restore(onlyFor: nil, activation: nil)
            requireRecovered(state, recovery)
            #expect(state.writes.count == writes && state.restarts == restarts)
        }
    }

    @Test func retirementAndCompensationCrashBoundaries() throws {
        enum Retirement { case normal, compensated, rejected }
        let canonical: Set<String> = [Self.savedKey, Self.ownerKey, Self.activationKey]
        let paused = Effects([:], journal: [Self.consentKey: true])
        #expect(paused.pausedAfterRecovery)
        for key in ["desktopFirstOriginals", "desktopFirstOriginalsSHA256", "incompleteCompensation"] {
            let residue = Effects(paused.image)
            residue.pending[key] = Data([1])
            #expect(!residue.cleared)
            residue.durable[key] = Data([1])
            #expect(!residue.cleared)
            residue.pending.removeValue(forKey: key)
            #expect(!residue.cleared)
        }
        for path in [Retirement.normal, .compensated, .rejected] {
            for external in [false, true] {
                let state = Effects(Self.original)
                let controller = state.controller()
                controller.setEnabled(true)
                try #require(controller.isActive && state.protected)
                let key = "StandardHideWidgets"
                var expected = Self.original
                if external {
                    // This was an absent original. An explicit false is now the user's choice.
                    state.domain[key] = false
                    expected[key] = false
                }
                let writes = state.journalWrites
                state.traceRetirement = true
                state.partialClear = path != .normal
                state.rejectCompensation = path == .rejected
                controller.stop()
                #expect(state.removed.contains(Self.savedKey))
                #expect(state.retirementCuts.count > state.journalWrites - writes)
                #expect(state.domain == expected && !state.presented && state.violations.isEmpty)
                if path == .normal {
                    #expect(canonical.isSubset(of: state.removed))
                    #expect(!controller.hasPendingRecovery && state.cleared)
                    if external { #expect(state.pausedAfterRecovery) }
                } else {
                    #expect(state.interruptedSave != nil && state.compensationSyncs > 0)
                    #expect(state.compensated.contains(Self.savedKey) && controller.hasPendingRecovery)
                }
                // Every prefix starts with a new cache, a new controller and no in-process fallback.
                for (cut, contention) in state.retirementCuts.flatMap({ [($0, false), ($0, true)] }) {
                    let cold = Effects(cut)
                    if contention { cold.live = [] }
                    let trusted = cold.controller(owner: 240)
                    if contention { try contend(cold, trusted) }
                    trusted.restore(onlyFor: nil, activation: nil)
                    if let target = uncertainRestore(cut) {
                        try decideRestore(cold, trusted, key: target, initial: Self.original)
                    }
                    let remaining = Self.keys.filter { cut.domain[$0] != expected[$0] }
                    #expect(cold.writes.sorted() == remaining.sorted())
                    #expect(cold.restarts == (remaining.contains(Self.finder) ? 1 : 0))
                    #expect(cold.domain == expected && cold.checked && cold.cleared)
                    #expect(!trusted.hasPendingRecovery && !trusted.isActive && cold.violations.isEmpty)
                    #expect(cold.acquiredBy == nil && !cold.visibility.contains(true))
                    if external { #expect(!cold.writes.contains(key) && cold.pausedAfterRecovery) }
                    // Another cold start must see a retired record even if compensation was interrupted.
                    let later = Effects(cold.image)
                    let next = later.controller(owner: 360)
                    next.restore(onlyFor: nil, activation: nil)
                    #expect(later.cleared && !next.hasPendingRecovery && later.domain == expected)
                    #expect(later.writes.isEmpty && later.restarts == 0 && later.violations.isEmpty)
                    if external {
                        #expect(later.pausedAfterRecovery)
                        next.startIfPreviouslyEnabled(true)
                        #expect(!next.isActive && !later.presented && later.domain == expected)
                        #expect(later.writes.isEmpty && later.restarts == 0 && later.pausedAfterRecovery)
                    }
                }
            }
        }
    }

    @Test func corruptedJournalCannotAuthorizeRecovery() throws {
        for key in Self.keys {
            let broken = Effects(Self.original)
            broken.corruptKey = key
            broken.journalFault = .corruptOne
            let controller = broken.controller()
            controller.setEnabled(true)
            let interrupted = try #require(broken.interruptedSave)
            #expect(!controller.isActive && broken.writes.isEmpty && broken.domain == Self.original)
            #expect(interrupted.domain == Self.original && broken.journalFaults == 1)
            for sentinel in [true, false] {
                let restart = Effects(interrupted)
                let identity = try #require(restart.activation)
                #expect(restart.owner == 120)
                let recovery = restart.controller(owner: 240)
                recovery.restore(onlyFor: sentinel ? 120 : nil, activation: sentinel ? identity : nil)
                #expect(restart.domain == Self.original && restart.writes.isEmpty && restart.restarts == 0)
                #expect(!recovery.isActive && !restart.visibility.contains(true))
                #expect(recovery.hasPendingRecovery || restart.cleared)
                recovery.restore(onlyFor: nil, activation: nil)
                #expect(restart.domain == Self.original && restart.writes.isEmpty && restart.restarts == 0)
                requireRecovered(restart, recovery)
            }
        }
    }

    @Test func interruptedAdoptionPreservesOriginals() throws {
        let first = Effects(Self.original)
        let controller = first.controller()
        controller.setEnabled(true)
        let active = first.image
        let firstID = try #require(first.activation)
        let originals = try #require(active.journal[Self.savedKey] as? NSDictionary)
        #expect(controller.isActive && originals.count == Self.keys.count)
        for key in Self.keys {
            let adopter = Effects(active)
            adopter.corruptKey = key
            adopter.corruptWhenOwnedBy = 240
            adopter.journalFault = .corruptOne
            let next = adopter.controller(owner: 240)
            next.setEnabled(true)
            let interrupted = try #require(adopter.interruptedSave)
            #expect(adopter.journalFaults == 1 && interrupted.domain == active.domain)
            #expect(!next.isActive && !adopter.visibility.contains(true))
            #expect(interrupted.journal[Self.ownerKey] as? Int == 240)
            #expect(interrupted.journal[Self.activationKey] as? String != firstID.uuidString)
            #expect(!originals.isEqual(to: Effects(interrupted).originals))

            // Test on the failed adopter and on independent restarts from both durable images.
            let returned = adopter.image
            adopter.journalFault = .none
            for (restart, recovery) in [(adopter, next)]
                + [interrupted, returned].map({ image in
                    let state = Effects(image)
                    return (state, state.controller(owner: 360))
                })
            {
                recovery.restore(onlyFor: nil, activation: nil)
                recovery.restore(onlyFor: nil, activation: nil)
                #expect(!recovery.isActive && !restart.visibility.contains(true))
                requireRecovered(restart, recovery)
                for observed in [adopter, restart] {
                    for (written, snapshot) in zip(observed.writes, observed.crashes) {
                        #expect(snapshot.domain[written] == Self.original[written])
                    }
                }
            }
        }
        controller.stop()
    }

    @Test func everyOwnershipSaveFailureRetainsRecovery() throws {
        let first = Effects(Self.original)
        let controller = first.controller()
        controller.setEnabled(true)
        let active = first.image
        let firstID = try #require(first.activation)
        let originals = try #require(active.journal[Self.savedKey] as? NSDictionary)
        #expect(controller.isActive && originals.count == Self.keys.count)
        let faults: [Effects.JournalFault] = [
            .rejectSave, .ignoreSave, .commitThenReject, .loseOwner, .loseActivation, .loseOriginals, .corruptOne,
        ]
        for fault in faults {
            let adopter = Effects(active)
            adopter.corruptKey = "StandardHideWidgets"
            adopter.corruptWhenOwnedBy = 240
            adopter.journalFault = fault
            let next = adopter.controller(owner: 240)
            next.setEnabled(true)
            let interrupted = try #require(adopter.interruptedSave)
            let returned = adopter.image
            #expect(adopter.journalFaults == 1 && interrupted.domain == active.domain)
            #expect(!next.isActive && !adopter.visibility.contains(true) && adopter.running.isEmpty)
            #expect(adopter.attemptedHides.isEmpty)
            let cut = Effects(interrupted)
            switch fault {
            case .rejectSave, .ignoreSave: #expect(cut.retains(active))
            case .loseOwner: #expect(cut.owner == nil && cut.activation != nil)
            case .loseActivation: #expect(cut.owner == 240 && cut.activation == nil)
            case .loseOriginals: #expect(cut.owner == 240 && cut.originals.isEmpty)
            case .commitThenReject:
                #expect(cut.owner == 240 && cut.activation != nil && cut.activation != firstID)
                #expect(originals.isEqual(to: cut.originals))
            case .corruptOne: #expect(!originals.isEqual(to: cut.originals))
            default: Issue.record("Unexpected adoption fault")
            }
            if adopter.cleared {
                #expect(adopter.domain == Self.original)
            } else {
                #expect(next.hasPendingRecovery)
            }

            // Retry both crash cuts independently of the volatile state of the original controller.
            adopter.journalFault = .none
            for (state, recovery) in [(adopter, next)]
                + [interrupted, returned].map({ image in
                    let restarted = Effects(image)
                    return (restarted, restarted.controller(owner: 360))
                })
            {
                recovery.restore(onlyFor: nil, activation: nil)
                recovery.restore(onlyFor: nil, activation: nil)
                #expect(!recovery.isActive && !state.visibility.contains(true) && state.attemptedHides.isEmpty)
                #expect(state.violations.isEmpty && state.acquiredBy == nil)
                requireRecovered(state, recovery)
                for (key, snapshot) in zip(state.writes, state.crashes) {
                    #expect(snapshot.domain[key] == Self.original[key])
                }
            }
        }
        controller.stop()
    }

    @Test func sentinelPreservesPauseAcrossRestart() throws {
        let first = Effects([:])
        let controller = first.controller()
        controller.setEnabled(true)
        let identity = try #require(first.activation)
        #expect(controller.isActive)

        // A crash alone does not revoke the previous opt-in.
        let unchanged = Effects(first.image)
        let ordinary = unchanged.controller(owner: 480)
        ordinary.restore(onlyFor: 120, activation: identity)
        #expect(unchanged.cleared && unchanged.domain.isEmpty && unchanged.violations.isEmpty)
        let normal = Effects(unchanged.image)
        let resumed = normal.controller(owner: 240)
        resumed.startIfPreviouslyEnabled(true)
        #expect(resumed.isActive && normal.protected && normal.presented)
        resumed.stop()

        for key in Self.keys {
            let sentinel = Effects(first.image)
            let choice = key == Self.finder
            sentinel.domain[key] = choice
            let recovery = sentinel.controller(owner: 480)
            recovery.restore(onlyFor: 120, activation: identity)
            #expect(sentinel.domain == [key: choice] && sentinel.cleared)
            #expect(sentinel.writes.sorted() == Self.keys.filter { $0 != key }.sorted())
            #expect(!sentinel.visibility.contains(true) && sentinel.violations.isEmpty)
            #expect(sentinel.restarts == (key == Self.finder ? 0 : 1))
            // A crash between retiring ownership and persisting the pause must not lose consent state.
            let firstClear = try #require(sentinel.checkpoints.first(where: { Effects($0).canonicalRemoved }))
            for image in [firstClear, sentinel.image] {
                let restart = Effects(image)
                let next = restart.controller(owner: 240)
                next.startIfPreviouslyEnabled(true)
                next.startIfPreviouslyEnabled(true)
                #expect(!next.isActive && !restart.visibility.contains(true) && restart.running.isEmpty)
                #expect(restart.domain == [key: choice] && restart.writes.isEmpty && restart.restarts == 0)
                let later = Effects(restart.image)
                let fresh = later.controller(owner: 360)
                fresh.startIfPreviouslyEnabled(true)
                #expect(!fresh.isActive && later.writes.isEmpty && !later.visibility.contains(true))
                fresh.setEnabled(true)
                #expect(fresh.isActive && later.presented && later.protected)
                fresh.stop()
                #expect(later.cleared && later.domain == [key: choice] && later.violations.isEmpty)
            }
        }
        controller.stop()
    }

    // If a process died while restoring, the old hidden value can also mean
    // the user independently chose it after the restore. A valid retirement
    // resolves this uncertainty, even when the intent has not been removed.
    private func uncertainRestore(_ image: Image) -> String? {
        guard let intent = image.journal[Self.restoringKey] as? [String: String], intent.count == 1,
            let (key, identity) = intent.first, identity == image.journal[Self.activationKey] as? String,
            Self.keys.contains(key), image.domain[key] == (key != Self.finder),
            image.journal["desktopRestorationVerified"] as? Bool != true,
            (image.journal[Self.retiredKey] as? [String: String])?[key] != identity
        else { return nil }
        return key
    }

    private func decideRestore(
        _ state: Effects, _ controller: DesktopRecoveryController, key: String, initial: [String: Bool],
        keep: Bool = false
    ) throws {
        let hidden = key != Self.finder
        try #require(controller.hasPendingRecovery && !state.cleared)
        try #require(state.domain[key] == hidden && !state.writes.contains(key))
        if key == Self.finder { #expect(state.restarts == 0) }
        controller.restore(onlyFor: nil, activation: nil)
        refuseEnableWhileUnresolved(controller, state)
        let decision = try #require(controller.ambiguity)
        try #require(decision.key == key && decision.original == initial[key] && decision.current == hidden)
        #expect(state.domain[key] == hidden && !state.writes.contains(key))
        if key == Self.finder { #expect(state.restarts == 0) }
        #expect(!controller.isActive && !state.visibility.contains(true))
        controller.resolve(decision, as: keep ? .keepCurrent : .restoreOriginal)
        #expect(state.domain[key] == (keep ? hidden : initial[key]))
        #expect(state.writes.filter { $0 == key }.count == (keep ? 0 : 1))
    }

    private enum RestoreRoute: CaseIterable { case trusted, sentinel, startup }

    private func finishOrdinaryRestore(
        _ state: Effects, _ controller: DesktopRecoveryController, initial: [String: Bool],
        preserve key: String?, unconfirmedFinder: Bool = false, route: RestoreRoute = .trusted,
        cold: Bool = false, keepInterrupted: Bool = false
    ) throws {
        let uncertain = cold ? uncertainRestore(state.image) : nil
        var expected = initial
        if let uncertain, keepInterrupted { expected[uncertain] = uncertain != Self.finder }
        if let key { expected[key] = key != Self.finder }
        let outstanding = Self.keys.filter { state.domain[$0] != expected[$0] }
        let before = state.writes
        let restarts = state.restarts
        switch route {
        case .trusted: controller.restore(onlyFor: nil, activation: nil)
        case .sentinel:
            let identity = try #require(state.activation)
            try #require(state.owner == 120)
            controller.restore(onlyFor: 120, activation: identity)
        case .startup: controller.startIfPreviouslyEnabled(true)
        }
        if let uncertain {
            try decideRestore(state, controller, key: uncertain, initial: initial, keep: keepInterrupted)
        }
        #expect(!controller.hasPendingRecovery && controller.ambiguity == nil && state.cleared)
        #expect(!controller.isActive && !state.presented && state.running.isEmpty)
        #expect(state.writes.dropFirst(before.count).sorted() == outstanding.sorted())
        #expect(state.domain == expected && state.checked && state.violations.isEmpty)
        if outstanding.contains(Self.finder) {
            #expect(state.restarts == restarts + 1)
        } else if unconfirmedFinder {
            // The valid read may finish an already dispatched change. A cold
            // launch may already observe that change without a relaunch.
            #expect(state.restarts == restarts || state.restarts == restarts + 1)
        } else {
            #expect(state.restarts == restarts)
        }
        let finalWrites = state.writes
        let finalRestarts = state.restarts
        controller.restore(onlyFor: nil, activation: nil)
        #expect(state.writes == finalWrites && state.restarts == finalRestarts && state.domain == expected)
        #expect(state.violations.isEmpty && state.acquiredBy == nil && state.cleared)
        if key != nil || uncertain != nil {
            #expect(state.pausedAfterRecovery)
            let later = Effects(state.image)
            let startup = later.controller(owner: 480)
            startup.startIfPreviouslyEnabled(true)
            #expect(!startup.isActive && !startup.hasPendingRecovery && later.pausedAfterRecovery)
            #expect(later.domain == expected && later.writes.isEmpty && later.restarts == 0)
            #expect(later.violations.isEmpty && !later.visibility.contains(true))
        }
    }

    // Restart at the actual preference boundary before stop() can batch
    // settlement in an error handler or the final journal cleanup.
    private func verifyRestorationCrashes(initial: [String: Bool]) throws {
        let state = Effects(initial)
        let controller = state.controller()
        controller.setEnabled(true)
        try #require(controller.isActive && state.attemptedHides.sorted() == Self.keys.sorted())
        let active = state.image
        let identity = try #require(state.activation)
        let first = state.crashes.count
        state.traceRestore = true
        controller.stop()
        let order = state.attemptedRestores
        let applied = Array(state.crashes.dropFirst(first))
        try #require(order.sorted() == Self.keys.sorted())
        try #require(state.dispatchCuts.count == order.count && applied.count == order.count)
        try #require(state.syncCuts.count == order.count && state.readbackCuts.count == order.count)
        try #require(state.domain == initial && state.cleared && state.checked && state.violations.isEmpty)
        try #require(state.confirmedRetirements.count == order.count)
        var before = active.domain
        for (index, current) in order.enumerated() {
            var after = before
            after[current] = initial[current]
            // Both the previous and newly written values can survive an interrupted
            // write. Use only the durable journal captured inside the injected call.
            try #require(state.dispatchCuts[index].domain == before)
            let visible = [applied[index], state.syncCuts[index], state.readbackCuts[index]]
            try #require(visible.allSatisfy { $0.domain == after })
            for cut in [state.dispatchCuts[index]] + visible {
                try verifyReselection(cut, current: current, initial: initial)
                for earlier in order.prefix(index) {
                    try #require(cut.domain[earlier] == initial[earlier])
                    for route in RestoreRoute.allCases {
                        let cold = Effects(cut)
                        try #require(cold.owner == 120 && cold.activation == identity)
                        cold.domain[earlier] = earlier != Self.finder
                        try finishOrdinaryRestore(
                            cold, cold.controller(owner: 360), initial: initial, preserve: earlier, route: route, cold: true)
                        #expect(!cold.writes.contains(earlier) && cold.attemptedHides.isEmpty)
                        #expect(!cold.visibility.contains(true))
                        #expect(cold.activations.allSatisfy { $0 == identity })
                    }
                }
            }
            before = after
        }
    }

    private func verifyReselection(_ image: Image, current: String, initial: [String: Bool]) throws {
        for route in RestoreRoute.allCases {
            for keep in [true, false] {
                let cold = Effects(image)
                cold.domain[current] = current != Self.finder
                try #require(uncertainRestore(cold.image) == current)
                try finishOrdinaryRestore(
                    cold, cold.controller(owner: 360), initial: initial, preserve: nil, route: route,
                    cold: true, keepInterrupted: keep)
                #expect(cold.attemptedHides.isEmpty && !cold.visibility.contains(true))
            }
        }
        let direct = Effects(image)
        direct.domain[current] = current != Self.finder
        let request = direct.controller(owner: 600)
        request.setEnabled(true)
        try decideRestore(direct, request, key: current, initial: initial, keep: true)
        var expected = initial
        expected[current] = current != Self.finder
        #expect(direct.domain == expected && direct.pausedAfterRecovery && !request.hasPendingRecovery)
        #expect(direct.attemptedHides.isEmpty && !direct.visibility.contains(true) && direct.violations.isEmpty)
        // The user can also change the presence of a visible value. This is
        // distinguishable from either this restore's original or a hidden key.
        let visible = Effects(image)
        var changed = initial
        changed[current] = initial[current] == nil ? current == Self.finder : nil
        visible.domain[current] = changed[current]
        let restore = visible.controller(owner: 360)
        try finishOrdinaryRestore(visible, restore, initial: changed, preserve: nil, cold: true)
        #expect(!visible.writes.contains(current) && visible.pausedAfterRecovery)
    }

    private func verifyRestoreIntentFailure(
        _ failure: Effects.RetirementFailure, position: Int, initial: [String: Bool]
    ) throws {
        let state = Effects(initial)
        let controller = state.controller()
        controller.setEnabled(true)
        let active = state.image
        state.traceRestore = true
        state.restoreIntentFailure = (position, failure)
        controller.stop()
        let cut = try #require(state.failedRestoreIntent)
        try #require(state.attemptedRestores.count == position - 1)
        #expect(state.wrongRestoreIntent == (failure == .badReadback))
        #expect(state.retains(active) && controller.hasPendingRecovery && !state.presented)
        let writes = state.writes
        controller.restore(onlyFor: nil, activation: nil)
        #expect(state.writes == writes && controller.hasPendingRecovery && state.violations.isEmpty)
        if failure == .commitThenReject || failure == .badReadback {
            try #require(uncertainRestore(cut) != nil)
        }
        for image in [cut, state.image] {
            let cold = Effects(image)
            try finishOrdinaryRestore(cold, cold.controller(owner: 360), initial: initial, preserve: nil, cold: true)
        }
        state.restoreIntentFailure = nil
        try finishOrdinaryRestore(state, controller, initial: initial, preserve: nil)
    }

    private func verifyRetirementFailure(
        _ failure: Effects.RetirementFailure, position: Int, initial: [String: Bool], reselect: Bool = false
    ) throws {
        let state = Effects(initial)
        let controller = state.controller()
        controller.setEnabled(true)
        try #require(controller.isActive)
        let active = state.image
        state.traceRestore = true
        let starts = state.restarts
        state.retirementFailure = (position, failure)
        controller.stop()
        let cut = try #require(state.failedRetirement)
        try #require(state.attemptedRestores.count == position)
        let order = state.attemptedRestores
        let current = try #require(order.last)
        try #require(state.verifiedRestores == Set(order))
        #expect(state.confirmedRetirements.count == position - 1)
        #expect(state.mismatchedRetirement == (failure == .badReadback || failure == .staleEarlier))
        #expect(!controller.isActive && controller.hasPendingRecovery && !state.presented)
        #expect(state.retains(active) && state.checked && state.violations.isEmpty)
        let committed = failure != .reject && failure != .ignore
        let retired = committed ? order : Array(order.dropLast())
        let map = cut.journal[Self.retiredKey] as? [String: String] ?? [:]
        try #require(map.keys.sorted() == retired.sorted())
        for key in retired { try #require(map[key] == state.activation?.uuidString) }
        // The rejected save and the image after compensation may differ.
        if reselect {
            // The live controller saw the successful restore before the user
            // independently selected the hidden value, even if persistence failed.
            state.domain[current] = current != Self.finder
        }
        let beforeRetry = state.restarts
        for image in [cut, state.image] {
            let durable = image.journal[Self.retiredKey] as? [String: String] ?? [:]
            try #require(durable == map)
            if reselect {
                try verifyReselection(image, current: current, initial: initial)
                continue
            }
            for choice in [nil] + retired.map({ Optional($0) }) {
                for route in [RestoreRoute.trusted, .sentinel] {
                    let cold = Effects(image)
                    if let choice { cold.domain[choice] = choice != Self.finder }
                    try finishOrdinaryRestore(
                        cold, cold.controller(owner: 360), initial: initial, preserve: choice, route: route)
                }
            }
        }
        let count = state.writes.count
        controller.restore(onlyFor: nil, activation: nil)
        #expect(state.writes.count == count && controller.hasPendingRecovery && state.retains(active))
        #expect(state.confirmedRetirements.count == position - 1 && state.violations.isEmpty)
        state.retirementFailure = nil
        try finishOrdinaryRestore(state, controller, initial: initial, preserve: reselect ? current : nil)
        if reselect && current == Self.finder { #expect(state.restarts == beforeRetry) }
        #expect(state.confirmedRetirements.count == Self.keys.count)
        #expect(state.attemptedRestores.filter { $0 == current }.count == 1)
        #expect(state.restarts <= starts + 1)
    }

    private func verifyOrdinaryFailure(
        _ failure: Effects.WriteFailure, position: Int, earlier: Int?, initial: [String: Bool]
    ) throws {
        let state = Effects(initial)
        let controller = state.controller()
        controller.setEnabled(true)
        try #require(controller.isActive && state.attemptedHides.count == Self.keys.count)
        let active = state.image
        let starts = state.restarts
        state.sustainFailure = true
        state.faultAtWrite = (position, false, failure)
        controller.stop()
        let blocked = try #require(state.blockedRestore)
        try #require(state.injectedFailures > 0 && state.attemptedRestores[position - 1] == blocked)
        try #require(controller.hasPendingRecovery && state.retains(active))
        #expect(!controller.isActive && !state.presented && state.violations.isEmpty)
        if failure == .invalidReadback {
            try #require(state.invalidRestores == [blocked] && !state.checked)
            #expect(!state.verifiedRestores.contains(blocked) && state.domain[blocked] == initial[blocked])
            let invalid = state.injectedFailures
            controller.restore(onlyFor: nil, activation: nil)
            #expect(state.injectedFailures > invalid && state.invalidRestores.contains(blocked))
            #expect(controller.hasPendingRecovery && state.retains(active) && !state.checked)
            #expect(state.violations.isEmpty && !state.verifiedRestores.contains(blocked))
        }
        if blocked == Self.finder { #expect(state.restarts == starts) }
        var choice: String?
        if let earlier {
            let settled = state.attemptedRestores[earlier - 1]
            try #require(state.verifiedRestores.contains(settled) && state.domain[settled] == initial[settled])
            try #require(state.attemptedRestores.filter { $0 == settled }.count == 1)
            choice = settled
            state.domain[settled] = settled != Self.finder
        }
        let unconfirmed = blocked == Self.finder && failure != .denied
        let fresh = Effects(state.image)
        try finishOrdinaryRestore(
            fresh, fresh.controller(owner: 360), initial: initial, preserve: choice, unconfirmedFinder: unconfirmed, cold: true)
        if failure == .synchronization {
            // A rejected flush may leave either value visible to the next process.
            let lost = Effects(state.image)
            lost.domain[blocked] = active.domain[blocked]
            try finishOrdinaryRestore(lost, lost.controller(owner: 360), initial: initial, preserve: choice, cold: true)
        }
        if failure == .invalidReadback {
            let cold = Effects(state.image)
            let retry = cold.controller(owner: 360)
            cold.invalidKey = blocked
            retry.restore(onlyFor: nil, activation: nil)
            #expect(retry.hasPendingRecovery && cold.retains(active) && !cold.writes.contains(blocked))
            if let choice { #expect(!cold.writes.contains(choice)) }
            if blocked == Self.finder || choice == Self.finder { #expect(cold.restarts == 0) }
            #expect(cold.violations.isEmpty && !cold.presented)
            cold.invalidKey = nil
            try finishOrdinaryRestore(cold, retry, initial: initial, preserve: choice, unconfirmedFinder: unconfirmed)
            #expect(cold.restarts <= 1)
        }
        state.liftFailure()
        try finishOrdinaryRestore(state, controller, initial: initial, preserve: choice, unconfirmedFinder: unconfirmed)
        #expect(state.verifiedRestores.contains(blocked) && state.invalidRestores.isEmpty)
        #expect(state.restarts <= starts + 1)
    }

    @Test func everyWriteRequiresVerifiedReadback() throws {
        for initial in [Self.original, [:]] {
            try verifyRestorationCrashes(initial: initial)
            for position in 1...Self.keys.count {
                for failure in Effects.RetirementFailure.allCases where position > 1 || failure != .staleEarlier {
                    try verifyRetirementFailure(failure, position: position, initial: initial)
                    if failure == .reject || failure == .ignore {
                        try verifyRetirementFailure(failure, position: position, initial: initial, reselect: true)
                    }
                    if failure != .staleEarlier {
                        try verifyRestoreIntentFailure(failure, position: position, initial: initial)
                    }
                }
            }
        }
        for failure in [Effects.WriteFailure.denied, .synchronization, .invalidReadback] {
            for position in 1...Self.keys.count {
                for initial in [Self.original, [:]] {
                    try verifyOrdinaryFailure(failure, position: position, earlier: nil, initial: initial)
                    for earlier in 1..<position {
                        try verifyOrdinaryFailure(failure, position: position, earlier: earlier, initial: initial)
                    }
                }
                for hiding in [true, false] {
                    let effects = Effects(Self.original)
                    let controller = effects.controller()
                    effects.faultAtWrite = (position, hiding, failure)
                    controller.setEnabled(true)
                    if hiding {
                        #expect(!controller.isActive && !effects.visibility.contains(true))
                        #expect(effects.attemptedHides.count == position)
                        #expect(Set(effects.attemptedHides).count == position)
                    } else {
                        #expect(controller.isActive && effects.attemptedHides.sorted() == Self.keys.sorted())
                        controller.stop()
                        #expect(!controller.isActive && !effects.presented)
                        #expect(effects.attemptedRestores.count >= position)
                    }
                    #expect(effects.injectedFailures == 1 && effects.faultAtWrite == nil)
                    #expect(effects.violations.isEmpty && effects.acquiredBy == nil)
                    #expect(effects.attemptedHides.count == (hiding ? position : Self.keys.count))
                    if !hiding && failure == .invalidReadback {
                        let blocked = try #require(effects.blockedRestore)
                        if !effects.verifiedRestores.contains(blocked) {
                            #expect(effects.invalidRestores.contains(blocked) && !effects.checked)
                            #expect(controller.hasPendingRecovery && effects.originals[blocked] != nil)
                            #expect(effects.owner == 120 && effects.activation != nil && !effects.cleared)
                        }
                    }
                    if effects.cleared {
                        #expect(effects.domain == Self.original && effects.checked)
                    } else {
                        #expect(controller.hasPendingRecovery && effects.owner == 120 && effects.activation != nil)
                    }
                    let interrupted = Effects(effects.image)
                    let restart = interrupted.controller(owner: 360)
                    if hiding && failure != .denied {
                        let key = try #require(effects.attemptedHides.last)
                        try recoverUnverifiedHide(interrupted, restart, key: key)
                    } else {
                        restart.restore(onlyFor: nil, activation: nil)
                        if let key = uncertainRestore(effects.image) {
                            try decideRestore(interrupted, restart, key: key, initial: Self.original)
                        }
                        requireRecovered(interrupted, restart)
                    }
                    #expect(interrupted.attemptedHides.isEmpty)
                    controller.restore(onlyFor: nil, activation: nil)
                    if let proposal = controller.ambiguity { controller.resolve(proposal, as: .restoreOriginal) }
                    requireRecovered(effects, controller)
                }
            }
        }
    }

    @Test func restartBeforePreferenceNotification() {
        let first = Effects([:])
        let controller = first.controller()
        controller.setEnabled(true)
        #expect(controller.isActive)
        let active = first.image
        let unchanged = Effects(active)
        let resumed = unchanged.controller(owner: 240)
        resumed.startIfPreviouslyEnabled(true)
        #expect(resumed.isActive && unchanged.protected)
        resumed.stop()
        #expect(unchanged.cleared && unchanged.domain.isEmpty)
        for key in Self.keys {
            // The system commits this change, but the original watcher never receives its notification.
            var changed = active.domain
            let choice = key == Self.finder
            changed[key] = choice
            let restart = Effects(changed, journal: active.journal)
            let next = restart.controller(owner: 240)
            next.startIfPreviouslyEnabled(true)
            #expect(!next.isActive && !restart.visibility.contains(true) && restart.running.isEmpty)
            #expect(restart.domain == [key: choice] && restart.cleared)
            #expect(restart.writes.sorted() == Self.keys.filter { $0 != key }.sorted())
            #expect(restart.restarts == (key == Self.finder ? 0 : 1))
            #expect(restart.violations.isEmpty)
            next.startIfPreviouslyEnabled(true)
            #expect(!next.isActive && !restart.writes.contains(key) && restart.domain == [key: choice])
            let again = Effects(restart.image)
            let third = again.controller(owner: 360)
            third.startIfPreviouslyEnabled(true)
            #expect(!third.isActive && again.writes.isEmpty && again.domain == [key: choice])
            third.setEnabled(true)
            #expect(third.isActive && again.protected && again.presented)
            third.stop()
            #expect(again.domain == [key: choice] && again.cleared && again.violations.isEmpty)
        }
        controller.stop()
    }

    @Test func finderAlreadyOffChangesOnlyWidgets() throws {
        let widgetKeys = ["StandardHideWidgets", "StageManagerHideWidgets"]
        for alreadyHidden in [[], [widgetKeys[0]], [widgetKeys[1]], widgetKeys] {
            var initial = [
                Self.finder: false, "StandardHideDesktopIcons": false, "HideDesktop": true,
                "GloballyEnabled": true, "EnableStandardClickToShowDesktop": false,
                "StandardHideWidgets": false,
            ]
            for key in alreadyHidden { initial[key] = true }
            let required = widgetKeys.filter { initial[$0] != true }
            let effects = Effects(initial)
            let controller = effects.controller()
            controller.setEnabled(true)
            #expect(controller.isActive && effects.presented && effects.restarts == 0)
            #expect(effects.writes.sorted() == required.sorted())
            #expect(effects.originals.keys.sorted() == required.sorted())
            var hidden = initial
            for key in required { hidden[key] = true }
            #expect(effects.domain == hidden)
            for (key, snapshot) in zip(effects.writes, effects.crashes) {
                try verifyInterruptedWrite(snapshot, initial: initial, key: key)
            }
            controller.setEnabled(false)
            #expect(effects.writes.sorted() == (required + required).sorted())
            #expect(effects.domain == initial && effects.restarts == 0 && effects.cleared)
            #expect(effects.running.isEmpty && effects.violations.isEmpty)
        }
    }

    @Test func untouchedItemsRequireFreshConsent() throws {
        enum Route { case live, sentinel, startup }
        let widgets = ["StandardHideWidgets", "StageManagerHideWidgets"]
        let initial = [
            Self.finder: false, "StandardHideDesktopIcons": true, "HideDesktop": true,
            "StandardHideWidgets": false, "GloballyEnabled": true,
        ]
        for key in ["StandardHideDesktopIcons", "HideDesktop"] {
            for choice: Bool? in [false, nil] {
                for route in [Route.live, .sentinel, .startup] {
                    let original = Effects(initial)
                    let first = original.controller()
                    first.setEnabled(true)
                    try #require(first.isActive && original.restarts == 0)
                    let id = try #require(original.activation)
                    #expect(original.writes.sorted() == widgets.sorted())
                    #expect(original.originals.keys.sorted() == widgets.sorted())
                    var expected = initial
                    expected[key] = choice
                    original.domain[key] = choice
                    let state = route == .live ? original : Effects(original.image)
                    let recovery = route == .live ? first : state.controller(owner: 240)
                    let writes = state.writes.count
                    let visibility = state.visibility.count
                    let checkpoints = state.checkpoints.count
                    switch route {
                    case .live:
                        let changed = try #require(state.changes.last)
                        changed()
                    case .sentinel: recovery.restore(onlyFor: 120, activation: id)
                    case .startup: recovery.startIfPreviouslyEnabled(true)
                    }
                    #expect(!recovery.isActive && !recovery.hasPendingRecovery && state.running.isEmpty)
                    #expect(state.domain == expected && state.cleared && state.checked && state.restarts == 0)
                    #expect(state.writes.dropFirst(writes).sorted() == widgets.sorted())
                    #expect(!state.visibility.dropFirst(visibility).contains(true) && state.violations.isEmpty)
                    let clear = try #require(state.checkpoints.dropFirst(checkpoints).first(where: { Effects($0).canonicalRemoved }))
                    for cut in [clear, state.image] {
                        let cold = Effects(cut)
                        let next = cold.controller(owner: 360)
                        next.startIfPreviouslyEnabled(true)
                        #expect(!next.isActive && !cold.visibility.contains(true) && cold.writes.isEmpty)
                        #expect(cold.domain == expected && cold.running.isEmpty && cold.restarts == 0)
                        next.setEnabled(true)
                        #expect(next.isActive && cold.presented && cold.protected)
                        #expect(cold.originals.keys.sorted() == widgets.sorted())
                        next.stop()
                        #expect(cold.domain == expected && cold.cleared && cold.restarts == 0)
                        #expect(cold.writes.sorted() == (widgets + widgets).sorted() && cold.violations.isEmpty)
                    }
                }
            }
        }
    }

    @Test func activeChangesRequireFreshConsent() throws {
        for key in Self.keys {
            let effects = Effects([:])
            let controller = effects.controller()
            controller.startIfPreviouslyEnabled(false)
            #expect(effects.writes.isEmpty && effects.starts.isEmpty)
            controller.startIfPreviouslyEnabled(true)
            #expect(controller.isActive && effects.presented)
            let changed = try #require(effects.changes.last)
            let writes = effects.writes.count
            changed()  // Notification for our own writes, with all current values still as applied.
            #expect(controller.isActive && effects.writes.count == writes)
            let userChoice = key == Self.finder
            effects.domain[key] = userChoice
            changed()
            #expect(!controller.isActive && !effects.presented && effects.running.isEmpty)
            #expect(effects.domain == [key: userChoice] && effects.cleared && effects.violations.isEmpty)
            #expect(!effects.writes.dropFirst(writes).contains(key))
            #expect(effects.restarts == (key == Self.finder ? 1 : 2))
            let restored = effects.writes.count
            changed()
            controller.startIfPreviouslyEnabled(true)
            #expect(!controller.isActive && effects.writes.count == restored)
            let restart = Effects(effects.image)
            let next = restart.controller(owner: 240)
            next.startIfPreviouslyEnabled(true)
            #expect(!next.isActive && !restart.visibility.contains(true) && restart.writes.isEmpty)
            #expect(restart.domain == [key: userChoice])
            next.setEnabled(true)
            #expect(next.isActive && restart.presented && restart.protected)
            next.stop()
            #expect(restart.domain == [key: userChoice] && restart.cleared && restart.violations.isEmpty)
        }
    }

    @Test func externalDeletionRequiresFreshConsent() throws {
        enum Route { case live, sentinel, startup }
        let explicit = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, $0 == Self.finder) })
        for key in Self.keys {
            for route in [Route.live, .sentinel, .startup] {
                let original = Effects(explicit)
                let first = original.controller()
                first.setEnabled(true)
                try #require(first.isActive && original.domain[key] == (key != Self.finder))
                let identity = try #require(original.activation)
                let prior = try #require(original.originals[key]?["value"] as? Bool)
                #expect(prior == explicit[key])
                var expected = explicit
                expected.removeValue(forKey: key)
                original.domain.removeValue(forKey: key)
                let state = route == .live ? original : Effects(original.image)
                let recovery = route == .live ? first : state.controller(owner: 240)
                let writes = state.writes.count
                let restarts = state.restarts
                let presentations = state.visibility.count
                let checkpoints = state.checkpoints.count
                switch route {
                case .live:
                    let change = try #require(state.changes.last)
                    change()
                    change()
                case .sentinel:
                    recovery.restore(onlyFor: 120, activation: identity)
                case .startup:
                    recovery.startIfPreviouslyEnabled(true)
                }
                #expect(!recovery.isActive && !recovery.hasPendingRecovery && state.cleared)
                #expect(state.running.isEmpty && !state.presented && !state.visibility.dropFirst(presentations).contains(true))
                #expect(state.domain == expected && state.domain[key] == nil)
                #expect(state.writes.dropFirst(writes).sorted() == Self.keys.filter { $0 != key }.sorted())
                #expect(state.restarts == restarts + (key == Self.finder ? 0 : 1))
                #expect(state.violations.isEmpty)
                let clear = try #require(state.checkpoints.dropFirst(checkpoints).first(where: { Effects($0).canonicalRemoved }))
                for image in [clear, state.image] {
                    let startup = Effects(image)
                    let next = startup.controller(owner: 360)
                    next.startIfPreviouslyEnabled(true)
                    next.startIfPreviouslyEnabled(true)
                    #expect(!next.isActive && !startup.visibility.contains(true) && startup.running.isEmpty)
                    #expect(startup.domain == expected && startup.writes.isEmpty && startup.restarts == 0)
                    let later = Effects(startup.image)
                    let user = later.controller(owner: 480)
                    user.startIfPreviouslyEnabled(true)
                    #expect(!user.isActive && !later.visibility.contains(true) && later.writes.isEmpty)
                    user.setEnabled(true)
                    #expect(user.isActive && later.presented && later.protected)
                    #expect(later.originals[key]?.isEmpty == true)
                    user.stop()
                    #expect(later.domain == expected && later.domain[key] == nil && later.cleared)
                    #expect(later.violations.isEmpty)
                }
            }
        }
    }

    @Test func streamLossBlocksComposedActivation() throws {
        enum Loss { case create, start }
        for loss in [Loss.create, .start] {
            var inject = true
            var creations = 0, streamStarts = 0, releases = 0
            var send: (@MainActor () -> Void)?
            var fail: (@MainActor () -> Void)?
            let stream = FolderWatcher.Startup(
                create: { changed, lost in
                    creations += 1
                    send = changed
                    fail = lost
                    if inject && loss == .create { lost() }
                    return true
                },
                startStream: {
                    streamStarts += 1
                    if inject && loss == .start { fail?() }
                    return true
                }, releaseStream: { releases += 1 })
            let state = Effects(Self.original)
            let controller = state.controller(stream: stream)
            controller.setEnabled(true)
            #expect(state.streamReadiness == [false] && creations == 1 && releases == 1)
            #expect(streamStarts == (loss == .create ? 0 : 1))
            #expect(!controller.isActive && !state.visibility.contains(true) && state.running.isEmpty)
            #expect(state.domain == Self.original && state.writes.isEmpty && state.restarts == 0 && state.cleared)
            let retiredChange = try #require(send)
            let retiredLoss = try #require(fail)
            retiredChange()
            retiredLoss()
            controller.stop()
            #expect(releases == 1 && state.writes.isEmpty && state.violations.isEmpty)

            // Exercise the same adapter again and prove that the old callbacks cannot retire its replacement.
            inject = false
            controller.setEnabled(true)
            #expect(state.streamReadiness == [false, true] && creations == 2 && releases == 1)
            #expect(controller.isActive && state.protected && state.presented)
            let writes = state.writes.count
            retiredChange()
            retiredLoss()
            #expect(controller.isActive && state.writes.count == writes && releases == 1)
            let currentLoss = try #require(fail)
            currentLoss()
            currentLoss()
            #expect(!controller.isActive && !state.presented && state.running.isEmpty)
            #expect(state.cleared && state.domain == Self.original && state.restarts == 2)
            controller.stop()
            #expect(releases == 2 && state.violations.isEmpty)
        }
    }

    @Test func monitorLossDuringActivation() {
        for monitor in [Effects.Monitor.sentinel, .preferences] {
            for duringWrite in [false, true] {
                let effects = Effects(Self.original)
                var interrupted = false
                let loss: @MainActor () -> Void = {
                    interrupted = true
                    effects.interrupt(monitor)
                }
                if duringWrite { effects.afterWrite = loss } else { effects.afterSave = loss }
                let controller = effects.controller()
                controller.setEnabled(true)
                #expect(interrupted && !controller.isActive && !effects.visibility.contains(true))
                #expect(effects.writes.count == (duringWrite ? 2 : 0))
                #expect(effects.running.isEmpty && effects.domain == Self.original && effects.cleared)
                #expect(effects.violations.isEmpty && effects.acquiredBy == nil)
                controller.setEnabled(true)
                #expect(controller.isActive && effects.protected)
                controller.stop()
                #expect(effects.domain == Self.original && effects.cleared)
            }
        }
    }
}
#endif

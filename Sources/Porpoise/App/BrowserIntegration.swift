import AppKit
import PorpoiseServices

@MainActor final class BrowserIntegration {
    enum Role: String, CaseIterable { case reveal, folder, volume }
    enum Choice: Codable, Equatable {
        case unset, app(String, URL?)
        var description: String {
            switch self {
            case .unset: return "System default"
            case let .app(id, url): return id + (url.map { " (\($0.path))" } ?? "")
            }
        }
    }
    enum Outcome: String { case applied, restored, changed, refused, unavailable, failed, cancelled, busy }
    struct Store {
        let read: () throws -> Data?
        let write: (Data) throws -> Void
        let synchronize: () -> Bool
    }
    @MainActor final class Coordinator {
        var pending: Role?
        var recovering = false
        var results = [Role: Outcome]()
        let rows = NSHashTable<Row>.weakObjects()
        func refresh() { rows.allObjects.forEach { $0.refresh() } }
    }
    private struct Record: Codable, Equatable {
        let previous: Choice
        let target: Choice
        let owned: Bool
    }
    private typealias History = [String: Record]
    private let store: Store
    private let bundleID: String
    private let app: URL
    private let read: (Role) throws -> Choice
    private let write: @MainActor (Role, Choice) async throws -> Void
    private let confirm: @MainActor (Role, Choice, Choice) async -> Bool
    private let coordinator: Coordinator

    init(
        store: Store, bundleID: String, app: URL, read: @escaping (Role) throws -> Choice,
        write: @escaping @MainActor (Role, Choice) async throws -> Void,
        confirm: @escaping @MainActor (Role, Choice, Choice) async -> Bool, coordinator: Coordinator
    ) {
        self.store = store
        self.bundleID = bundleID
        self.app = app
        self.read = read
        self.write = write
        self.confirm = confirm
        self.coordinator = coordinator
    }

    private func target(_ role: Role) -> Choice { .app(bundleID, role == .reveal ? nil : app) }
    private func load() throws -> History {
        guard let data = try store.read() else { return [:] }
        return try JSONDecoder().decode(History.self, from: data)
    }
    private func save(_ history: History) throws {
        let bytes = try JSONEncoder().encode(history)
        try store.write(bytes)
        guard store.synchronize(), try store.read() == bytes else { throw CocoaError(.fileWriteUnknown) }
    }

    private func observed(_ role: Role) throws -> (Choice, History) {
        let choice = try read(role)
        var history = try load()
        if let record = history[role.rawValue], choice != record.target {
            history[role.rawValue] = nil
            try save(history)
        }
        return (choice, history)
    }

    func current(_ role: Role) -> Choice? {
        if coordinator.pending == role { return try? read(role) }
        return try? observed(role).0
    }

    private func record(_ role: Role) -> Record? {
        guard coordinator.pending == nil, let (choice, history) = try? observed(role),
            choice == target(role)
        else { return nil }
        return history[role.rawValue]
    }

    var isBusy: Bool { coordinator.pending != nil }

    func canRestore(_ role: Role) -> Bool { record(role)?.owned == true }
    func hasPendingRecovery(_ role: Role) -> Bool { record(role)?.owned == false }

    private enum Action { case apply, restore, recover }

    func change(_ role: Role, enable: Bool) async -> Outcome {
        await perform(role, enable ? .apply : .restore)
    }

    func recover(_ role: Role) async -> Outcome { await perform(role, .recover) }

    private func perform(_ role: Role, _ action: Action) async -> Outcome {
        // Only the request that acquired the coordinator may release it.
        guard !isBusy else { return .busy }
        coordinator.pending = role
        coordinator.recovering = action == .recover
        defer {
            coordinator.pending = nil
            coordinator.recovering = false
            coordinator.refresh()
        }
        coordinator.refresh()
        let result: Outcome
        do { result = try await request(role, action) } catch { result = .failed }
        coordinator.results[role] = result
        return result
    }

    private func request(_ role: Role, _ action: Action) async throws -> Outcome {
        let enable = action == .apply
        let (from, prior) = try observed(role)
        let key = role.rawValue
        let to: Choice
        if enable {
            to = target(role)
            guard from != to else { return .changed }
        } else {
            guard from == target(role), let record = prior[key], record.target == from, record.owned == (action == .restore) else { return .changed }
            to = record.previous
        }
        guard await confirm(role, from, to), !Task.isCancelled else { return .cancelled }
        let (current, latest) = try observed(role)
        guard current == from, latest[key] == prior[key] else { return .changed }
        var history = latest
        if enable {
            history[key] = Record(previous: from, target: to, owned: false)
            do { try save(history) } catch {
                // No suspension since the last merged observation.
                try? save(latest)
                return .failed
            }
        }
        var failure: Outcome?
        do { try await write(role, to) } catch {
            let outer = error as NSError
            let code = (outer.userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? outer.code
            switch code {
            case NSUserCancelledError, Int(userCanceledErr): failure = .cancelled
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: failure = .unavailable
            case Int(paramErr): failure = .refused
            default: failure = .failed
            }
        }
        // The callback is the first evidence beyond inert preflight intent.
        // Another role may have been retired while dispatch was suspended.
        let observation = Result { try read(role) }
        var settled = try load()
        guard settled[key] == history[key] else { return .failed }
        let observedChoice = try? observation.get()
        // A failed request with no readable result proves only intent. If the
        // user selects Porpoise later, restoration still needs explicit recovery.
        if enable, failure != nil, observedChoice == nil { return .failed }
        if enable || (observedChoice != nil && observedChoice != from) {
            settled[key] =
                enable && (observedChoice == nil || observedChoice == to)
                ? Record(previous: from, target: to, owned: true) : nil
            try save(settled)
        }
        let actual = try observation.get()
        if actual != from && actual != to { return .changed }
        if let failure { return failure }
        guard actual == to else { return .refused }
        return enable ? .applied : .restored
    }

    @MainActor final class Row: NSStackView {
        let browser: BrowserIntegration
        let role: Role
        let label = NSTextField(wrappingLabelWithString: "")
        let button = NSButton()
        private var recovering = false
        private var restoring = false
        private var unavailable = false
        init(_ browser: BrowserIntegration, _ role: Role) {
            self.browser = browser
            self.role = role
            super.init(frame: .zero)
            label.identifier = .init("browser-status-" + role.rawValue)
            button.identifier = .init("browser-action-" + role.rawValue)
            button.target = self
            button.action = #selector(performChange)
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addArrangedSubview(label)
            addArrangedSubview(button)
            browser.coordinator.rows.add(self)
            NotificationCenter.default.addObserver(
                self, selector: #selector(refresh),
                name: NSApplication.didBecomeActiveNotification, object: nil)
            refresh()
        }
        required init?(coder: NSCoder) { fatalError() }
        @objc func refresh() {
            let choice = browser.current(role)
            let owned = browser.canRestore(role)
            recovering = browser.hasPendingRecovery(role)
            let selected = choice == browser.target(role)
            let state = browser.coordinator
            let result = state.pending == role ? "Pending" : state.results[role]?.rawValue.capitalized
            label.stringValue =
                role.rawValue.capitalized + " — " + (selected ? "Porpoise" : choice?.description ?? "Unavailable")
                + (recovering ? " · Ownership unknown" : "")
                + (result.map { " · " + $0 } ?? "")
            label.toolTip = choice?.description
            restoring = owned
            unavailable = choice == nil
            button.title = unavailable ? "Retry" : recovering ? "Recover…" : owned ? "Restore…" : "Use Porpoise…"
            let subject: String
            switch role {
            case .reveal: subject = "Reveal in file browser"
            case .folder: subject = "Open folders"
            case .volume: subject = "Open volumes"
            }
            button.setAccessibilityLabel(subject + ", " + button.title)
            button.setAccessibilityHelp(label.stringValue)
            button.toolTip = unavailable ? "Check the current file browser again" : subject
            button.isEnabled = state.pending == nil && (!selected || owned || recovering)
        }
        @objc private func performChange() {
            if unavailable { refresh(); return }
            if recovering {
                Task { _ = await browser.recover(role) }
                return
            }
            let enable = !restoring
            Task { _ = await browser.change(role, enable: enable) }
        }
    }
}

import AppKit
import PorpoiseServices

enum DesktopSettingsGuard {
    static let sentinelArgument = "--desktop-sentinel"
    @MainActor final class Monitor {
        typealias Event = @MainActor () -> Void
        private let launch: (UUID, @escaping Event) -> Bool
        private let waitForReady: (TimeInterval) -> UUID?
        private let stopChild: Event
        private var token: UUID?
        private let running: () -> Bool
        var healthy: Bool { token != nil && running() }

        init(
            launch: @escaping (UUID, @escaping Event) -> Bool,
            waitForReady: @escaping (TimeInterval) -> UUID?, stopChild: @escaping Event, running: @escaping () -> Bool
        ) {
            self.running = running
            self.launch = launch
            self.waitForReady = waitForReady
            self.stopChild = stopChild
        }
        func start(_ activation: UUID, lost: @escaping Event) -> Bool {
            stop()
            let id = UUID()
            token = id
            guard
                launch(
                    activation,
                    { [weak self] in
                        guard let self, self.token == id else { return }
                        self.token = nil
                        lost()
                    })
            else { token = nil; return false }
            guard token == id, waitForReady(5) == activation, token == id, running() else { stop(); return false }
            return true
        }
        func stop() {
            guard token != nil else { return }
            token = nil
            stopChild()
        }

        static func live() -> Monitor {
            var process: Process?
            var channel: Pipe?
            let monitor = Monitor(
                launch: { id, ended in
                    guard DesktopPreferences.current() === DesktopPreferences.system,
                        let executable = Bundle.main.executableURL
                    else { return false }
                    let child = Process()
                    let pipe = Pipe()
                    child.executableURL = executable
                    child.arguments = [sentinelArgument, String(getpid()), TestEnvironment.defaultsSuite.value() ?? "", id.uuidString]
                    child.standardOutput = pipe
                    child.standardInput = FileHandle.nullDevice
                    child.terminationHandler = { _ in DispatchQueue.main.async { ended() } }
                    do { try child.run() } catch { return false }
                    process = child
                    channel = pipe
                    return true
                },
                waitForReady: { timeout in
                    guard let handle = channel?.fileHandleForReading else { return nil }
                    var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    guard poll(&descriptor, 1, Int32(timeout * 1000)) == 1,
                        let data = try? handle.read(upToCount: 36), process?.isRunning == true
                    else { return nil }
                    return UUID(uuidString: String(decoding: data, as: UTF8.self))
                },
                stopChild: {
                    if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    process = nil
                    channel = nil
                }, running: { process?.isRunning == true })
            return monitor
        }
    }

    static func sentinelStore(
        suite: String, requestedSuite: String?, openSuite: (String) -> UserDefaults?,
        standard: () -> UserDefaults
    ) -> UserDefaults? {
        guard suite == (requestedSuite ?? "") else { return nil }
        return Settings.resolveStore(requestedSuite: requestedSuite, openSuite: openSuite, standard: standard)
    }

    static func armSentinel(
        activation: UUID, install: () -> Bool, parentAlive: () -> Bool,
        acknowledge: (UUID) -> Bool
    ) -> Bool {
        install() && parentAlive() && acknowledge(activation)
    }

    static func runSentinel(parent: pid_t, suite: String, activation: UUID) -> Never {
        signal(SIGTERM, SIG_IGN)
        guard parent > 1, getppid() == parent,
            DesktopPreferences.current() === DesktopPreferences.system,
            let store = sentinelStore(
                suite: suite, requestedSuite: TestEnvironment.defaultsSuite.value(),
                openSuite: UserDefaults.init(suiteName:), standard: { .standard })
        else { exit(1) }
        let registered = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(
            identifier: parent, eventMask: .exit,
            queue: .global(qos: .userInitiated))
        source.setRegistrationHandler { registered.signal() }
        source.setEventHandler { exited.signal() }
        guard
            armSentinel(
                activation: activation,
                install: {
                    source.resume()
                    return registered.wait(timeout: .now() + 4) == .success
                }, parentAlive: { getppid() == parent && kill(parent, 0) == 0 },
                acknowledge: { id in
                    id.uuidString.withCString { write(STDOUT_FILENO, $0, 36) == 36 }
                })
        else { exit(1) }
        withExtendedLifetime(source) { exited.wait() }
        let system = DesktopSystemSettings(preferences: .system, store: store)
        for attempt in 0..<10 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.25) }
            if system.attemptRestore(onlyFor: parent, activation: activation) { exit(0) }
        }
        exit(1)
    }
}

import AppKit
import PorpoiseCore
import PorpoiseServices
import SwiftTerm

/// SwiftTerm forwards keyboard, IME and paste bytes to its view delegate. Parser
/// replies (e.g. device attributes) use the separate TerminalDelegate entry point.
final class FollowingTerminalView: LocalProcessTerminalView {
    var onInput: (() -> Void)?
    private var sendingDirectory = false

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !sendingDirectory && !data.isEmpty { onInput?() }
        super.send(source: source, data: data)
    }

    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        super.send(source: self, data: data)
    }

    func sendDirectory(_ command: String) {
        sendingDirectory = true
        defer { sendingDirectory = false }
        send(txt: command)
    }
}

/// No shell input is retained. Even Return can mean a continuation or a here-document,
/// so only the user at an empty prompt (or a new session) can resume automatic input.
struct TerminalFollowState {
    private(set) var target: URL?
    private(set) var paused = false
    private(set) var local = false

    mutating func navigate(_ url: URL, enabled: Bool) {
        local = url.isFileURL
        target = local && enabled && !paused ? url : nil
    }

    mutating func cancel() { target = nil }

    mutating func receivedInput() {
        paused = true
        cancel()
    }

    mutating func resume() { paused = false }

    func command(for shell: String, enabled: Bool) -> String? {
        guard enabled, !paused, let path = target?.path, path.hasPrefix("/"),
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        // Quoting rules differ across interpreters. Never send shell code to an unknown program.
        switch shell {
        case "zsh", "bash", "sh", "dash", "ksh":
            return " cd \(RemoteParsing.quote(path))\r"
        case "fish":
            let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            return " cd '\(escaped)'\r"
        default: return nil
        }
    }
}

/// Dolphin's Terminal panel (F4): an embedded terminal that follows the view's folder, and moves the
/// view when the shell changes directory. Uses SwiftTerm instead of the Konsole KPart.
final class TerminalPanel: NSView, LocalProcessTerminalViewDelegate {
    private(set) lazy var terminalView: FollowingTerminalView = makeTerminal()
    /// Called when the shell's working directory changes (view follows the terminal).
    var onDirectoryChange: ((URL) -> Void)?

    private var started = false
    /// Set by `terminate()`: the window is closing, so an exiting shell is not replaced.
    private var isShutDown = false
    private var pollTimer: Timer?
    /// Folder the view and terminal last agreed on.
    private var lastSyncedDir: String? {
        didSet { if let lastSyncedDir { header.directory = (lastSyncedDir as NSString).abbreviatingWithTildeInPath } }
    }
    private var followState = TerminalFollowState()
    private var wanted: URL? { followState.target }
    /// `wanted` with symlinks resolved: the shell's folder is read from the process, which reports real paths
    /// (/tmp/x is /private/tmp/x), so comparisons use these.
    private var wantedReal: String?
    /// The view's folder as last given to `follow`, and its real path.
    private var followed: (url: URL, real: String)?
    /// Last folder the shell reported itself (OSC 7), local only: preferred over the real path for the view.
    private var reportedDir: String?
    private var syncDeadline = Date.distantPast
    private var lastSentCd = Date.distantPast
    private var lastSentTarget: String?

    private let hairline = NSView()

    private enum Timing {
        /// The shell's folder is polled this often while the panel is visible.
        static let pollInterval: TimeInterval = 0.12
        /// Login shells may `cd` elsewhere in their rc files; the start folder is enforced this long.
        static let startupSyncWindow: TimeInterval = 8
        /// How long a view → terminal `cd` waits for the shell to become idle.
        static let syncWindow: TimeInterval = 3
        /// A `cd` to the same folder is re-sent after this long if it seems lost.
        static let resendDelay: TimeInterval = 1.5
        /// Grace period after SIGHUP before a closing window's shell is killed.
        static let killDelay: TimeInterval = 1
    }

    private let header = TerminalHeader()
    private weak var attachedTerminal: FollowingTerminalView?
    private var headerHeight: CGFloat {
        let wanted = DesignStyle.metric("terminalHeaderHeight", 0)
        return bounds.height >= wanted + 48 ? wanted : 0
    }

    private var terminalFrame: CGRect {
        let inset = headerHeight > 0 ? DesignStyle.metric("gutter", 8) + 14 : 4
        let top = headerHeight > 0 ? headerHeight + DesignStyle.metric("gutter", 8) + 4 : 3
        return CGRect(x: inset, y: top, width: max(1, bounds.width - inset - 2), height: max(1, bounds.height - top - 2))
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        DesignStyle.stylePane(self)
        hairline.wantsLayer = true
        Theme.whenChanged(self) { [weak self] in
            self?.layer?.backgroundColor = (DesignStyle.current == nil ? Theme.windowBackground : Theme.panelBackground).cgColor
            self?.needsLayout = true
            self?.hairline.layer?.backgroundColor = Theme.frame.cgColor
        }
        addSubview(hairline)
        addSubview(header)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)), name: Settings.changed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let h = headerHeight
        header.isHidden = h <= 0
        if !header.isHidden { header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: h) }
        let inset = h > 0 ? DesignStyle.metric("rowInset", 14) : 0
        hairline.frame = CGRect(x: inset, y: h, width: max(0, bounds.width - 2 * inset), height: h > 0 ? DesignStyle.metric("borderWidth", 1) : 1)
        attachedTerminal?.frame = terminalFrame
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Poll only while the panel is shown (hidden panels are removed from the window).
        if window == nil {
            cancelFollow()
            stopPolling()
            return
        }
        if started { startPolling() }
        if let p = wanted { follow(p) }
    }

    // MARK: Terminal setup

    private func makeTerminal() -> FollowingTerminalView {
        let t = FollowingTerminalView(frame: bounds)
        t.onInput = { [weak self] in self?.pauseFollow() }
        t.autoresizingMask = [.width, .height]
        t.processDelegate = self
        t.font = Theme.terminalFont()
        Theme.whenChanged(t) { [weak self, weak t] in if let t { self?.applyKonsoleColors(t) } }
        t.optionAsMetaKey = true
        t.menu = contextMenu(for: t)
        return t
    }

    /// Desert-Konsole.colorscheme (from the Desert theme pack) mapped onto the terminal, or its light counterpart.
    private func applyKonsoleColors(_ t: TerminalView) {
        let preferences = Settings.shared.appearancePreferences
        let theme = Theme.palette(dark: Theme.isDark)
        let scheme =
            preferences.terminalScheme == "Custom"
            ? preferences.customTerminalPalette : TerminalPalette.builtIns.first { $0.name == preferences.terminalScheme }
        let background = scheme?.background ?? theme[DesignStyle.current == nil ? .windowBackground : .panel]
        let foreground = scheme?.foreground ?? theme[.text]
        let colors = scheme?.colors ?? theme.terminalPalette
        let bg = NSColor(rgb: background.red, background.green, background.blue)
        t.nativeBackgroundColor = bg
        t.nativeForegroundColor = NSColor(rgb: foreground.red, foreground.green, foreground.blue)
        layer?.backgroundColor = bg.cgColor
        t.caretColor = Theme.selectionAlternate
        t.selectedTextBackgroundColor = Theme.selection
        let font = Theme.terminalFont()
        if t.font != font { t.font = font }
        let spacing = DesignStyle.metric("terminalLineSpacing", 1)
        if t.lineSpacing != spacing { t.lineSpacing = spacing }
        t.changeScrollback(preferences.scrollback)
        t.getTerminal().setCursorStyle(preferences.cursor == "bar" ? .steadyBar : preferences.cursor == "underline" ? .steadyUnderline : .steadyBlock)
        t.installColors(colors.map { SwiftTerm.Color(red: UInt16($0.red * 257), green: UInt16($0.green * 257), blue: UInt16($0.blue * 257)) })
    }

    private func contextMenu(for t: TerminalView) -> NSMenu {
        let m = NSMenu()
        // Aimed at the terminal: right-clicking it doesn't focus it, and through the responder chain Copy/Paste
        // would reach the file view (copying or pasting files).
        m.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "").target = t
        m.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "").target = t
        m.addItem(.separator())
        let follow = NSMenuItem(title: "Follow Directory Switch", action: #selector(toggleFollow(_:)), keyEquivalent: "")
        follow.target = self
        let resume = NSMenuItem(title: "Resume Folder Changes at an Empty Prompt", action: #selector(resumeFollow), keyEquivalent: "")
        resume.target = self
        resume.toolTip = "Typing pauses automatic cd to protect your input. Resume only when the shell is ready and the command line is empty."
        m.addItem(resume)
        m.addItem(follow)
        m.delegate = self
        return m
    }

    @objc private func toggleFollow(_ s: NSMenuItem) { Settings.shared.terminalFollowsDirectory.toggle() }

    @objc private func settingsChanged(_ note: Notification) {
        guard note.object == nil || note.object as? String == "termFollow" else { return }
        if !Settings.shared.terminalFollowsDirectory { cancelFollow() }
    }

    private func cancelFollow() {
        followState.cancel()
        wantedReal = nil
        lastSentTarget = nil
    }

    private func pauseFollow() {
        cancelFollow()
        followState.receivedInput()
    }

    @objc private func resumeFollow() {
        guard !terminalView.hasMarkedText(), !hasRunningProgram else { return }
        followState.resume()  // Only future navigation may send a command.
    }

    /// Attach the terminal surface independently of starting its backing process.
    func attachTerminal(shell: String, directory: String) {
        attachedTerminal = terminalView
        header.shell = shell
        header.directory = directory
        terminalView.frame = terminalFrame
        terminalView.autoresizingMask = []
        addSubview(terminalView, positioned: .below, relativeTo: hairline)
    }

    /// Starts the user's login shell in `dir`. The terminal shows at once, without a startup clear.
    private func startIfNeeded(at dir: URL) {
        guard !started, !isShutDown else { return }
        started = true
        let t = terminalView
        let preferences = Settings.shared.appearancePreferences
        var shellEnvironment = ProcessInfo.processInfo.environment
        if let account = getpwuid(getuid()), let loginShell = account.pointee.pw_shell {
            shellEnvironment["SHELL"] = String(cString: loginShell)
        }
        let shell = preferences.shell.executable(custom: preferences.customShell, environment: shellEnvironment)
        attachTerminal(shell: (shell as NSString).lastPathComponent, directory: (dir.path as NSString).abbreviatingWithTildeInPath)
        let args = preferences.shell == .custom ? preferences.shellArguments : preferences.shell.arguments
        var env = ProcessInfo.processInfo.environment
        env["SHELL"] = shell
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Porpoise"
        env["PWD"] = dir.path
        t.startProcess(
            executable: shell, args: args, environment: env.map { "\($0.key)=\($0.value)" },
            execName: "-" + (shell as NSString).lastPathComponent, currentDirectory: dir.path)
        lastSyncedDir = Self.realPath(dir.path)
        guard wanted != nil else { startPolling(); return }
        wantedReal = Self.realPath(dir.path)
        followed = (dir, wantedReal ?? dir.path)
        syncDeadline = Date().addingTimeInterval(Timing.startupSyncWindow)
        startPolling()
    }

    // MARK: View → terminal

    /// `cd` into the view's folder when the shell is idle (Dolphin's sendCdToTerminal). Starts the shell on first use.
    func follow(_ url: URL) {
        guard !isShutDown else { return }
        cancelFollow()
        followed = nil
        reportedDir = nil
        followState.navigate(url, enabled: Settings.shared.terminalFollowsDirectory)
        guard window != nil else { return }
        if !started {
            startIfNeeded(at: url.isFileURL ? url : FileManager.default.homeDirectoryForCurrentUser)
            return
        }
        guard wanted != nil else { return }
        let real = Self.realPath(url.path)
        followed = (url, real)
        wantedReal = real
        syncDeadline = Date().addingTimeInterval(Timing.syncWindow)
        trySync()
    }

    private func trySync() {
        guard Settings.shared.terminalFollowsDirectory else { cancelFollow(); return }
        guard !terminalView.hasMarkedText() else { pauseFollow(); return }
        guard let url = wanted, let cur = currentDirectory else { return }
        if cur == (wantedReal ?? url.path) || cur == url.path { cancelFollow(); lastSyncedDir = cur; return }
        if Date() > syncDeadline {
            // Gave up (a program kept running, or the cd failed): accept where the shell is, so the
            // view isn't sent back there on the next poll.
            cancelFollow()
            lastSyncedDir = cur
            return
        }
        let foreground = foregroundGroup
        guard foreground > 0, !terminalView.getTerminal().isCurrentBufferAlternate,
            lastSentTarget != url.path || Date().timeIntervalSince(lastSentCd) > Timing.resendDelay,
            let command = followState.command(
                for: Self.processName(foreground).lowercased(),
                enabled: Settings.shared.terminalFollowsDirectory)
        else { return }
        lastSentTarget = url.path
        lastSentCd = Date()
        terminalView.sendDirectory(command)
    }

    // MARK: Terminal → view

    private func startPolling() {
        guard pollTimer == nil, started else { return }
        let t = Timer(timeInterval: Timing.pollInterval, repeats: true) { [weak self] _ in self?.pollDirectory() }
        RunLoop.current.add(t, forMode: .common)
        pollTimer = t
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func pollDirectory() {
        if wanted != nil { trySync(); return }
        guard started, !hasRunningProgram, let dir = currentDirectory, dir != lastSyncedDir else { return }
        lastSyncedDir = dir
        guard followState.local, Settings.shared.terminalFollowsDirectory else { return }
        // Already showing that folder under another name (a symlinked path such as /tmp): nothing to do.
        if let f = followed, f.real == dir { return }
        // The shell's own name for it (cd /tmp gives /tmp, not /private/tmp) when it reported one.
        if let r = reportedDir, Self.realPath(r) == dir { onDirectoryChange?(URL(fileURLWithPath: r)); return }
        onDirectoryChange?(URL(fileURLWithPath: dir))
    }

    /// The path with symlinks resolved (realpath keeps /private, unlike URL.resolvingSymlinksInPath).
    private static func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r)
    }

    // MARK: Shell state

    private var shellPid: pid_t { terminalView.process?.shellPid ?? 0 }
    private static let shellNames: Set<String> = ["zsh", "bash", "sh", "fish", "fizsh", "dash", "ksh", "tcsh", "nu", "xonsh", "elvish"]

    private static func processName(_ pid: pid_t) -> String {
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        proc_name(pid, &name, UInt32(name.count))
        return String(cString: name)
    }

    private static func isShell(_ pid: pid_t) -> Bool { shellNames.contains(processName(pid).lowercased()) }

    /// Process group in the terminal's foreground, 0 if unknown.
    private var foregroundGroup: pid_t {
        guard started, let fd = terminalView.process?.childfd, fd >= 0 else { return 0 }
        return max(0, tcgetpgrp(fd))
    }

    /// The interactive shell: the foreground process if it is a shell (handles wrappers like fizsh), else the spawned one.
    private var interactiveShellPid: pid_t {
        let fg = foregroundGroup
        return fg > 0 && Self.isShell(fg) ? fg : shellPid
    }

    /// Working directory of the shell (proc_pidinfo), nil if unknown.
    var currentDirectory: String? {
        let pid = interactiveShellPid
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// Whether a program other than the shell is in the foreground (no syncing then, like Dolphin).
    var hasRunningProgram: Bool {
        let fg = foregroundGroup
        return fg > 0 && fg != shellPid && !Self.isShell(fg)
    }

    /// Name of the foreground program (for the "still running" confirmation).
    var runningProgramName: String {
        let fg = foregroundGroup
        return fg > 0 ? Self.processName(fg) : ""
    }

    /// Ends the shell when the window closes: SIGHUP like a closed terminal, then SIGKILL if it lingers.
    /// The child is reaped so it doesn't stay a zombie.
    func terminate() {
        isShutDown = true
        stopPolling()
        cancelFollow()
        guard started, let process = terminalView.process else { return }
        let pid = process.shellPid
        process.terminate()
        started = false
        guard pid > 0 else { return }
        kill(pid, SIGHUP)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Timing.killDelay) {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == 0 {
                kill(pid, SIGKILL)
                waitpid(pid, &status, 0)
            }
        }
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    /// OSC 7 from the shell. Only a hint: the real folder is read from the process, which ignores stale reports
    /// during a view → terminal `cd` and remote paths sent by ssh sessions.
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard followState.local else { return }
        if let d = directory, let u = URL(string: d), u.isFileURL, u.host.map(Self.isLocalHost) ?? true { reportedDir = u.path }
        guard wanted == nil, started, !hasRunningProgram else { return }
        if currentDirectory != nil { pollDirectory(); return }
        // The process folder is unreadable: trust a local OSC 7 report.
        guard let d = directory, let u = URL(string: d), u.isFileURL, u.host.map(Self.isLocalHost) ?? true,
            u.path != lastSyncedDir
        else { return }
        lastSyncedDir = u.path
        if Settings.shared.terminalFollowsDirectory { onDirectoryChange?(URL(fileURLWithPath: u.path)) }
    }

    private static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h.isEmpty || h == "localhost" || h == localHostName
    }

    /// gethostname(), lowercased (Host/ProcessInfo host names can block on DNS).
    private static let localHostName: String = {
        var buf = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buf, buf.count - 1) == 0 else { return "" }
        return String(cString: buf).lowercased()
    }()

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        // Like Konsole's part: when the shell exits, start a fresh one next time the panel shows.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShutDown else { return }
            self.stopPolling()
            self.terminalView.removeFromSuperview()
            self.terminalView = self.makeTerminal()
            self.started = false
            self.followState = TerminalFollowState()
            self.wantedReal = nil
            self.followed = nil
            self.reportedDir = nil
            self.lastSyncedDir = nil
            self.lastSentTarget = nil
            NotificationCenter.default.post(name: .terminalExited, object: self)
        }
    }
}

extension TerminalPanel: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items.first { $0.action == #selector(resumeFollow) }?.isHidden =
            !followState.paused || !Settings.shared.terminalFollowsDirectory
        menu.items.last?.state = Settings.shared.terminalFollowsDirectory ? .on : .off
    }
}

extension Notification.Name {
    static let terminalExited = Notification.Name("PorpoiseTerminalExited")
}

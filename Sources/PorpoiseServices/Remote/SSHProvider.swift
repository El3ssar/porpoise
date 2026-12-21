import CryptoKit
import Foundation
import PorpoiseCore

/// Uses the user's own `ssh` (keys, agent, ~/.ssh/config, known_hosts) with a shared connection per host.
///
/// Every remote command is a POSIX `sh` script passed as one single-quoted word (`sh -c '…'`), and every path inside
/// it is single-quoted as well. The login shell first reads that word, so it must be sh-compatible (bash, zsh, dash…);
/// csh and fish read some quoting differently.
final class SSHProvider: RemoteProvider {
    let user: String?
    let host: String
    let port: Int?
    private var ssh: String { isolation?.executable ?? "/usr/bin/ssh" }

    /// Exit status our scripts use for "the destination already exists".
    private static let existsStatus: Int32 = 3
    /// Seconds an idle shared connection (ControlMaster) stays open after the last command.
    private static let controlPersist = 180
    private static let connectTimeout = 12
    private static let controlDir: URL = {
        let u = Settings.cachesFolder
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// What tests change: extra ssh options (their own key and known_hosts instead of ~/.ssh), the folder for the
    /// shared connection's socket, and no password prompt (or a script of their own as the prompt).
    struct Isolation {
        var options: [String]
        var controlDir: URL
        var askPass: String? = nil
        var executable: String = "/usr/bin/ssh"
        var transfer: ((String, [String]) throws -> Data)?
        var extract: ((URL, URL) throws -> Void)?
    }
    let isolation: Isolation?
    /// Where the connection's saved profile (jump hosts, key) is looked up.
    private let profiles: ConnectionProfiles
    private let reconnect: ReconnectPolicy
    /// Sleeps between reconnection tries; tests record instead.
    var wait: (TimeInterval) -> Void = SSHProvider.waitUnlessCancelled

    /// Whether a command ever reached the server: only then is a lost connection worth trying again.
    private var connected: Bool {
        get { stateLock.withLock { everConnected } }
        set { stateLock.withLock { everConnected = newValue } }
    }
    private var everConnected = false
    private let stateLock = NSLock()

    init(
        url: URL, isolation: Isolation? = nil, profiles: ConnectionProfiles = .shared, reconnect: ReconnectPolicy = ReconnectPolicy()
    ) {
        user = url.user
        host = url.host ?? "localhost"
        port = url.port
        self.isolation = isolation
        self.profiles = profiles
        self.reconnect = reconnect
    }

    /// The server's address as a URL, which is how a saved profile is matched.
    private var serverURL: URL? {
        var c = URLComponents()
        c.scheme = "sftp"
        c.host = host
        c.port = port
        c.user = user
        return c.url
    }

    private var target: String { user.map { "\($0)@\(host)" } ?? host }

    /// The shared connection's socket. Socket paths are limited to 104 bytes and ssh adds a temporary suffix while
    /// creating it, so instead of ssh's 40-character %C this is a 16-character hash of user, host and port.
    private var controlPath: String {
        let key = "\(user ?? "")@\(host):\(port.map(String.init) ?? "")"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\((isolation?.controlDir ?? Self.controlDir).path)/cm-\(hash)"
    }

    /// Ends the shared master connection, if one is up.
    func disconnect() {
        _ = try? Shell.run(ssh, baseArgs + ["-O", "exit", "--", target], timeout: 3)
    }

    /// Retires the shared connection: it takes no new commands, so the next one connects afresh, while commands still
    /// running on it (a transfer on a network that still works) finish. A connection that is dead ends with them.
    func retire() {
        _ = try? Shell.run(ssh, baseArgs + ["-O", "stop", "--", target], timeout: 3)
    }

    private var baseArgs: [String] {
        // ssh keeps the first value it gets for an option, so the isolation's come first.
        var a =
            (isolation?.options ?? []) + (serverURL.map(profiles.sshOptions(for:)) ?? []) + [
                "-o", "ControlMaster=auto", "-o", "ControlPath=\(controlPath)",
                "-o", "ControlPersist=\(Self.controlPersist)", "-o", "ConnectTimeout=\(Self.connectTimeout)",
                "-o", "LogLevel=ERROR", "-o", "ServerAliveInterval=30",
            ]
        if let p = port { a += ["-p", String(p)] }
        // Test runs keep host keys out of ~/.ssh/known_hosts.
        if let kh = TestEnvironment.knownHosts.value() {
            a += ["-o", "UserKnownHostsFile=\(kh)", "-o", "StrictHostKeyChecking=accept-new"]
        }
        return a
    }

    private var env: [String: String] {
        guard let isolation else {
            return HostKeys.agentEnvironment().merging(["SSH_ASKPASS": AskPass.scriptPath, "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": ":0"]) { $1 }
        }
        guard let ask = isolation.askPass else { return [:] }
        return ["SSH_ASKPASS": ask, "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": ":0"]
    }

    /// Remote path as a shell word; "/~/x" (or empty) is relative to the remote home.
    func shellPath(_ url: URL) -> String {
        var p = url.path
        if p.isEmpty || p == "/~" { return "\"$HOME\"" }
        if p.hasPrefix("/~/") { p.removeFirst(3); return "\"$HOME\"/" + RemoteParsing.quote(p) }
        return RemoteParsing.quote(p)
    }

    /// The remote root or home folder, which must never be deleted wholesale.
    private func isTopFolder(_ url: URL) -> Bool { ["", "/", "/~", "/~/"].contains(url.path) }

    /// ssh's failure when the connection was lost, carried through the reconnection tries.
    private struct Lost: Error {
        let result: Shell.Result
        let beforeStart: Bool
    }

    /// Runs `script` with the remote `sh`. A lost connection (sleep, a network change) is made again and the command
    /// run again, if the connection worked before: any command that is `idempotent` (safe to run twice), the others
    /// only when ssh never reached the server.
    private func run(
        _ script: String, stdin: Data? = nil, stdinFile: URL? = nil, stdoutFile: URL? = nil, idempotent: Bool = true
    ) throws -> Shell.Result {
        // A host or user starting with "-" would be read as an ssh option (-oProxyCommand=… runs commands locally).
        guard !host.hasPrefix("-"), !(user ?? "").hasPrefix("-") else { throw RemoteError.failed("Invalid server name “\(target)”.") }
        do {
            let policy = Shell.currentTransferControl?.managesRetries == true ? ReconnectPolicy.never : reconnect
            return try policy.run(
                connectedBefore: { connected }, isLoss: { ($0 as? Lost).map { idempotent || $0.beforeStart } ?? false },
                wait: wait, reconnect: { disconnect() }
            ) {
                let r = try attempt(script, stdin: stdin, stdinFile: stdinFile, stdoutFile: stdoutFile)
                if ReconnectPolicy.isConnectionLoss(sshStatus: r.status, stderr: r.err) {
                    throw Lost(result: r, beforeStart: ReconnectPolicy.isConnectFailure(sshStatus: r.status, stderr: r.err))
                }
                if r.status != ReconnectPolicy.sshErrorStatus { connected = true }
                return r
            }
        } catch let lost as Lost {
            return lost.result
        }
    }

    /// One run of `script`. When the server's key changed, the user is shown its new fingerprint; if they accept it,
    /// the old key is removed and the command runs again, letting ssh record only a key with that same fingerprint.
    private func commandArguments(_ script: String) -> [String] {
        ["--", target, "sh -c " + RemoteParsing.quote(script)]
    }

    private func attempt(_ script: String, stdin: Data?, stdinFile: URL?, stdoutFile: URL?) throws -> Shell.Result {
        let command = commandArguments(script)
        let r = try Shell.run(ssh, baseArgs + command, env: env, stdin: stdin, stdoutFile: stdoutFile, stdinFile: stdinFile)
        guard r.status == ReconnectPolicy.sshErrorStatus, let change = HostKeyFingerprint.change(inSSHError: r.err) else { return r }
        guard let name = HostKeys.effective(host: host, user: user, port: port, options: baseArgs)?.knownHostsName else {
            throw RemoteError.failed("Could not resolve the server's host-key settings.")
        }
        guard let file = change.knownHostsFile, Self.confirmChangedHostKey(name, change) else {
            throw RemoteError.failed("The key of \(name) has changed (now \(change.fingerprint)), and it wasn't accepted.")
        }
        // Asked again, ssh takes the accepted fingerprint as the answer only if the key it's shown has exactly that one.
        let approve = ["-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask", "-o", "ControlPath=none"]
        var approveEnv = env
        approveEnv[HostKeyFingerprint.answerVariable] = change.fingerprint
        if approveEnv["SSH_ASKPASS"] == nil { approveEnv["SSH_ASKPASS"] = AskPass.scriptPath; approveEnv["SSH_ASKPASS_REQUIRE"] = "force" }
        return try HostKeys.replacing(name: name, in: file, fingerprint: change.fingerprint) { temporary in
            try Shell.run(
                ssh, ["-o", "UserKnownHostsFile=\(temporary)"] + approve + baseArgs + command,
                env: approveEnv, stdin: stdin, stdoutFile: stdoutFile, stdinFile: stdinFile)
        }
    }

    private static func confirmChangedHostKey(_ name: String, _ change: HostKeyFingerprint.Change) -> Bool {
        if Thread.isMainThread { return MainActor.assumeIsolated { RemoteFS.confirmHostKeyChange(name, change) } }
        return DispatchQueue.main.sync { RemoteFS.confirmHostKeyChange(name, change) }
    }

    /// Sleeps `seconds` in short steps, ending early when the transfer it runs for is cancelled.
    static func waitUnlessCancelled(_ seconds: TimeInterval) {
        waitUnlessCancelled(seconds, now: Date.init, sleep: Thread.sleep(forTimeInterval:))
    }

    static func waitUnlessCancelled(_ seconds: TimeInterval, now: () -> Date, sleep: (TimeInterval) -> Void) {
        let control = Shell.currentTransferControl
        let end = now().addingTimeInterval(seconds)
        while now() < end {
            if control?.isCancelled() == true || control?.isInterrupted() == true { return }
            sleep(min(0.1, max(0, end.timeIntervalSince(now()))))
        }
    }

    /// Runs `script` and returns its output; a non-zero exit becomes an error with ssh's message.
    @discardableResult
    func exec(idempotent: Bool = true, _ script: String, stdin: Data? = nil) throws -> Data {
        if let transfer = isolation?.transfer {
            return try transfer("list", baseArgs + commandArguments(script))
        }
        let r = try run(script, stdin: stdin, idempotent: idempotent)
        try check(r, fallback: "ssh to \(host) failed (\(r.status)).")
        return r.out
    }

    private func check(_ r: Shell.Result, fallback: String) throws {
        guard r.status != 0 else { return }
        let t = r.err.split(separator: "\n").filter { !$0.contains("Warning: Permanently added") }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if ReconnectPolicy.isConnectionLoss(sshStatus: r.status, stderr: r.err) {
            throw TransferConnectionError(message: t.isEmpty ? "Waiting for network" : t)
        }
        throw RemoteError.failed(t.isEmpty ? fallback : t)
    }

    func rootTitle(_ url: URL) -> String { target }

    func list(_ folder: URL) throws -> [FileItem] {
        Self.parseListing(String(decoding: try exec(Self.listScript(shellPath(folder))), as: UTF8.self), folder: folder)
    }

    /// Lists the folder `folderWord` (a shell word): GNU find where available, else BSD stat (whose format writes a
    /// tab as `%t`; a `\t` would be printed as it is). Records end with NUL so names may contain newlines. stat adds
    /// its newline only when the output doesn't already end with one (a name ending in "\n"), so `-n` turns that off
    /// and the newline `parseBSDStat` expects is printed separately. A link to a folder is typed
    /// "Directory Symbolic Link", so it browses like the folder.
    static func listScript(_ folderWord: String) -> String {
        """
        cd \(folderWord) || exit 2
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
          LC_ALL=C find . -mindepth 1 -maxdepth 1 -printf '%y%Y\\t%s\\t%T@\\t%m\\t%u\\t%g\\t%l\\t%f\\0'; echo __GNU__
        else
          for f in .* *; do
            case "$f" in .|..) continue;; esac
            if [ -e "$f" ] || [ -L "$f" ]; then
              d=; if [ -L "$f" ] && [ -d "$f" ]; then d='Directory '; fi
              stat -n -f "$d%HT%t%z%t%m%t%Lp%t%Su%t%Sg%t%Y%t%N" "./$f" && printf '\\n\\0'
            fi
          done; echo __BSD__
        fi
        """
    }

    /// Items from `listScript`'s output.
    static func parseListing(_ text: String, folder: URL) -> [FileItem] {
        var out = text
        let base = folder.path.hasSuffix("/") ? folder : folder.appendingPathComponent("", isDirectory: true)
        if out.hasSuffix("__BSD__\n") {
            out.removeLast("__BSD__\n".count)
            return RemoteParsing.parseBSDStat(out, folder: base)
        }
        if out.hasSuffix("__GNU__\n") { out.removeLast("__GNU__\n".count) }
        return RemoteParsing.parseFind(out, folder: base)
    }

    func download(_ remote: URL, into localFolder: URL) throws -> URL {
        let name = remote.lastPathComponent
        return try RemoteFS.downloadStaged(name, into: localFolder) { staging in
            // tar keeps folders, permissions and times; streamed through the shared connection.
            let tmp = (isolation?.controlDir ?? FileManager.default.temporaryDirectory).appendingPathComponent("dl-\(UUID().uuidString).tar")
            defer { try? FileManager.default.removeItem(at: tmp) }
            // A symlink to a file is downloaded as the file (-h), so opening it opens its content; links
            // to folders and everything else stay as they are.
            let item = RemoteParsing.quote("./" + name)
            let script =
                "cd \(shellPath(remote.deletingLastPathComponent())) && "
                + "if [ -L \(item) ] && [ -f \(item) ]; then tar -chf - \(item); else tar -cf - \(item); fi"
            if let transfer = isolation?.transfer, let extract = isolation?.extract {
                try transfer("download", baseArgs + commandArguments(script)).write(to: tmp, options: .withoutOverwriting)
                try extract(tmp, staging)
                return
            }
            try check(try run(script, stdoutFile: tmp), fallback: "Could not download “\(name)”.")
            let x = try Shell.run("/usr/bin/tar", ["-xf", tmp.path, "-C", staging.path])
            if x.status != 0 { throw RemoteError.failed(x.err) }
        }
    }

    func upload(_ local: URL, into remoteFolder: URL) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ul-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // "./name" so a name starting with "-" isn't read as a tar option.
        let c = try Shell.run(
            "/usr/bin/tar",
            [
                "--no-mac-metadata", "-cf", tmp.path, "-C", local.deletingLastPathComponent().path,
                "./" + local.lastPathComponent,
            ], env: ["COPYFILE_DISABLE": "1"])
        if c.status != 0 { throw RemoteError.failed(c.err) }
        let r = try run("cd \(shellPath(remoteFolder)) && tar -xf -", stdinFile: tmp)
        try check(r, fallback: "Could not upload “\(local.lastPathComponent)”.")
    }

    func createFolder(_ remote: URL) throws {
        try RemoteFS.checkName(remote.lastPathComponent)
        let result = try run("mkdir -p -- \(shellPath(remote.deletingLastPathComponent())) && mkdir -- \(shellPath(remote))", idempotent: false)
        try check(result, fallback: "Could not create “\(remote.lastPathComponent)”; its name may already be in use.")
    }

    func createFile(_ remote: URL, contents: Data) throws {
        try RemoteFS.checkName(remote.lastPathComponent)
        let target = shellPath(remote)
        // POSIX noclobber opens the leaf exclusively, including when another writer wins after the preflight.
        // Never retry a possibly committed creation after a lost connection.
        let result = try run(
            "if [ -e \(target) ] || [ -L \(target) ]; then exit \(Self.existsStatus); fi; set -C; cat > \(target)",
            stdin: contents, idempotent: false)
        if result.status == Self.existsStatus { throw RemoteError.exists(remote.lastPathComponent) }
        try check(result, fallback: "Could not create “\(remote.lastPathComponent)” without replacing an existing item.")
    }

    func delete(_ remote: [URL]) throws {
        if let top = remote.first(where: isTopFolder) { throw RemoteError.failed("“\(top.path)” is a top folder and can't be deleted.") }
        try exec("rm -rf -- " + remote.map(shellPath).joined(separator: " "))
    }

    func makeFolder(_ remote: URL) throws { try exec("mkdir -p -- \(shellPath(remote))") }

    func removeEmptyFolder(_ remote: URL) throws { try exec(idempotent: false, "rmdir -- \(shellPath(remote))") }

    func rename(_ remote: URL, to newName: String) throws {
        try RemoteFS.checkName(newName)
        let src = shellPath(remote), dst = shellPath(remote.deletingLastPathComponent().appendingPathComponent(newName))
        let r = try run("if [ -e \(dst) ] || [ -L \(dst) ]; then exit \(Self.existsStatus); fi; mv -- \(src) \(dst)", idempotent: false)
        if r.status == Self.existsStatus { throw RemoteError.exists(newName) }
        try check(r, fallback: "Could not rename “\(remote.lastPathComponent)”.")
    }

    /// The trailing "/" makes mv/cp fail instead of renaming when the destination folder is missing.
    func move(_ remote: [URL], into folder: URL) throws {
        for source in remote {
            let target = shellPath(folder.appendingPathComponent(source.lastPathComponent))
            let result = try run(
                "if [ -e \(target) ] || [ -L \(target) ]; then exit \(Self.existsStatus); fi; mv -- \(shellPath(source)) \(shellPath(folder))/",
                idempotent: false)
            if result.status == Self.existsStatus { throw RemoteError.exists(source.lastPathComponent) }
            try check(result, fallback: "Could not move “\(source.lastPathComponent)”.")
        }
    }

    func copy(_ remote: [URL], into folder: URL) throws {
        for source in remote {
            let target = shellPath(folder.appendingPathComponent(source.lastPathComponent))
            let result = try run(
                "if [ -e \(target) ] || [ -L \(target) ]; then exit \(Self.existsStatus); fi; cp -R -p -n -- \(shellPath(source)) \(shellPath(folder))/",
                idempotent: false)
            if result.status == Self.existsStatus { throw RemoteError.exists(source.lastPathComponent) }
            try check(result, fallback: "Could not copy “\(source.lastPathComponent)”.")
        }
    }
}

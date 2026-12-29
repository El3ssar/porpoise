import Foundation
import PorpoiseCore

/// Android over adb. `adb shell` runs its argument with the device's sh, so paths are single-quoted.
final class ADBProvider: RemoteProvider, RemoteTransferTargetChecking {
    let serial: String
    /// The phone's name once adb gave it (read on any thread: breadcrumbs ask on the main one).
    private var model: String? {
        get { modelLock.withLock { _model } }
        set { modelLock.withLock { _model = newValue } }
    }
    private var _model: String?
    private let modelLock = NSLock()
    /// When the name was last asked of adb (it's asked again after a while if it wasn't known then).
    private var askedAt: Date?
    /// Printed by our rename script when the target exists (older adb doesn't pass exit codes on).
    private static let existsMarker = "__PORPOISE_EXISTS__"

    /// adb is looked up on every use (it may be installed while Porpoise runs); tests pass their own.
    private let tool: String?
    private var adbPath: String? { tool ?? Self.adbPath }

    typealias Execute = ([String]) throws -> (Int32, Data, String)
    private let execute: Execute?
    init(serial: String, adb: String? = nil, execute: Execute? = nil) {
        self.execute = execute
        self.serial = serial
        tool = adb
    }

    static var adbPath: String? { AndroidTools.adbPath }

    static func devices(timeout: TimeInterval = 0, adb: String? = nil, execute: Execute? = nil) -> [(serial: String, model: String)] {
        if let execute {
            guard let (status, data, _) = try? execute(["devices", "-l"]), status == 0 else { return [] }
            return RemoteParsing.parseADBDevices(String(decoding: data, as: UTF8.self))
        }
        guard let adb = adb ?? adbPath else { return [] }
        AndroidTools.willUseServer()
        guard let r = try? Shell.run(adb, ["devices", "-l"], timeout: timeout) else { return [] }
        return RemoteParsing.parseADBDevices(String(decoding: r.out, as: UTF8.self))
    }

    /// How long the phone's name may take to come from adb.
    var titleTimeout: TimeInterval = 3
    /// How long before asking adb again for a name it didn't give.
    static let titleRetry: TimeInterval = 10
    /// Where adb is asked for the name: a queue of its own, which always gets a thread (the shared utility queues
    /// may get none for a long while when every core is busy).
    private let titleQueue = DispatchQueue(label: "porpoise.adb.title", qos: .utility)

    /// Returns once the name asked for so far has been looked up (tests).
    func waitForTitleLookup() { titleQueue.sync {} }

    /// The phone's name; its serial number until adb has given it. Breadcrumbs ask on the main thread on every redraw:
    /// adb is asked on another one, and `RemoteFS.titlesChanged` is posted once the name is there.
    func rootTitle(_ url: URL) -> String {
        if execute != nil { return serial }
        if let m = model { return m }
        let due = modelLock.withLock {
            guard askedAt.map({ Date().timeIntervalSince($0) > Self.titleRetry }) ?? true else { return false }
            askedAt = Date()
            return true
        }
        if due {
            let timeout = titleTimeout, tool = tool, serial = serial
            titleQueue.async { [weak self] in
                guard let m = Self.devices(timeout: timeout, adb: tool).first(where: { $0.serial == serial })?.model else { return }
                self?.model = m
                DispatchQueue.main.async { NotificationCenter.default.post(name: RemoteFS.titlesChanged, object: nil) }
            }
        }
        return serial
    }

    private func adb(_ args: [String]) throws -> Data {
        if let execute {
            let (status, data, error) = try execute(["-s", serial] + args)
            guard status == 0 else { throw RemoteError.failed(error.isEmpty ? "adb failed (\(status))" : error) }
            return data
        }
        guard let adb = adbPath else {
            throw RemoteError.unsupported(
                "Android support needs adb. Install it with: brew install android-platform-tools — then enable USB debugging on the phone.")
        }
        AndroidTools.willUseServer()
        let r = try Shell.run(adb, ["-s", serial] + args)
        if r.status != 0 { throw RemoteError.failed(r.err.isEmpty ? "adb failed (\(r.status))" : r.err) }
        return r.out
    }

    @discardableResult
    private func shell(_ script: String) throws -> String { String(decoding: try adb(["shell", script]), as: UTF8.self) }

    /// The device root maps to shared storage.
    private func path(_ url: URL) -> String { url.path.isEmpty || url.path == "/" ? "/sdcard" : url.path }
    private func q(_ url: URL) -> String { RemoteParsing.quote(path(url)) }

    func list(_ folder: URL) throws -> [FileItem] {
        let out = try shell("ls -la \(RemoteParsing.quote(path(folder) + "/"))")
        if out.contains("Permission denied") && out.split(separator: "\n").count < 2 { throw RemoteError.failed("Permission denied") }
        var base = URLComponents(url: folder, resolvingAgainstBaseURL: false)
        if folder.path.isEmpty || folder.path == "/" { base?.path = "/sdcard/" }
        let dir = base?.url ?? folder
        return RemoteParsing.parseLsLong(out, folder: dir.appendingPathComponent("", isDirectory: true))
    }

    func download(_ remote: URL, into localFolder: URL) throws -> URL {
        try RemoteFS.downloadStaged(remote.exactFileName, into: localFolder) { staging in
            _ = try adb(["pull", path(remote), staging.path])
        }
    }

    func upload(_ local: URL, into remoteFolder: URL) throws { _ = try adb(["push", local.path, path(remoteFolder) + "/"]) }

    func delete(_ remote: [URL]) throws {
        if let top = remote.first(where: { ["/", "/sdcard", "/sdcard/"].contains(path($0)) }) {
            throw RemoteError.failed("“\(path(top))” is a top folder and can't be deleted.")
        }
        try shell("rm -rf " + remote.map(q).joined(separator: " "))
    }

    func createFolder(_ remote: URL) throws {
        try RemoteFS.checkName(remote.exactFileName)
        try shell("mkdir -p \(q(remote.deletingLastPathComponent())) && mkdir \(q(remote))")
    }

    func makeFolder(_ remote: URL) throws { try shell("mkdir -p \(q(remote))") }

    func removeEmptyFolder(_ remote: URL) throws { try shell("rmdir \(q(remote))") }

    func rename(_ remote: URL, to newName: String) throws {
        try RemoteFS.checkName(newName)
        let dst = q(remote.deletingLastPathComponent().appendingPathComponent(newName))
        let out = try shell("if [ -e \(dst) ] || [ -L \(dst) ]; then echo \(Self.existsMarker); else mv \(q(remote)) \(dst); fi")
        if out.contains(Self.existsMarker) { throw RemoteError.exists(newName) }
    }

    func transferTargetExists(_ target: URL) throws -> Bool {
        let parent = q(target.deletingLastPathComponent()), target = q(target)
        let output = try shell(
            "if [ -d \(parent) ] && [ -r \(parent) ] && [ -x \(parent) ]; then "
                + "if [ -e \(target) ] || [ -L \(target) ]; then printf yes; else printf no; fi; fi")
        guard output == "yes" || output == "no" else { throw RemoteError.failed("Could not check the destination folder.") }
        return output == "yes"
    }

    func move(_ remote: [URL], into folder: URL) throws {
        try relocate(remote, into: folder, command: "mv")
    }

    func copy(_ remote: [URL], into folder: URL) throws {
        try relocate(remote, into: folder, command: "cp -r")
    }
    private func relocate(_ remote: [URL], into folder: URL, command: String) throws {
        for source in remote {
            let target = q(folder.appendingPathComponent(source.exactFileName))
            let result = try shell(
                "if [ -e \(target) ] || [ -L \(target) ]; then echo \(Self.existsMarker); else \(command) \(q(source)) \(q(folder))/; fi")
            if result.contains(Self.existsMarker) { throw RemoteError.exists(source.exactFileName) }
        }
    }

}

extension ADBProvider {
    /// A NUL cannot occur in a directory listing. Discard incomplete replies and let
    /// the ordinary single-folder path report errors at the right point in traversal.
    func listSiblings(_ folders: [URL]) throws -> [[FileItem]] {
        let script = folders.map { "ls -la " + RemoteParsing.quote(path($0) + "/") + " && printf '\\000'" }
            .joined(separator: " && ")
        let data = try adb(["shell", script])
        let parts = data.split(separator: 0, omittingEmptySubsequences: false)
        guard parts.count == folders.count + 1, parts.last?.isEmpty == true else {
            throw RemoteError.failed("Incomplete Android folder listing.")
        }
        return zip(parts, folders).map { part, folder in
            RemoteParsing.parseLsLong(String(decoding: part, as: UTF8.self), folder: folder.appendingPathComponent("", isDirectory: true))
        }
    }

    /// adb features reports the intersection supported by this host and device.
    /// Older installations must continue to work without compression flags.
    func pullOptions() -> [String] {
        guard let data = try? adb(["features"]) else { return [] }
        let features = Set(String(decoding: data, as: UTF8.self).split(whereSeparator: { $0.isWhitespace || $0 == "," }))
        guard features.contains("sendrecv_v2") else { return [] }
        if features.contains("sendrecv_v2_zstd") { return ["-z", "zstd"] }
        if features.contains("sendrecv_v2_lz4") { return ["-z", "lz4"] }
        return []
    }

    /// Check and publish a single staged upload in one shell round trip.
    /// Recheck size before publication, and require explicit acknowledgement.
    func publishLargeFile(_ staged: URL, to target: URL, size: Int64) throws -> Bool {
        guard staged.exactFileName.utf8.elementsEqual(target.exactFileName.utf8) else {
            throw RemoteError.failed("The staged Android filename changed.")
        }
        let reply = try shell(
            """
            f=\(q(staged))
            t=\(q(target))
            p=\(q(target.deletingLastPathComponent()))
            [ -d "$p" ] && [ -r "$p" ] && [ -x "$p" ] || exit 1
            [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %s "$f")" = \(size) ] || exit 1
            if [ -e "$t" ] || [ -L "$t" ]; then printf exists
            elif mv -n "$f" "$p/" && [ ! -e "$f" ]; then printf ok
            fi
            """)
        if reply == "exists" { return false }
        guard reply == "ok" else { throw RemoteError.failed("Could not confirm the uploaded file on the phone.") }
        return true
    }

    func stageFiles(_ urls: [URL], into stage: URL, pullOptions: [String] = []) throws {
        if stage.isFileURL {
            _ = try adb(["pull"] + pullOptions + urls.map(path) + [stage.path])
        } else {
            _ = try adb(["push"] + urls.map(\.path) + [path(stage) + "/"])
        }
    }

    /// One stat invocation for the entire batch. Names are arguments only. The
    /// output must match every expected size, in order, before any rename.
    private func verifyFiles(_ files: [FileItem], in stage: URL) throws -> String {
        var script = "cd \(q(stage)) || exit 1\n"
        script += "[ -r .. ] && [ -x .. ] || exit 1\n"
        var operands = [String]()
        for file in files {
            try RemoteFS.checkName(file.name)
            let operand = "./" + RemoteParsing.quote(file.name)
            operands.append(operand)
            script += "[ -f \(operand) ] && [ ! -L \(operand) ] || break_batch\n"
        }
        let sizes = files.map { String($0.size) }.joined(separator: "\n")
        script += "sizes=$(stat -c %s \(operands.joined(separator: " "))) || break_batch\n"
        script += "[ \"$sizes\" = '\(sizes)' ] || break_batch\n"
        return "break_batch() { printf .; exit 0; }\n" + script
    }

    func publishFolder(_ files: [FileItem], from stage: URL, to target: URL) throws -> Bool {
        var script = try verifyFiles(files, in: stage)
        script += """
            cd .. || exit 1
            f=\(q(stage))
            t=\(q(target))
            [ ! -e "$t" ] && [ ! -L "$t" ] || break_batch
            mv -nT "$f" "$t" && [ ! -e "$f" ] || break_batch
            printf 1.
            """
        switch try shell(script) {
        case "1.": return true
        case ".": return false
        default: throw RemoteError.failed("Could not confirm folder delivery to the phone.")
        }
    }

    /// The private stage is a direct child of the destination. Never overwrite a
    /// late arrival or move into a directory. Only acknowledge a contiguous prefix.
    func publishFiles(_ files: [FileItem], from stage: URL) throws -> Int {
        var script = try verifyFiles(files, in: stage)
        for file in files {
            let name = RemoteParsing.quote(file.name)
            script += """
                f=./\(name)
                t=../\(name)
                [ ! -e "$t" ] && [ ! -L "$t" ] || break_batch
                mv -nT "$f" "$t" && [ ! -e "$f" ] || break_batch
                printf 1

                """
        }
        let reply = try shell(script + "printf .")
        guard reply.last == ".", reply.dropLast().allSatisfy({ $0 == "1" }), reply.count <= files.count + 1 else {
            throw RemoteError.failed("Could not confirm which files reached the phone.")
        }
        return reply.count - 1
    }
}

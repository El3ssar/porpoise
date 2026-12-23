import AVFoundation
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

/// Video for the Information panel in any format and size. AVFoundation plays what it can directly; anything else
/// (MKV, WebM, AVI, WMV, FLV…) goes through ffmpeg into a live HLS stream, repackaged (fast, no quality loss) when the
/// codecs allow it, or converted with the hardware encoder otherwise, served to AVPlayer from 127.0.0.1.
public final class VideoPreview {
    public static let shared = VideoPreview()

    static let videoExtensions: Set<String> = [
        "mkv", "webm", "avi", "wmv", "flv", "f4v", "ogv", "ogg", "mpg", "mpeg", "m2v", "ts",
        "m2ts", "mts", "vob", "divx", "xvid", "3gp", "3g2", "rm", "rmvb", "asf", "mxf", "nut", "y4m",
    ]
    public static func isVideoExtension(_ ext: String) -> Bool { videoExtensions.contains(ext.lowercased()) }

    /// Only the ffmpeg bundled in Contents/Helpers (built by scripts/build-ffmpeg.sh).
    public static var ffmpeg: String? {
        if let t = testFFmpeg { return t }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ffmpeg").path
        return FileManager.default.isExecutableFile(atPath: bundled) ? bundled : nil
    }

    /// Tests: the ffmpeg to use, and where streams go (instead of the user's Caches folder).
    nonisolated(unsafe) static var testFFmpeg: String?
    nonisolated(unsafe) static var testRoot: URL?

    /// How long to wait for the first HLS segment, and how often to look.
    private static let startupTimeout: TimeInterval = 10
    private static let pollInterval: useconds_t = 50_000
    private static let probeTimeout: TimeInterval = 10
    private static let playlistName = "index.m3u8"

    private var session: StreamSession?
    /// Bumped on every request/stop; background work for an older token gives up. Read off the main thread.
    private let tokenLock = NSLock()
    private var _token = 0
    private var token: Int {
        get { tokenLock.lock(); defer { tokenLock.unlock() }; return _token }
        set { tokenLock.lock(); _token = newValue; tokenLock.unlock() }
    }
    let server = LocalFileServer()

    /// Shared by every running Dolphin (a second window process, test instances): each keeps its streams
    /// in a folder named after its process id, so one instance never removes another one's stream.
    private static var sharedRoot: URL {
        if let t = testRoot { return t }
        return Settings.cachesFolder.appendingPathComponent("video-preview")
    }

    private var root: URL {
        let u = Self.sharedRoot.appendingPathComponent(String(getpid()))
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// The length of the file being streamed (a stream that is still being converted doesn't know it yet).
    public private(set) var streamDuration: Double?

    /// Who asked for the current stream: only they stop it (one window's panel mustn't end another's video).
    private weak var owner: AnyObject?

    /// Where AVFoundation is asked whether a file plays: not on the shared cooperative threads, which a busy process
    /// can keep occupied (a preview then waited 49s to start in a loaded test run).
    private static let loader = QueueTaskExecutor(label: "app.porpoise.video-load", qos: .userInitiated)

    public struct MediaEffects {
        let beforeRead: (String) -> Void
        let perform: (String, URL) -> Bool
        public init(beforeRead: @escaping (String) -> Void, perform: @escaping (String, URL) -> Bool) {
            self.beforeRead = beforeRead
            self.perform = perform
        }
    }

    public var mediaEffects: MediaEffects?

    /// Calls back on the main thread with a URL AVPlayer can play, or nil.
    public func playableURL(for url: URL, owner: AnyObject, done: @escaping (URL?) -> Void) {
        self.owner = owner
        token += 1
        let my = token, effects = mediaEffects
        guard let generation = FileOperationsController.shareReadGeneration(url) else { done(nil); return }
        func allowed(_ step: String) -> Bool {
            effects?.beforeRead(step)
            return self.token == my && FileOperationsController.shareReadGeneration(url) == generation
        }
        func finish(_ output: URL?) {
            guard self.token == my else { return }
            guard let output, allowed("player"), effects?.perform("player", url) != false else { done(nil); return }
            done(output)
        }
        Task(executorPreference: Self.loader) {
            guard allowed("asset") else { await MainActor.run { finish(nil) }; return }
            let asset = effects == nil ? AVURLAsset(url: url) : nil
            let playable: Bool
            if let asset { playable = (try? await asset.load(.isPlayable)) ?? false } else { playable = effects?.perform("asset", url) == true }
            guard allowed("tracks") else { await MainActor.run { finish(nil) }; return }
            let hasTracks: Bool
            if let asset {
                hasTracks = !((try? await asset.load(.tracks)) ?? []).isEmpty
            } else {
                hasTracks = effects?.perform("tracks", url) == true
            }
            await MainActor.run {
                guard my == self.token else { return }
                if playable && hasTracks { finish(url); return }
                self.startStream(url, token: my, effects: effects, allowed: allowed, done: finish)
            }
        }
    }

    /// Stops the stream `owner` asked for (nothing if another panel has started one since).
    public func stop(for owner: AnyObject) {
        guard owner === self.owner else { return }
        stop()
    }

    /// Stops the current stream; its folder is removed once ffmpeg has exited (it may still be writing).
    public func stop() {
        token += 1
        session?.stop()
        session = nil
    }

    /// Removes this instance's streams and leftovers of instances that are no longer running (folders
    /// of live processes stay; older layouts without a process folder are removed too).
    public func cleanUp() {
        stop()
        let fm = FileManager.default
        let me = getpid()
        for name in (try? fm.contentsOfDirectory(atPath: Self.sharedRoot.path)) ?? [] {
            if let pid = pid_t(name), pid != me, kill(pid, 0) == 0 || errno == EPERM { continue }
            try? fm.removeItem(at: Self.sharedRoot.appendingPathComponent(name))
        }
    }

    private func startStream(_ url: URL, token my: Int, effects: MediaEffects?, allowed: @escaping (String) -> Bool, done: @escaping (URL?) -> Void) {
        guard let ffmpeg = effects == nil ? Self.ffmpeg : "", url.isFileURL else { done(nil); return }
        stop()
        token = my
        let dir = effects == nil ? root.appendingPathComponent(UUID().uuidString) : url
        if effects == nil { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let session = effects == nil ? StreamSession(dir: dir) : nil
        self.session = session
        streamDuration = nil
        // Probing and waiting for ffmpeg's first part block a thread for seconds: on a queue of its own, which always
        // gets one (the shared pool may have none to give while every core is busy).
        DispatchQueue(label: "app.porpoise.video-start", qos: .userInitiated).async {
            guard allowed("probe") else { DispatchQueue.main.async { done(nil) }; return }
            let info: (codecs: (video: String, audio: String), duration: Double?)
            if let effects {
                info = (effects.perform("probe", url) ? ("h264", "aac") : ("", ""), nil)
            } else {
                info = Self.probe(url)
            }
            let playlist = dir.appendingPathComponent(Self.playlistName)
            /// Runs ffmpeg; true once the stream has its first part.
            func run(_ codecs: (video: String, audio: String), step: String) -> Bool {
                guard allowed(step) else { return false }
                if let effects { return effects.perform(step, url) }
                guard let session else { return false }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
                p.arguments = Self.sandboxArguments(
                    executable: ffmpeg, input: url, output: dir,
                    arguments: Self.streamArguments(
                        input: URL(fileURLWithPath: FilePath.canonical(url.path)), codecs: codecs,
                        output: URL(fileURLWithPath: FilePath.canonical(playlist.path))))
                p.standardInput = FileHandle.nullDevice
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { return false }
                // Stopped meanwhile: the session has ended this ffmpeg.
                guard session.attach(p) else { return false }
                if self.waitForFirstSegment(playlist, process: p, token: my) { return true }
                // Too slow or failed: this ffmpeg must not keep writing into the folder the retry reuses.
                session.detach(p)
                StreamSession.end(p)
                return false
            }
            var ok = run(info.codecs, step: "convert")
            // Copying the streams as they are can fail (H.264 in AVI, odd AAC): convert them instead.
            if !ok, my == self.token, info.codecs != ("", "") {
                if effects == nil {
                    try? FileManager.default.removeItem(at: dir)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                ok = run(("", ""), step: "retry")
            }
            DispatchQueue.main.async {
                guard my == self.token else { return }
                if effects != nil { done(ok ? url : nil); return }
                self.streamDuration = info.duration
                guard ok, let base = self.server.start(root: self.root) else { done(nil); return }
                done(base.appendingPathComponent(dir.lastPathComponent).appendingPathComponent(Self.playlistName))
            }
        }
    }

    /// Ready once the playlist lists its first segment (or ffmpeg ended with a playlist written).
    private func waitForFirstSegment(_ playlist: URL, process p: Process, token my: Int) -> Bool {
        let deadline = Date().addingTimeInterval(Self.startupTimeout)
        while Date() < deadline, my == token {
            if let s = try? String(contentsOf: playlist, encoding: .utf8), s.contains(".m4s") { return true }
            if !p.isRunning { break }
            usleep(Self.pollInterval)
        }
        return my == token && FileManager.default.fileExists(atPath: playlist.path)
    }

    /// Copy H.264/HEVC and AAC as they are; otherwise prefer hardware, allowing VideoToolbox's software encoder
    /// when hardware is unavailable (virtual machines) or busy. Both run inside the same sandbox.
    /// The input is given as "file:" so a name that looks like a protocol ("concat:…") is read literally.
    static func streamArguments(input: URL, codecs: (video: String, audio: String), output: URL) -> [String] {
        var args = [
            "-hide_banner", "-loglevel", "error", "-nostdin", "-i", "file:" + input.path,
            "-map", "0:v:0?", "-map", "0:a:0?", "-sn", "-dn",
        ]
        switch codecs.video {
        case "h264": args += ["-c:v", "copy"]
        case "hevc": args += ["-c:v", "copy", "-tag:v", "hvc1"]
        default: args += ["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", "8M", "-pix_fmt", "yuv420p", "-vf", "scale='min(1920,iw)':-2"]
        }
        args += codecs.audio == "aac" ? ["-c:a", "copy"] : ["-c:a", "aac_at", "-b:a", "192k", "-ac", "2"]
        args += [
            "-f", "hls", "-hls_time", "4", "-hls_list_size", "0", "-hls_playlist_type", "event",
            "-hls_segment_type", "fmp4", "-hls_flags", "independent_segments", output.path,
        ]
        return args
    }

    /// Codecs and length, from ffmpeg's description of the file.
    /// Streams are only copied out of containers that carry what the copy needs (MKV/WebM, MP4/MOV); from AVI, MPEG,
    /// FLV and the like the copy can't be played, so their streams are converted (the codecs come back empty).
    static func probe(_ url: URL) -> (codecs: (video: String, audio: String), duration: Double?) {
        guard let ff = ffmpeg,
            let r = try? Shell.run(
                "/usr/bin/sandbox-exec",
                sandboxArguments(
                    executable: ff, input: url, output: nil,
                    arguments: ["-hide_banner", "-nostdin", "-i", "file:" + FilePath.canonical(url.path)]),
                timeout: probeTimeout)
        else { return (("", ""), nil) }
        let copyable = parseContainer(r.err).contains { $0 == "matroska" || $0 == "webm" || $0 == "mov" || $0 == "mp4" }
        return (copyable ? parseCodecs(r.err) : ("", ""), parseDuration(r.err))
    }

    /// Paths are parameters, never interpolated into the profile's Scheme source. Probing has no writable folder.
    /// Apple media services and IOSurface support the hardware codecs; no network operation is allowed.
    static func sandboxArguments(executable: String, input: URL, output: URL?, arguments: [String]) -> [String] {
        var profile = """
            (version 1)
            (deny default)
            (allow process-exec (literal (param "EXECUTABLE")))
            (allow signal (target self))
            (allow sysctl-read)
            (allow mach-lookup (global-name-prefix "com.apple."))
            (allow iokit-open (iokit-user-client-class "IOSurfaceRootUserClient"))
            (allow file-read-metadata)
            (allow file-test-existence
                (path-ancestors (param "INPUT")) (path-ancestors (param "EXECUTABLE")))
            (allow file-read* (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share")
                (subpath "/Library/Apple") (literal "/dev/null") (literal "/dev/urandom")
                (literal "/") (literal (param "EXECUTABLE")) (literal (param "INPUT")))
            (allow file-write* (literal "/dev/null"))
            """
        #if PORPOISE_TEST_HOOKS
        // Script fixtures stand in for ffmpeg; production permits only the bundled executable.
        profile += "\n(allow process-exec file-read* (literal \"/bin/sh\") (literal \"/bin/bash\"))"
        #endif
        if output != nil {
            profile += "\n(allow file-read* file-write* (subpath (param \"OUTPUT\")))"
            profile += "\n(allow file-test-existence (path-ancestors (param \"OUTPUT\")))"
        }
        var args = [
            "-D", "EXECUTABLE=" + FilePath.canonical(executable),
            "-D", "INPUT=" + FilePath.canonical(input.path),
        ]
        if let output { args += ["-D", "OUTPUT=" + FilePath.canonical(output.path)] }
        return args + ["-p", profile, FilePath.canonical(executable)] + arguments
    }

    /// "Input #0, matroska,webm, from …" → ["matroska", "webm"].
    static func parseContainer(_ text: String) -> [String] {
        guard let r = text.range(of: "Input #0, ") else { return [] }
        return text[r.upperBound...].prefix { $0 != " " }.split(separator: ",").map(String.init)
    }

    /// "Duration: 00:34:40.56," → seconds.
    static func parseDuration(_ text: String) -> Double? {
        guard let r = text.range(of: "Duration: ") else { return nil }
        let parts = text[r.upperBound...].prefix { $0 != "," }.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    static func parseCodecs(_ text: String) -> (video: String, audio: String) {
        var v = "", a = ""
        for line in text.split(separator: "\n") where line.contains("Stream #") {
            for (kind, isVideo) in [("Video: ", true), ("Audio: ", false)] {
                guard let r = line.range(of: kind) else { continue }
                let name = line[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                if isVideo, v.isEmpty, !line.contains("attached pic") { v = String(name) }
                if !isVideo, a.isEmpty { a = String(name) }
            }
        }
        return (v, a)
    }
}

/// One stream: its folder and the ffmpeg writing into it. Stopping ends ffmpeg (killed when SIGTERM isn't enough)
/// and removes the folder once nothing writes into it any more, whichever comes first: the stop, or ffmpeg being
/// started (ffmpeg would otherwise write the folder back after it was removed).
final class StreamSession: @unchecked Sendable {
    let dir: URL
    private let lock = NSLock()
    private var process: Process?
    private var stopped = false
    /// How long ffmpeg may take to stop before it's killed.
    private static let stopGrace: TimeInterval = 3

    init(dir: URL) { self.dir = dir }

    /// The ffmpeg now writing into the folder; false (and it's ended) when the session has been stopped.
    func attach(_ p: Process) -> Bool {
        let wasStopped = lock.withLock {
            if !stopped { process = p }
            return stopped
        }
        if wasStopped { end(p) }
        return !wasStopped
    }

    /// The caller ends `p` itself (to start another one).
    func detach(_ p: Process) { lock.withLock { if process === p { process = nil } } }

    func stop() {
        let p: Process? = lock.withLock {
            stopped = true
            defer { process = nil }
            return process
        }
        end(p)
    }

    /// Ends `p` (if any) and then removes the folder, on a queue of its own (a global one may get no thread).
    private func end(_ p: Process?) {
        let dir = dir
        DispatchQueue(label: "app.porpoise.video-stop", qos: .utility).async {
            if let p { Self.end(p) }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Ends ffmpeg: it finishes the segment it's writing on SIGTERM; one that hasn't stopped by then is killed. No
    /// unbounded `waitUntilExit()`: Foundation can notice an exit long after it happened, and a killed process
    /// writes nothing more anyway.
    static func end(_ p: Process) {
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(stopGrace)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}

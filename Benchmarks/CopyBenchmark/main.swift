import CryptoKit
import Darwin
import Foundation
import PorpoiseFileSystem

/// End-to-end FileJob elapsed time, excluding construction of the selection, fixtures and verification.
/// This is a cache-warm local comparison. The no-clone runs don't model a physical external disk.
private let options = Set(CommandLine.arguments.dropFirst(3))
private let fm = FileManager.default
private let marker = "com.porpoise.copy-benchmark"
private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func directory(_ root: URL, _ name: String) throws -> URL {
    let url = root.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

private struct Entry: Equatable {
    let mode: mode_t
    let modified: Int
    let digest: SHA256.Digest?
    let attribute: Data?

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw Failure("Cannot inspect fixture") }
        mode = info.st_mode
        guard mode & S_IFMT == S_IFREG || mode & S_IFMT == S_IFDIR else { throw Failure("Unexpected file type") }
        modified = info.st_mtimespec.tv_sec
        if mode & S_IFMT == S_IFDIR {
            digest = nil
        } else if info.st_size <= 8 << 20 {
            digest = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
        } else {
            // Keep verification memory bounded even if an input can't be memory-mapped.
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            while let block = try autoreleasepool(invoking: { try file.read(upToCount: 2 << 20) }), !block.isEmpty {
                hash.update(data: block)
            }
            digest = hash.finalize()
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = getxattr(url.path, marker, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        guard count >= 0 || errno == ENOATTR else { throw Failure("Cannot read fixture attribute") }
        attribute = count < 0 ? nil : Data(bytes.prefix(count))
    }
}

private func snapshot(_ root: URL, ignoreFinderState: Bool = false) throws -> [String: Entry] {
    var entries: [String: Entry] = [:]
    func walk(_ parent: URL, prefix: String) throws {
        for child in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            if ignoreFinderState && child.lastPathComponent == ".DS_Store" { continue }
            let key = prefix + child.lastPathComponent
            let entry = try autoreleasepool { try Entry(child) }
            entries[key] = entry
            if entry.digest == nil { try walk(child, prefix: key + "/") }
        }
    }
    try walk(root, prefix: "")
    return entries
}

// Distinct markers catch swapped files and out-of-order writes across 64 KiB boundaries.
private func writeFixture(_ path: String, index: Int, bytes: Int) throws {
    let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure("Cannot create fixture") }
    defer { close(fd) }
    var block = Data(repeating: UInt8(index % 251 + 1), count: min(2 << 20, bytes))
    for base in stride(from: 0, to: bytes, by: block.count) {
        let length = min(block.count, bytes - base)
        for offset in stride(from: 0, to: length, by: 64 << 10) {
            var tag = (UInt64(index) << 32 | UInt64(base + offset)).littleEndian
            withUnsafeBytes(of: &tag) { block.replaceSubrange(offset..<(offset + 8), with: $0) }
        }
        try block.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var written = 0
            while written < length {
                let n = write(fd, buffer.baseAddress! + written, length - written)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure("Cannot write fixture") }
                written += n
            }
        }
    }
}

private func populate(_ root: URL, count: Int, bytes: Int) throws {
    for index in 0..<count {
        let path = root.appendingPathComponent("item-\(index).bin").path
        try writeFixture(path, index: index, bytes: bytes)
        if index % 20 == 0 {
            let value = Array("tag-\(index)".utf8)
            guard setxattr(path, marker, value, value.count, 0, XATTR_NOFOLLOW) == 0 else { throw Failure("Cannot set fixture attribute") }
        }
        try fm.setAttributes(
            [
                .posixPermissions: index.isMultiple(of: 3) ? 0o600 : 0o644,
                .modificationDate: Date(timeIntervalSince1970: 1_600_000_000 + Double(index)),
            ], ofItemAtPath: path)
    }
}

private enum Engine: String {
    case porpoise, copyfile, finder, cp, fcp, serial, pipeline
}

private func operation(_ engine: Engine, _ src: URL, _ items: [URL], _ out: URL, _ clone: Bool) throws -> () throws -> Void {
    switch engine {
    case .porpoise, .serial, .pipeline:
        return {
            let job = FileJob(kind: .copy, sources: items, destinationFolder: out)
            job.allowsClone = clone
            #if COPY_PIPELINE_BENCHMARK
            if engine == .serial || engine == .pipeline {
                job.parallelLimit = 1
                job.pipelineOverride = engine == .pipeline
            }
            #endif
            guard try job.run() != nil, job.errors.isEmpty, job.results.count == items.count else {
                throw Failure("FileJob did not copy every selected entry")
            }
        }
    case .copyfile:
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW_SRC | COPYFILE_RECURSIVE | COPYFILE_EXCL | (clone ? COPYFILE_CLONE : 0))
        return {
            for item in items {
                guard copyfile(item.path, out.appendingPathComponent(item.lastPathComponent).path, nil, flags) == 0 else {
                    throw Failure("copyfile failed with errno \(errno)")
                }
            }
        }
    case .cp, .fcp:
        let executable = engine == .cp ? "/bin/cp" : ProcessInfo.processInfo.environment["PORPOISE_BENCHMARK_FCP"]
        guard clone, let executable, executable.hasPrefix("/"), fm.isExecutableFile(atPath: executable) else {
            throw Failure("Missing executable for \(engine)")
        }
        // Foundation Process caps arguments at 4096 even when ARG_MAX allows
        // all 10k names. Use one direct exec with no shell or process-wide chdir.
        let prefix = fm.currentDirectoryPath + "/"
        guard src.path.hasPrefix(prefix) else { throw Failure("Expected generated input directory") }
        let paths = items.map { "./" + String($0.path.dropFirst(prefix.count)) }
        let arguments = [executable] + (engine == .cp ? ["-cRp"] : []) + paths + [out.path]
        return {
            var argv = arguments.map { strdup($0) }
            defer { for pointer in argv { free(pointer) } }
            guard !argv.contains(where: { $0 == nil }) else { throw Failure("Cannot allocate arguments") }
            argv.append(nil)
            var pid: pid_t = 0
            let error = posix_spawn(&pid, executable, nil, nil, &argv, environ)
            guard error == 0 else { throw Failure("Cannot launch \(engine), errno \(error)") }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 {
                if errno != EINTR { throw Failure("Cannot wait for \(engine)") }
            }
            guard status == 0 else { throw Failure("\(engine) exited with status \(status)") }
        }
    case .finder:
        // Only generated directories with fixed ASCII paths. Never inspect Finder windows,
        // select unrelated files, alter preferences or target an existing destination.
        guard clone,
            [src, out].allSatisfy({
                $0.path.range(of: #"^/private/tmp/porpoise-copy\.[A-Za-z0-9]+/[A-Za-z0-9/-]+$"#, options: .regularExpression) != nil
            })
        else { throw Failure("Finder is restricted to synthetic fixtures") }
        let source = """
            set src to (POSIX file "\(src.path)") as alias
            set dst to (POSIX file "\(out.path)") as alias
            with timeout of 600 seconds
                tell application "Finder" to duplicate every item of src to dst
                return true
            end timeout
            """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source), script.compileAndReturnError(&error) else {
            throw Failure("Cannot compile Finder operation")
        }
        return {
            // Includes Finder Apple Event and selection overhead. No UI scripting or clipboard.
            _ = script.executeAndReturnError(&error)
            if let error {
                let code = error[NSAppleScript.errorNumber] as? Int ?? 0
                throw Failure("Finder copy failed (Apple event error \(code))")
            }
        }
    }
}

// Measure end-to-end file sync separately. This includes opening the published files. It
// doesn't imply power-loss durability of the enclosing directories or the storage device.
private func synchronize(_ files: [URL]) throws {
    for file in files {
        let fd = open(file.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("Cannot open output for sync") }
        defer { close(fd) }
        while fsync(fd) != 0 {
            if errno != EINTR { throw Failure("Cannot synchronize output") }
        }
    }
}

private func summary(_ samples: [Double], prefix: String = "") -> String {
    let sorted = samples.sorted()
    let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    let raw = samples.map { String(format: "%.3f", $0) }.joined(separator: ",")
    return "\(prefix)median_ms=\(String(format: "%.3f", median)) \(prefix)trials_ms=\(raw)"
}

private func measure(_ name: String, _ src: URL, _ root: URL, rounds: Int, finder: Bool, large: Bool = false) throws {
    let items = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
    let expected = try snapshot(src)
    for clone in [true, false] where clone || !options.contains("--clone-only") {
        var engines: [Engine] = [.porpoise, .copyfile]
        if clone {
            if finder { engines.append(.finder) }
            if options.contains("--cp") { engines.append(.cp) }
            if options.contains("--fcp") { engines.append(.fcp) }
        } else if large && options.contains("--pipeline") {
            #if COPY_PIPELINE_BENCHMARK
            engines += [.serial, .pipeline]
            #else
            throw Failure("Build with scripts/benchmark-copy.sh --pipeline")
            #endif
        }
        var samples: [Engine: [Double]] = [:]
        var synced: [Engine: [Double]] = [:]
        var mismatch = Set<Engine>()
        for round in 0..<rounds {
            for i in engines.indices {
                let engine = engines[(i + round) % engines.count]
                try autoreleasepool {
                    let out = try directory(root, UUID().uuidString)
                    let execute = try operation(engine, src, items, out, clone)
                    let toSync =
                        large || options.contains("--sync")
                        ? expected.compactMap { key, item in item.digest == nil ? nil : out.appendingPathComponent(key, isDirectory: false) } : []
                    let start = DispatchTime.now()
                    try execute()
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
                    if !toSync.isEmpty {
                        try synchronize(toSync)
                        synced[engine, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
                    }
                    let actual = try snapshot(out, ignoreFinderState: engine == .finder)
                    if (engine == .cp || engine == .fcp) && actual != expected && actual.keys == expected.keys
                        && actual.allSatisfy({ key, item in item.digest == expected[key]?.digest })
                    {
                        // Different metadata guarantees make this a contents-only comparison.
                        mismatch.insert(engine)
                    } else if actual != expected {
                        let key = Set(actual.keys).union(expected.keys).first { actual[$0] != expected[$0] }!
                        throw Failure("\(engine) \(name) verification failed for \(key)")
                    }
                    samples[engine, default: []].append(ms)
                    try fm.removeItem(at: out)
                }
            }
        }
        guard try snapshot(src, ignoreFinderState: finder) == expected else { throw Failure("Source changed during \(name)") }
        for engine in engines {
            let metadata = mismatch.contains(engine) ? "mismatch" : "verified"
            let sync = synced[engine].map { " " + summary($0, prefix: "through_fsync_") } ?? ""
            print(
                "workload=\(name) clone=\(clone ? "allowed" : "off") engine=\(engine.rawValue) \(summary(samples[engine]!))\(sync) metadata=\(metadata)"
            )
        }
        fflush(stdout)
    }
}

private func run() throws {
    let args = CommandLine.arguments
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
    guard args.count >= 3, ["standard", "small", "large", "all"].contains(args[2]), let rounds = Int(args[1]), (1...20).contains(rounds),
        root.path.range(of: #"^/private/tmp/porpoise-copy\.[A-Za-z0-9]+$"#, options: .regularExpression) != nil
    else { throw Failure("Run scripts/benchmark-copy.sh from the repository") }
    let finder = options.contains("--finder")
    if finder {
        // Keep the first Automation prompt and Finder launch outside of the samples.
        let warmup = try directory(root, "warmup")
        try populate(warmup, count: 1, bytes: 4096)
        let out = try directory(root, "warmup-out")
        try operation(.finder, warmup, [], out, true)()
        guard try snapshot(warmup, ignoreFinderState: true) == snapshot(out, ignoreFinderState: true) else {
            throw Failure("Finder warmup verification failed")
        }
    }
    let suite = args[2]
    if suite == "large" || suite == "all" {
        for (name, count) in [("2GiB", 1), ("4x512MiB", 4)] {
            let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
            guard capacity > 6 << 30 else { throw Failure("Large benchmark needs 6 GiB free") }
            let source = try directory(root, name)
            try populate(source, count: count, bytes: (2 << 30) / count)
            try measure(name, source, root, rounds: rounds, finder: finder, large: true)
            try fm.removeItem(at: source)
        }
    }
    if suite == "small" || suite == "all" {
        let folder = try directory(root, "many")
        let small = try directory(folder, "tiny")
        try populate(small, count: 10_000, bytes: 4096)
        try measure("folder-10000", folder, root, rounds: rounds, finder: finder)
        try measure("selection-10000", small, root, rounds: rounds, finder: finder)
        try fm.removeItem(at: folder)
    }
    guard suite == "standard" || suite == "all" else { return }
    let folder = try directory(root, "folder")
    let everyday = try directory(root, "everyday")
    try populate(everyday, count: 32, bytes: 4096)
    try measure("selection-32", everyday, root, rounds: rounds, finder: finder)
    let small = try directory(folder, "small")
    try populate(small, count: 1000, bytes: 4096)
    let tree = try directory(root, "tree")
    let nested = try directory(tree, "nested")
    for group in 0..<10 {
        let level = try directory(nested, "group-\(group)")
        for child in 0..<5 { try populate(directory(level, "sub-\(child)"), count: 20, bytes: 4096) }
    }
    let large = try directory(root, "large")
    try populate(large, count: 1, bytes: 128 << 20)
    let mixed = try directory(root, "mixed")
    try populate(directory(mixed, "tiny"), count: 128, bytes: 4096)
    try populate(directory(mixed, "medium"), count: 4, bytes: 1 << 20)
    try populate(mixed, count: 2, bytes: 16 << 20)
    for (name, src) in [("folder-1000", folder), ("nested-1000", tree), ("128MiB", large), ("mixed", mixed), ("selection-1000", small)] {
        try measure(name, src, root, rounds: rounds, finder: finder)
    }
}

do {
    try run()
} catch {
    fputs("Copy benchmark failed: \(error)\n", stderr)
    exit(1)
}

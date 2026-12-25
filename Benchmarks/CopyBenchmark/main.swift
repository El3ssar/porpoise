import CryptoKit
import Darwin
import Foundation
import PorpoiseFileSystem

/// End-to-end FileJob elapsed time, excluding construction of the selection, fixtures and verification.
/// This is a cache-warm local comparison. The no-clone runs don't model a physical external disk.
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
        digest = mode & S_IFMT == S_IFDIR ? nil : SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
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

// Fixed, nonzero blocks. Vary the first bytes of each file to detect swapped files.
private func populate(_ root: URL, count: Int, bytes: Int) throws {
    for index in 0..<count {
        let path = root.appendingPathComponent("item-\(index).bin").path
        var data = Data(repeating: UInt8(index % 251 + 1), count: bytes)
        withUnsafeBytes(of: UInt64(index).littleEndian) { data.replaceSubrange(0..<8, with: $0) }
        guard fm.createFile(atPath: path, contents: data) else { throw Failure("Cannot create fixture") }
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
    case porpoise, copyfile, finder
}

private func operation(_ engine: Engine, _ src: URL, _ items: [URL], _ out: URL, _ clone: Bool) throws -> () throws -> Void {
    switch engine {
    case .porpoise:
        return {
            let job = FileJob(kind: .copy, sources: items, destinationFolder: out)
            job.allowsClone = clone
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

private func measure(_ name: String, _ src: URL, _ root: URL, rounds: Int, finder: Bool) throws {
    let items = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
    let expected = try snapshot(src)
    for clone in [true, false] {
        let engines: [Engine] = finder && clone ? [.porpoise, .copyfile, .finder] : [.porpoise, .copyfile]
        var samples: [Engine: [Double]] = [:]
        for round in 0..<rounds {
            for i in engines.indices {
                let engine = engines[(i + round) % engines.count]
                try autoreleasepool {
                    let out = try directory(root, UUID().uuidString)
                    let execute = try operation(engine, src, items, out, clone)
                    let start = DispatchTime.now()
                    try execute()
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
                    let actual = try snapshot(out, ignoreFinderState: engine == .finder)
                    guard actual == expected else {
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
            let values = samples[engine]!.sorted()
            let median = (values[(rounds - 1) / 2] + values[rounds / 2]) / 2
            let raw = samples[engine]!.map { String(format: "%.3f", $0) }.joined(separator: ",")
            print(
                "workload=\(name) clone=\(clone ? "allowed" : "off") engine=\(engine.rawValue) median_ms=\(String(format: "%.3f", median)) trials_ms=\(raw)"
            )
        }
        fflush(stdout)
    }
}

private func run() throws {
    let args = CommandLine.arguments
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
    guard args.count == 3, let rounds = Int(args[1]), (1...20).contains(rounds),
        root.path.range(of: #"^/private/tmp/porpoise-copy\.[A-Za-z0-9]+$"#, options: .regularExpression) != nil
    else { throw Failure("Run scripts/benchmark-copy.sh from the repository") }
    let finder = args[2] == "1"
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
    let folder = try directory(root, "folder")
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

import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem

extension RemoteTransferJob {
    static let androidLargeFile: Int64 = 8 << 20

    private func pullOptions(for phone: ADBProvider, file: URL) -> [String] {
        // Recompressing media and archives spends CPU for essentially no wire savings.
        switch file.pathExtension.lowercased() {
        case "zip", "7z", "rar", "gz", "xz", "zst", "jpg", "jpeg", "heic", "webp", "png",
            "mp4", "m4v", "mov", "mkv", "webm", "mp3", "m4a", "flac", "apk":
            return []
        default: break
        }
        if let options = androidPullOptions[phone.serial] { return options }
        let options = phone.pullOptions()
        androidPullOptions[phone.serial] = options
        return options
    }

    /// The caller owns a fresh private attempt directory. A short download must
    /// never reach the exclusive rename or replacement path.
    func downloadAndroidFile(_ source: URL, phone: ADBProvider, into attempt: URL, size: Int64) throws -> URL {
        try RemoteFS.checkName(source.exactFileName)
        try phone.stageFiles([source], into: attempt, pullOptions: pullOptions(for: phone, file: source))
        let staged = attempt.appendingPathComponent(source.exactFileName)
        guard Self.regularFile(staged, size: size) else {
            throw RemoteError.failed("The Android file changed or did not download completely.")
        }
        return staged
    }

    /// Two independent adb sync streams keep the USB link busy. Join both
    /// before touching the job, committing either file, or cleaning up staging.
    private func stageAndroidPair(_ sources: [URL], into stage: URL, phone: ADBProvider) throws {
        let options = sources.map { stage.isFileURL ? pullOptions(for: phone, file: $0) : [] }
        let transport = Shell.currentTransferControl
        let lock = NSLock()
        var failure: Error?
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            do {
                let work = { try phone.stageFiles([sources[index]], into: stage, pullOptions: options[index]) }
                if let transport { try Shell.withTransferControl(transport, work) } else { try work() }
            } catch { lock.withLock { failure = failure ?? error } }
        }
        if let failure { throw failure }
    }

    func prefetchAndroidFolders(_ entries: ArraySlice<FileItem>, in parent: URL) throws {
        guard parent.scheme == "adb", kind == .copy, shareCheck == nil, control.policy.exclusions.isEmpty,
            let phone = RemoteFS.provider(for: parent) as? ADBProvider
        else { return }
        try control.checkpoint()
        // Bound lookahead so a wide tree still reports progress during inventory.
        var group: [URL] = []
        for entry in entries.prefix(128) where entry.isDirectory && !entry.isSymlink && listings[entry.url] == nil {
            group.append(entry.url)
            if group.count == 16 { break }
        }
        guard group.count > 1, let replies = try? phone.listSiblings(group) else { return }
        for (url, items) in zip(group, replies) {
            listings[url] = items
            listingIndices[url] = Dictionary(items.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Lost acknowledgements may mean other files in the same command have
    /// already landed. Never replay those items in this job or offer an unsafe retry.
    private func commitAndroid<T>(_ sources: [URL], _ body: () throws -> T) throws -> T {
        do { return try Shell.withoutTransferControl(body) } catch {
            publicationUncertain = true
            uncertainAndroidSources.formUnion(sources)
            throw error
        }
    }

    /// For an absent leaf folder we can publish all of its contents with one
    /// no-clobber rename. Only send individually inventoried regular files, never
    /// ask adb to walk a tree (it might follow links or include new children).
    func uploadAndroidFolder(_ source: URL, to target: URL, phone: ADBProvider) throws -> Bool {
        guard !androidBatchUnavailable, kind == .copy, source.isFileURL, shareCheck == nil,
            control.policy.bytesPerSecond == 0, control.policy.exclusions.isEmpty, cloudOperations.isEmpty,
            let files = listings[source], (1...32).contains(files.count), totals[source]?.files == files.count
        else { return false }
        var names = Set<String>()
        var remaining = Int64(8 << 20)
        for file in files {
            guard !file.isDirectory, !file.isSymlink, completed[file.url] == nil,
                FileName.isValid(file.name, for: .remote), file.name.utf8.elementsEqual(file.url.exactFileName.utf8),
                names.insert(file.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)).inserted,
                file.size >= 0, file.size <= remaining, Self.regularFile(file.url, size: file.size)
            else { return false }
            remaining -= file.size
        }
        let stage = target.deletingLastPathComponent().appendingPathComponent(".porpoise-transfer-" + UUID().uuidString)
        try control.checkpoint()
        try phone.createFolder(stage)
        var published = false
        defer { if !published { Shell.withoutTransferControl { try? phone.delete([stage]) } } }
        do { try phone.stageFiles(files.map(\.url), into: stage) } catch {
            try control.checkpoint()
            androidBatchUnavailable = true
            return false
        }
        try control.checkpoint()
        published = try commitAndroid([source]) { try phone.publishFolder(files, from: stage, to: target) }
        guard published else {
            androidBatchUnavailable = true
            if try phone.transferTargetExists(target) { throw RemoteError.exists(target.exactFileName) }
            return false
        }
        for file in files { completed[file.url] = target.appendingPathComponent(file.name) }
        completed[source] = target
        finishProgress(source, batchTransferred: true)
        return true
    }

    /// Return the published prefix. Ordinary transfer handles every remaining item,
    /// including conflicts, unsupported adb versions, failed staging and retries.
    func copyAndroidBatch(_ candidates: ArraySlice<URL>, into folder: URL, topLevel: Bool) throws -> Int {
        guard !androidBatchUnavailable, kind == .copy, candidates.count >= 2, let first = candidates.first,
            (first.scheme == "adb" && folder.isFileURL) || (first.isFileURL && folder.scheme == "adb"),
            shareCheck == nil, control.policy.bytesPerSecond == 0, control.policy.exclusions.isEmpty,
            cloudOperations.isEmpty, let phone = RemoteFS.provider(for: folder.isFileURL ? first : folder) as? ADBProvider
        else { return 0 }
        try control.checkpoint()
        var files: [FileItem] = []
        var names = Set<String>()
        let pair = (totals[first]?.bytes ?? 0) >= Self.androidLargeFile
        var remaining = pair ? Int64(512 << 20) : Self.androidLargeFile
        let parent = first.deletingLastPathComponent()
        for source in candidates.prefix(pair ? 2 : 32) {
            let name = source.exactFileName
            let target = folder.appendingPathComponent(name)
            guard source.deletingLastPathComponent() == parent, completed[source] == nil, !uncertainAndroidSources.contains(source),
                totals[source]?.files == 1, let incoming = try? item(source),
                !incoming.isDirectory, !incoming.isSymlink, incoming.name.utf8.elementsEqual(name.utf8),
                incoming.size >= (pair ? Self.androidLargeFile : 0), incoming.size <= remaining, incoming.size == totals[source]?.bytes,
                names.insert(name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)).inserted,
                FileName.isValid(name, for: .remote),
                !folder.isFileURL || RemoteParsing.localName(forRemote: name) == name,
                !source.isFileURL || Self.regularFile(source, size: incoming.size)
            else { break }
            do {
                guard try item(target) == nil else { break }
                try CopyNamePreflight.validateDestination(target, source: source)
            } catch { break }
            files.append(incoming)
            remaining -= incoming.size
        }
        guard files.count >= 2 else { return 0 }
        let sources = Array(candidates.prefix(files.count))
        let targets = files.map { folder.appendingPathComponent($0.name) }
        let stage = try stagingFolder(for: targets[0])
        let work = folder.isFileURL ? stage.appendingPathComponent(UUID().uuidString) : stage
        if folder.isFileURL { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false) }
        defer { if folder.isFileURL { try? FileManager.default.removeItem(at: work) } }
        if topLevel { publishIncoming(first, item: files[0], target: targets[0]) }
        defer { if topLevel { onIncoming(nil) } }
        progressLock.withLock { progress.currentName = first.exactFileName }
        do {
            if pair {
                try stageAndroidPair(sources, into: work, phone: phone)
            } else {
                try phone.stageFiles(sources, into: work)
            }
        } catch {
            try control.checkpoint()
            androidBatchUnavailable = true
            return 0
        }
        try control.checkpoint()
        var count = 0
        if folder.isFileURL {
            for i in files.indices {
                let staged = work.appendingPathComponent(files[i].name)
                guard Self.regularFile(staged, size: files[i].size) else { break }
                do {
                    try CopyNamePreflight.validateDestination(targets[i], source: sources[i])
                    try FilePublication.renameExclusively(staged, to: targets[i])
                } catch { break }
                count += 1
            }
        } else {
            count = try commitAndroid(sources) { try phone.publishFiles(files, from: stage) }
            if count == 0 { androidBatchUnavailable = true }
        }
        for i in 0..<count {
            completed[sources[i]] = targets[i]
            remember(files[i], at: targets[i])
            if topLevel { results.append(targets[i]) }
            finishProgress(sources[i], batchTransferred: true)
        }
        return count
    }

    private static func regularFile(_ url: URL, size: Int64) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size == size
    }
}

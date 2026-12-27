import AppKit
import Darwin
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices
import QuickLookThumbnailing

/// QuickLook previews (Dolphin's "Show Previews"), cached by path + modification date + size.
final class Thumbnails {
    static let shared = Thumbnails()
    var localRenderer: ((URL, @escaping (NSImage?) -> Void) -> Void)?
    var mediaRenderer: ((String, URL) -> Data)?
    var beforeMediaCheck: ((String, URL) -> Void)?
    var willStoreCollage: ((URL, NSImage) -> Void)?
    private var collageInputs: [String: [URL]] = [:]
    /// A result changed, including failure. Cache retention is discretionary; readers can still miss and retry.
    static let ready = Notification.Name("PorpoiseThumbnailReady")

    private let cache: NSCache<NSString, NSImage>
    private var failed = Set<String>()
    private var pending = Set<String>()
    private var retryAfter: [String: Date] = [:]
    /// Runs the work behind `pending`: bounded per kind, dropped or cancelled once no owner shows the item.
    let scheduler: ThumbnailWorkScheduler

    /// Previews are kept up to this many bytes of pixels (they go up to 1024 px, so a count alone isn't a bound).
    private static let cacheBytes = 256 << 20
    /// Bookkeeping sets are bounded too: a long session in big folders must not grow them forever.
    private static let maxRemembered = 20_000

    init(scheduler: ThumbnailWorkScheduler = ThumbnailWorkScheduler(), cache: NSCache<NSString, NSImage> = NSCache()) {
        self.scheduler = scheduler
        self.cache = cache
        cache.countLimit = 3000
        cache.totalCostLimit = Self.cacheBytes
        folderCache.totalCostLimit = Self.cacheBytes / 4
        folderLatest.totalCostLimit = Self.cacheBytes / 8
        NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
            self?.settingsChanged(key: n.object as? String)
        }
    }

    /// The settings a folder preview depends on (nil: several changed at once). Any other one, such as an icon size
    /// elsewhere, leaves the previews as they are instead of blinking them all back to plain folders.
    static let folderPreviewKeys: Set<String> = [
        "pvImages", "pvVideos", "pvDocs", "pvText", "pvFonts", "pvFolders", "pvMax", "pvRemote", "appearance", "appearancePreferences",
    ]

    func settingsChanged(key: String?) {
        if key.map(Self.folderPreviewKeys.contains) ?? true { resetFolderPreviews() }
    }

    private func store(_ img: NSImage, _ key: String) { cache.setObject(img, forKey: key as NSString, cost: Self.cost(of: img)) }

    private func remember(failed key: String) {
        if failed.count > Self.maxRemembered { failed.removeAll() }
        failed.insert(key)
    }

    /// Bytes of pixels an image holds (its largest representation).
    private static func cost(of img: NSImage) -> Int {
        let px = img.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        return max(1, (px > 0 ? px : Int(img.size.width * img.size.height)) * 4)
    }

    /// Previews are made in a few fixed sizes and scaled when drawn, so zooming reuses them instead of flickering.
    static let buckets: [CGFloat] = [32, 64, 128, 256, 512, 1024]
    static func bucket(_ s: CGFloat) -> CGFloat { buckets.first { $0 >= s } ?? 1024 }

    private func key(_ item: FileItem, _ size: CGFloat, epoch: UInt64? = nil) -> String {
        // The whole URL for remote items: the same path on two servers is two files.
        let epoch = epoch ?? FileOperationsController.shareReadGeneration(item.url) ?? UInt64.max
        return
            "\(epoch)|\(item.url.isFileURL ? item.url.path : item.url.absoluteString)|\(item.modificationDate?.timeIntervalSince1970 ?? 0)|\(Int(Self.bucket(size)))"
    }

    /// Presentation-only callers must never enqueue thumbnail work during a transfer.
    func cachedPreview(for item: FileItem, near size: CGFloat) -> NSImage? {
        guard Self.wantsPreview(item), let epoch = FileOperationsController.shareReadGeneration(item.url) else { return nil }
        return cache.object(forKey: key(item, size, epoch: epoch) as NSString) ?? anyCached(item, near: size)
    }

    /// Any already-made preview of the item (nearest size first), shown while the right size is generated.
    private func anyCached(_ item: FileItem, near size: CGFloat) -> NSImage? {
        let b = Self.bucket(size)
        let order = Self.buckets.sorted { abs($0 - b) < abs($1 - b) || (abs($0 - b) == abs($1 - b) && $0 > $1) }
        for s in order where s != b {
            if let img = cache.object(forKey: key(item, s) as NSString) { return img }
        }
        return nil
    }

    /// Whether Dolphin would try a preview for this item (images, video, PDFs, documents, text…).
    static func wantsPreview(_ item: FileItem) -> Bool {
        let s = Settings.shared
        if item.isBrowsableFolder || item.isApplication || item.isPackage { return false }
        if !item.url.isFileURL && !s.previewRemote { return false }
        // The size limit spares big documents and images; a local video frame costs the same at any file size,
        // a remote one means downloading the whole file.
        let isVideo = VideoPreview.isVideoExtension(item.fileExtension) || item.utType?.conforms(to: .movie) == true
        if !isVideo || !item.url.isFileURL, s.previewMaxSizeMiB > 0 && item.size > Int64(s.previewMaxSizeMiB) * 1024 * 1024 { return false }
        if VideoPreview.isVideoExtension(item.fileExtension) { return s.previewVideos }
        if item.url.scheme == "gdrive", item.contentType?.hasPrefix("com.google.apps.") == true { return s.previewDocuments }
        guard let t = item.utType else { return false }
        if t.conforms(to: .image) { return s.previewImages }
        if t.conforms(to: .movie) || t.conforms(to: .audiovisualContent) { return s.previewVideos }
        if t.conforms(to: .font) { return s.previewFonts }
        if t.conforms(to: .pdf) || t.conforms(to: .presentation) || t.conforms(to: .spreadsheet) || t.identifier.contains("document")
            || t.conforms(to: .rtf)
        {
            return s.previewDocuments
        }
        if t.conforms(to: .text) { return s.previewText }
        return t.conforms(to: .threeDContent) && s.previewDocuments
    }

    /// Folder preview (Settings › Previews › Folders): the folder icon with up to four previews of its files on top,
    /// like Dolphin's directory thumbnailer.
    private let folderCache = NSCache<NSString, NSImage>()
    private var folderNone = Set<String>()
    /// The last preview made of a folder version, at any size: shown while another size is being made.
    private let folderLatest = NSCache<NSString, NSImage>()
    /// Files a folder's preview is made from, per folder version: listing them is disk I/O, and drawing asks
    /// again on every repaint until all their previews are ready.
    private var folderCandidates: [String: [FileItem]] = [:]
    /// Folder versions whose candidates are being listed. Never while drawing: a folder can hold 100,000 files.
    private var folderScans = Set<String>()
    /// Bumped by `resetFolderPreviews()`: a listing started before is thrown away.
    private(set) var folderGeneration = 0
    private static let folderScanQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "porpoise.thumbnails.folders"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = 2
        return q
    }()

    func folderPreview(for item: FileItem, size: CGFloat, owner: ThumbnailOwner? = nil) -> NSImage? {
        guard Settings.shared.previewFolders, item.isBrowsableFolder, item.url.isFileURL, size >= 32 else { return nil }
        let size = Self.bucket(size)
        guard let epoch = FileOperationsController.shareReadGeneration(item.url) else { return nil }
        if let inputs = collageInputs[item.url.path], !inputs.allSatisfy({ FileOperationsController.allowsShareRead($0) }) { return nil }
        let version = "\(epoch)|\(item.url.path)|\(item.modificationDate?.timeIntervalSince1970 ?? 0)"
        let key = "\(version)|\(Int(size))"
        if let img = folderCache.object(forKey: key as NSString) { return img }
        if folderNone.contains(key) { return nil }
        // Still listing: the last preview made at another size meanwhile, else the plain folder.
        guard let candidates = folderPreviewCandidates(item, version: version, owner: owner) else {
            return folderLatest.object(forKey: version as NSString)
        }
        var thumbs: [NSImage] = []
        var waiting = false
        for c in candidates where thumbs.count < 4 {
            if let t = thumbnail(for: c, size: size / 2, exact: true, owner: owner, shownAs: item.url) {
                thumbs.append(t)
            } else if !hasFailed(c, size / 2) {
                waiting = true
            }
        }
        // Not all previews ready yet: keep showing the last one made at another size (no flicker while zooming).
        if thumbs.count < 4 && waiting { return folderLatest.object(forKey: version as NSString) }
        guard !thumbs.isEmpty else {
            if folderNone.count > Self.maxRemembered { folderNone.removeAll() }
            folderNone.insert(key)
            return nil
        }
        let base = Icons.shared.image(for: item, size: size)
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { r in
            base.draw(in: r)
            // The front face of the Tela folder: previews sit on it like photos in a folder.
            let inner = CGRect(x: r.width * 0.17, y: r.height * 0.34, width: r.width * 0.66, height: r.height * 0.5)
            let n = thumbs.count
            let cols = n == 1 ? 1 : 2, rows = n <= 2 ? 1 : 2
            let gap = max(1.5, size / 64)
            let cw = (inner.width - gap * CGFloat(cols - 1)) / CGFloat(cols), ch = (inner.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
            for (i, t) in thumbs.enumerated() {
                let cell = CGRect(
                    x: inner.minX + CGFloat(i % cols) * (cw + gap), y: inner.minY + CGFloat(i / cols) * (ch + gap), width: cw, height: ch)
                let radius = max(1.5, size / 48)
                NSGraphicsContext.saveGraphicsState()
                let sh = NSShadow(); sh.shadowBlurRadius = max(1, size / 64); sh.shadowOffset = NSSize(width: 0, height: -0.5)
                sh.shadowColor = NSColor.black.withAlphaComponent(0.35); sh.set()
                NSColor.white.withAlphaComponent(0.9).setFill()
                NSBezierPath(roundedRect: cell, xRadius: radius, yRadius: radius).fill()
                NSGraphicsContext.restoreGraphicsState()
                NSGraphicsContext.saveGraphicsState()
                let pic = cell.insetBy(dx: max(0.75, size / 128), dy: max(0.75, size / 128))
                NSBezierPath(roundedRect: pic, xRadius: radius * 0.7, yRadius: radius * 0.7).addClip()
                let ts = t.size, sc = max(pic.width / max(1, ts.width), pic.height / max(1, ts.height))
                let w = ts.width * sc, h = ts.height * sc
                t.draw(
                    in: CGRect(x: pic.midX - w / 2, y: pic.midY - h / 2, width: w, height: h), from: .zero, operation: .sourceOver,
                    fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            }
            return true
        }
        beforeMediaCheck?("folderPublish", item.url)
        let urls = candidates.map(\.url)
        guard FileOperationsController.shareReadGeneration(item.url) == epoch,
            urls.allSatisfy({ FileOperationsController.shareReadGeneration($0) == epoch })
        else { return nil }
        if epoch != 0 { collageInputs[item.url.path] = urls }
        willStoreCollage?(item.url, img)
        folderCache.setObject(img, forKey: key as NSString, cost: Self.cost(of: img))
        folderLatest.setObject(img, forKey: version as NSString, cost: Self.cost(of: img))
        return img
    }

    /// Up to 8 previewable files among the first 80 visible entries (in name order), cached per folder version.
    /// Nil while they are listed on a worker queue; `ready` is posted for the folder when they are known.
    private func folderPreviewCandidates(_ folder: FileItem, version: String, owner: ThumbnailOwner?) -> [FileItem]? {
        if let c = folderCandidates[version] { return c }
        let key = "folder-candidates|\(folderGeneration)|\(version)"
        let interest = ThumbnailWorkScheduler.Interest(owner: owner, url: folder.url)
        guard folderScans.insert(version).inserted else {
            scheduler.touch(key, interest: interest)
            return nil
        }
        let url = folder.url, generation = folderGeneration
        guard let epoch = FileOperationsController.shareReadGeneration(url) else {
            folderScans.remove(version)
            return nil
        }
        let barrier = beforeMediaCheck
        scheduler.submit(
            key, lane: .folder, interest: interest,
            body: { [weak self] job in
                let cancellation = ThumbnailWorkScheduler.Flag()
                job.onCancel { cancellation.set() }
                Self.folderScanQueue.addOperation { [weak self] in
                    var files: [FileItem] = []
                    var valid = true
                    func permit(_ stage: String, _ path: URL) -> Bool {
                        barrier?(stage, path)
                        guard !cancellation.isSet, FileOperationsController.shareReadGeneration(path) == epoch,
                            FileOperationsController.allowsShareRead(path, kind: stage)
                        else { valid = false; return false }
                        return true
                    }
                    if permit("folderOpen", url) {
                        let names = Self.firstNames(
                            in: url, count: 80, cancelled: { cancellation.isSet },
                            mayRead: { permit("folderEntry", url) })
                        for name in names {
                            let child = url.appendingPathComponent(name, isDirectory: false)
                            guard valid, permit("folderChild", child) else { break }
                            if let item = FileItem.load(child), !item.isDirectory { files.append(item) }
                        }
                    }
                    let completed = valid
                    DispatchQueue.main.async { [weak self] in
                        guard let self, generation == self.folderGeneration else { job.finish(); return }
                        self.folderScans.remove(version)
                        guard !job.isCancelled else {
                            self.finishCancelled(job)
                            return
                        }
                        defer { job.finish() }
                        guard completed else { return }
                        barrier?("folderCandidates", url)
                        guard FileOperationsController.shareReadGeneration(url) == epoch,
                            files.allSatisfy({ FileOperationsController.shareReadGeneration($0.url) == epoch })
                        else { return }
                        if self.folderCandidates.count > Self.maxRemembered / 10 { self.folderCandidates.removeAll() }
                        self.folderCandidates[version] = Array(files.filter(Self.wantsPreview).prefix(8))
                        NotificationCenter.default.post(name: Thumbnails.ready, object: url)
                    }
                }
            }, dropped: { [weak self] in self?.folderScans.remove(version) })
        return nil
    }

    /// Keeps alphabetical collage selection without allocating an entire directory listing. Each iteration
    /// checks owner cancellation; a stale share may finish its current syscall but no next entry is requested.
    static func firstNames(in folder: URL, count: Int, cancelled: () -> Bool = { false }, mayRead: () -> Bool = { true }) -> [String] {
        guard count > 0, !cancelled(), let directory = opendir(folder.path) else { return [] }
        defer { closedir(directory) }
        var first: [String] = []
        while !cancelled(), mayRead(), let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingUTF8: $0) }
            }
            guard let name, !name.hasPrefix(".") else { continue }
            if first.count == count {
                guard name.localizedStandardCompare(first[count - 1]) == .orderedAscending else { continue }
                first.removeLast()
            }
            var lo = 0, hi = first.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if first[mid].localizedStandardCompare(name) == .orderedAscending { lo = mid + 1 } else { hi = mid }
            }
            first.insert(name, at: lo)
        }
        return cancelled() ? [] : first
    }

    func hasFailed(_ item: FileItem, _ size: CGFloat) -> Bool { failed.contains(key(item, size)) }

    /// Previews asked for and not made yet (queued, running, or handed between steps).
    var outstanding: Int { pending.count }

    /// An owner can return while cancellation is still settling. Release the old key and lane before
    /// invalidating only its currently wanted targets, so even synchronous redraws can start fresh work.
    private func finishCancelled(_ job: ThumbnailWorkScheduler.Job) {
        pending.remove(job.key)
        job.finish()
        let wanted = job.wantedURLs
        for url in wanted { NotificationCenter.default.post(name: Thumbnails.ready, object: url) }
    }

    /// Settings changed: forget folder previews so they are rebuilt (or dropped).
    func resetFolderPreviews() {
        scheduler.cancel(keysWithPrefix: "folder-candidates|")
        collageInputs.removeAll()
        folderCache.removeAllObjects()
        folderLatest.removeAllObjects()
        folderNone = []
        folderCandidates = [:]
        folderScans = []
        folderGeneration += 1
    }

    /// A frame a few seconds in (or the first one for short clips), scaled to fit `size` pixels. ffmpeg is stopped
    /// once `isCancelled` says so.
    static func ffmpegFrame(
        _ url: URL, size: CGFloat, timeout: TimeInterval = 15, epoch: UInt64? = nil,
        isCancelled: @escaping () -> Bool = { false }
    ) -> NSImage? {
        guard let original = epoch ?? FileOperationsController.shareReadGeneration(url), let ff = VideoPreview.ffmpeg else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-frame-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: out) }
        let s = Int(size)
        let stale = { isCancelled() || FileOperationsController.shareReadGeneration(url) != original }
        let control = Shell.TransferControl(isPaused: { false }, isCancelled: stale)
        for start in ["3", "0"] {
            guard !stale() else { return nil }
            _ = try? Shell.withTransferControl(control) {
                guard !stale() else { throw CancellationError() }
                return try Shell.run(
                    ff,
                    [
                        "-hide_banner", "-loglevel", "error", "-nostdin", "-ss", start, "-i", "file:" + url.path, "-frames:v", "1",
                        "-vf", "scale='min(\(s),iw)':'min(\(s),ih)':force_original_aspect_ratio=decrease", "-y", out.path,
                    ], timeout: timeout)
            }
            if !stale(), let img = NSImage(contentsOf: out), !stale() { return img }
        }
        return nil
    }

    /// Returns a cached thumbnail, or nil and starts generating one (posting `ready` when done).
    /// `exact`: only the requested size (folder previews compose from these), no stand-in.
    /// `owner` draws it (at `shownAs`, the folder a folder preview is made for): the work is dropped or cancelled once
    /// it no longer shows the item. Without one it's wanted until done.
    func thumbnail(for item: FileItem, size: CGFloat, exact: Bool = false, owner: ThumbnailOwner? = nil, shownAs: URL? = nil) -> NSImage? {
        guard let epoch = FileOperationsController.shareReadGeneration(item.url) else { return nil }
        let k = key(item, size, epoch: epoch)
        if let img = cache.object(forKey: k as NSString) { return img }
        if let retry = retryAfter[k] {
            if retry > Date() { return nil }
            retryAfter[k] = nil
        }
        if failed.contains(k) { return nil }
        let interest = ThumbnailWorkScheduler.Interest(owner: owner, url: shownAs ?? item.url)
        if pending.contains(k) {
            scheduler.touch(k, interest: interest)
            return exact ? nil : anyCached(item, near: size)
        }
        pending.insert(k)
        let dropped = { [weak self] in _ = self?.pending.remove(k) }
        if item.url.isFileURL {
            scheduler.submit(
                k, lane: .preview, interest: interest,
                body: { [weak self] job in self?.generate(job, for: item, file: item.url, size: size, epoch: epoch) },
                dropped: dropped)
        } else {
            // A cloud service's thumbnail, or (Settings › Previews › remote files) a temporary copy of a server's file
            // for Quick Look.
            let remote = item.url
            scheduler.submit(
                k, lane: PreviewSource.isProgressive(remote) ? .cloud : .server, interest: interest,
                body: { [weak self] job in self?.fetch(job, for: item, size: size) }, dropped: dropped)
        }
        return exact ? nil : anyCached(item, near: size)
    }

    /// Fetches what a remote item's preview is made from, then makes it (or keeps the cloud's own thumbnail).
    private func fetch(_ job: ThumbnailWorkScheduler.Job, for item: FileItem, size: CGFloat) {
        let k = job.key, remote = item.url
        let task = Task { @MainActor [weak self] in
            let local = try? await PreviewSource.localFile(for: remote, thumbnail: true)
            guard let self, !job.isCancelled else {
                if let dir = local?.cleanup { try? FileManager.default.removeItem(at: dir) }
                if let self { self.finishCancelled(job) } else { job.finish() }
                return
            }
            if let local, local.cleanup == nil, let image = NSImage(contentsOf: local.file) {
                self.pending.remove(k)
                self.store(image, k)
                NotificationCenter.default.post(name: Thumbnails.ready, object: remote)
                job.finish()
            } else if let local {
                self.scheduler.hand(
                    job, to: .preview,
                    body: { [weak self] job in self?.generate(job, for: item, file: local.file, size: size, cleanup: local.cleanup) },
                    dropped: { [weak self] in
                        if let dir = local.cleanup { try? FileManager.default.removeItem(at: dir) }
                        _ = self?.pending.remove(k)
                    })
            } else {
                self.pending.remove(k)
                if let delay = PreviewSource.retryDelay(for: remote) {
                    if self.retryAfter.count > Self.maxRemembered { self.retryAfter.removeAll() }
                    self.retryAfter[k] = Date().addingTimeInterval(delay)
                } else {
                    self.remember(failed: k)
                }
                NotificationCenter.default.post(name: Thumbnails.ready, object: remote)
                job.finish()
            }
        }
        job.onCancel { task.cancel() }
    }

    /// PDF thumbnail generators may return transparent paper, which hides black text in dark mode.
    static func paperPreview(_ image: NSImage) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            image.draw(in: rect)
            return true
        }
    }

    /// Makes the preview of `file` (the item itself, or a local copy of a remote item, removed with `cleanup` after).
    /// Cancelled work publishes nothing: the item is asked for again when it's drawn again.
    private func generate(_ job: ThumbnailWorkScheduler.Job, for item: FileItem, file: URL, size: CGFloat, epoch: UInt64 = 0, cleanup: URL? = nil) {
        let k = job.key
        let barrier = beforeMediaCheck, renderer = mediaRenderer
        func valid(_ stage: String) -> Bool {
            guard item.url.isFileURL else { return true }
            barrier?(stage, file)
            return FileOperationsController.shareReadGeneration(file) == epoch
        }
        func finish(_ image: NSImage?) {
            if let cleanup { try? FileManager.default.removeItem(at: cleanup) }
            self.pending.remove(k)
            defer { job.finish() }
            guard valid("publish"), !job.isCancelled else { return }
            if let image { self.store(image, k) } else { self.remember(failed: k) }
            NotificationCenter.default.post(name: Thumbnails.ready, object: item.url)
        }
        if let t = item.utType, t.conforms(to: .audio), !t.conforms(to: .movie) {
            let task = Task {
                let data: Data?
                if !valid("audio") {
                    data = nil
                } else if let renderer, item.url.isFileURL {
                    data = renderer("audio", file)
                } else {
                    data = await AudioArtwork.load(file)
                }
                await MainActor.run { finish(data.flatMap(NSImage.init(data:))) }
            }
            job.onCancel { task.cancel() }
            return
        }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let gen = Self.bucket(size)
        let deliver: (NSImage?) -> Void = { image in
            DispatchQueue.main.async {
                if image == nil, !job.isCancelled, VideoPreview.isVideoExtension(item.fileExtension),
                    item.url.isFileURL, renderer != nil || VideoPreview.ffmpeg != nil,
                    self.key(item, size) == k
                {
                    self.scheduler.hand(
                        job, to: .video, body: { [weak self] job in self?.extractFrame(job, for: item, size: gen * scale, epoch: epoch) },
                        dropped: { [weak self] in _ = self?.pending.remove(k) })
                } else {
                    finish(image.map { item.url.scheme == "gdrive" && file.pathExtension == "pdf" ? Self.paperPreview($0) : $0 })
                }
            }
        }
        guard valid("quickLook") else { pending.remove(k); job.finish(); return }
        if let localRenderer, item.url.isFileURL { localRenderer(file, deliver); return }
        let req = QLThumbnailGenerator.Request(
            fileAt: file, size: CGSize(width: gen, height: gen), scale: scale,
            representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in deliver(rep?.nsImage) }
        job.onCancel { QLThumbnailGenerator.shared.cancel(req) }
    }

    /// A video's ffmpeg frame, on a queue of its own: ffmpeg is waited for there, never on a shared pool's thread.
    private func extractFrame(_ job: ThumbnailWorkScheduler.Job, for item: FileItem, size: CGFloat, epoch: UInt64) {
        let k = job.key, url = item.url
        let cancelled = ThumbnailWorkScheduler.Flag()
        let barrier = beforeMediaCheck, renderer = mediaRenderer
        job.onCancel { cancelled.set() }
        DispatchQueue(label: "porpoise.thumbnails.video", qos: .utility).async { [weak self] in
            barrier?("frame", url)
            let img: NSImage?
            if cancelled.isSet || epoch != FileOperationsController.shareReadGeneration(url) {
                img = nil
            } else if let renderer {
                img = NSImage(data: renderer("frame", url))
            } else {
                img = Self.ffmpegFrame(url, size: size, epoch: epoch) { cancelled.isSet }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                guard !job.isCancelled else { self.finishCancelled(job); return }
                self.pending.remove(k)
                defer { job.finish() }
                barrier?("publish", url)
                guard epoch == FileOperationsController.shareReadGeneration(url) else { return }
                if let img { self.store(img, k) } else { self.remember(failed: k) }
                NotificationCenter.default.post(name: Thumbnails.ready, object: url)
            }
        }
    }
}

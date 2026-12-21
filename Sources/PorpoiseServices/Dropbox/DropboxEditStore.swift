import Foundation

public typealias DropboxEditStore = CloudEditSessionStore<DropboxEditEngine>

public struct DropboxEditEngine: CloudEditEngine, @unchecked Sendable {
    private weak var client: DropboxClient?
    public let directory: URL
    init(client: DropboxClient) {
        self.client = client; directory = client.metadataCache.directory.deletingLastPathComponent().appendingPathComponent("Edits")
    }
    public var unavailable: Error { DropboxError.invalidLocation }
    public var sourceChanged: Error { DropboxError.sourceChanged }
    fileprivate func connected() throws -> DropboxClient { guard let client else { throw unavailable }; return client }
    public func checkConnection() throws { let client = try connected(); if !client.eligible() || client.isOffline { throw DropboxError.offline } }
    public func canUseCached(after error: Error) -> Bool { (error as? DropboxError) == .offline }
    public func identity(_ file: DropboxItem) -> String { file.id }
    public func revision(_ file: DropboxItem) -> String? { file.rev }
    public func hash(_ url: URL) throws -> String { try DropboxContentHash.hash(url) }
    public func uploadSource(_ operation: UUID) -> URL? {
        snapshot(operation)
    }
    public func prepare(_ file: DropboxItem, id: UUID, directory: URL, context: CloudTransferContext) async throws -> (DropboxItem, URL) {
        let client = try connected()
        let file = try await client.metadata(file.id)
        guard file.rev != nil, file.pathDisplay != nil else { throw unavailable }
        return try await CloudStagedDownload.consume(
            journal: client.journal,
            download: {
                try await client.download(file, operationID: $0, context: context)
            }
        ) { staging in
            let folder = directory.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let local = folder.appendingPathComponent(try RemoteFS.localName(file.name))
            try cloudClone(staging, to: local); return (file, local)
        }
    }
    public func validate(_ file: DropboxItem) async throws {
        _ = try connected()
        guard file.pathDisplay != nil, file.rev != nil else { throw unavailable }
    }
    public func publish(_ local: URL, file: DropboxItem, operation: UUID, copyPath: String?, context: CloudTransferContext) async throws
        -> DropboxItem
    {
        let client = try connected()
        guard let path = copyPath ?? file.pathDisplay, let rev = file.rev else { throw unavailable }
        return try await client.upload(local, to: path, expectedRevision: copyPath == nil ? rev : nil, operationID: operation, context: context)
    }
    public func prepareReplacement(_ file: DropboxItem) async throws -> DropboxItem { try await connected().metadata(file.id) }
    public func conflict(_ error: Error) -> Bool { (error as? DropboxError) == .conflict }
    public func remoteCopy(_ file: DropboxItem, beside: URL) async -> URL? { nil }
}
extension CloudEditSessionStore where Engine == DropboxEditEngine {
    public init(client: DropboxClient) {
        let engine = DropboxEditEngine(client: client), name = CloudMetadataOwnership.key("edits", directory: engine.directory)
        self.init(engine: engine) { [weak client] files, complete in
            client?.metadataCache.setRetentionOwner(name, .init(owner: .init(items: Set(files.map(\.id))), files: files, complete: complete))
        }
    }
    public func begin(_ file: DropboxItem, context: CloudTransferContext = .init()) async throws -> Session {
        if let existing = cachedSession(file) { retainCopy(existing.id); return existing }
        return try await openSession(file, context: context)
    }
    public func save(_ id: UUID, context: CloudTransferContext = .init()) async throws -> Session { try await saveSession(id, context: context) }
    public func saveAsCopy(_ id: UUID, to path: String, context: CloudTransferContext = .init()) async throws -> Session {
        try await saveSession(id, copyPath: path, context: context)
    }
    public func replace(_ id: UUID, expectedCurrent: DropboxItem) async throws -> Session { try await replaceSession(id, current: expectedCurrent) }
}

extension DropboxEditEngine {
    func snapshot(_ operation: UUID) -> URL {
        directory.appendingPathComponent(operation.uuidString + ".upload")
    }

    func previous(_ edit: DropboxEditStore.Session) throws -> DropboxOperation? {
        guard let operation = edit.uploadOperation else {
            guard edit.uploadIntent == nil else { throw CloudJournalError.invalidRecord }
            return nil
        }
        let local = snapshot(operation)
        let intent = edit.uploadIntent
        if let intent {
            guard intent.editID == edit.id, intent.originalID == edit.file.id, intent.snapshot == local,
                  intent.hash == (try hash(local)), intent.expectedRevision == nil ||
                    (intent.expectedRevision == edit.file.rev && intent.destination == edit.file.pathDisplay)
            else { throw CloudJournalError.invalidRecord }
        }
        guard let record = try connected().journal.load(operation) else { return nil }
        guard let destination = intent?.destination ?? edit.file.pathDisplay, record.editIntent == intent
        else { throw CloudJournalError.invalidRecord }
        try record.validateUpload(local: local, target: destination, expected: intent == nil ? edit.file.rev : intent?.expectedRevision)
        if let result = record.result, intent == nil, result.id != edit.file.id { throw CloudJournalError.invalidRecord }
        return record
    }
}

extension CloudEditSessionStore where Engine == DropboxEditEngine {
    func holdPending() throws -> [UUID] {
        let edits = pending()
        for var edit in edits where edit.explicitSaveReason == nil {
            edit.explicitSaveReason = .configurationChanged
            try update(edit)
        }
        return edits.map(\.id)
    }

    func checkCopy(_ id: UUID) throws {
        guard let edit = sessions[id], !saving.contains(id) else { throw CloudJournalError.busy }
        try engine.checkConnection()
        guard try engine.previous(edit)?.phase != "done" else { throw DropboxError.uncertain }
    }

    private func confirmed(_ session: Session, file: DropboxItem, hash: String) throws -> Session {
        var edit = session
        edit.file = file
        edit.sentHash = hash
        edit.conflictURL = nil
        edit.uploadOperation = nil
        edit.uploadIntent = nil
        let changed = (try? engine.hash(edit.localURL)) != hash
        edit.state = changed ? .unsent("New changes are waiting to send.") : .saved
        let copied = session.uploadIntent.map { $0.expectedRevision == nil } ?? false
        edit.explicitSaveReason = changed && copied ? .completedCopyChanged : nil
        try update(edit)
        return edit
    }

    func saveDropbox(_ id: UUID, copy: String? = nil, replacing: Bool = false, current: DropboxItem? = nil,
                     context: CloudTransferContext = .init(), automatic: Bool = false) async throws -> Session {
        guard var edit = sessions[id], saving.insert(id).inserted else { throw CloudJournalError.busy }
        defer { saving.remove(id) }
        let previous = try engine.previous(edit)
        guard !automatic || edit.explicitSaveReason == nil else { throw DropboxError.reconnect }
        if let result = previous?.result, let hash = previous?.hash {
            guard copy == nil, !replacing else { throw DropboxError.uncertain }
            let saved = try confirmed(edit, file: result, hash: hash)
            if let operation = edit.uploadOperation, let client = try? engine.connected() {
                try? await client.tokens.removeSecret(operation)
            }
            return saved
        }
        if previous?.phase == "conflict" && copy == nil && !replacing { throw DropboxError.conflict }
        try engine.checkConnection()
        let client = try engine.connected()
        var file = edit.file
        let copyPath = copy ?? (!replacing && edit.uploadIntent?.expectedRevision == nil ? edit.uploadIntent?.destination : nil)
        let digest = try engine.hash(edit.localURL)
        var operation = edit.uploadOperation ?? UUID()
        let old = engine.snapshot(operation)
        let priorHash: String?
        do { priorHash = try engine.hash(old) }
        catch where CloudMetadataOwnership.missing(error) { priorHash = nil }
        let different = priorHash != nil && priorHash != digest
        if replacing {
            if let current { file = current } else { file = try await engine.prepareReplacement(file) }
        } else if copyPath == nil && (different || edit.explicitSaveReason == .completedCopyChanged) {
            let remote = try await engine.prepareReplacement(file)
            guard remote.tag == "file", remote.rev == file.rev, remote.pathDisplay == file.pathDisplay else {
                throw DropboxError.conflict
            }
        }
        try engine.checkConnection()
        guard sessions[id]?.explicitSaveReason == edit.explicitSaveReason,
              try engine.previous(edit)?.phase == previous?.phase,
              file.id == edit.file.id, file.tag == "file", file.rev?.isEmpty == false,
              let target = copyPath ?? file.pathDisplay, try engine.hash(edit.localURL) == digest
        else { throw CloudJournalError.invalidRecord }
        let revision = copyPath == nil ? file.rev : nil
        let oldTarget = edit.uploadIntent?.destination ?? edit.file.pathDisplay
        let oldRevision = edit.uploadIntent == nil ? edit.file.rev : edit.uploadIntent?.expectedRevision
        if different || previous?.phase == "conflict" || target != oldTarget || oldRevision != revision {
            operation = UUID()
        }
        if digest == edit.sentHash && copyPath == nil && !replacing {
            edit.state = .saved
            edit.explicitSaveReason = nil
            edit.uploadOperation = nil
            edit.uploadIntent = nil
            try update(edit)
            return edit
        }
        let snapshot = engine.snapshot(operation)
        if snapshot != old || priorHash == nil {
            try FileManager.default.copyItem(at: edit.localURL, to: snapshot)
        }
        guard try engine.hash(snapshot) == digest else { throw DropboxError.sourceChanged }
        edit.uploadOperation = operation
        edit.uploadIntent = CloudUploadIntent(editID: edit.id, destination: target, expectedRevision: revision, originalID: file.id,
                                              snapshot: snapshot, hash: digest)
        edit.file = file
        edit.state = .saving
        try update(edit)
        let result: DropboxItem
        do {
            result = try await client.uploadSnapshot(snapshot, to: target, expectedRevision: revision,
                                                     operationID: operation, context: context, intent: edit.uploadIntent)
        } catch {
            edit.state = engine.conflict(error) ? .conflict : .unsent(error.localizedDescription)
            edit.explicitSaveReason = sessions[id]?.explicitSaveReason
            try update(edit)
            throw error
        }
        return try confirmed(edit, file: result, hash: digest)
    }
}

import Foundation
import PorpoiseCore
import PorpoiseFileSystem

extension RemoteTransferJob {
    /// Resolve retained identities before inventory, source capture or network access.
    /// A separately retained ID must not depend on scanning unrelated records.
    func retainedTransfer(_ source: URL, folder: URL) throws -> CloudTransferRecord? {
        guard kind == .move || kind == .copy else { return nil }
        let from = RemoteFS.provider(for: source) as? CloudTransferProvider
        let to = RemoteFS.provider(for: folder) as? CloudTransferProvider
        guard from != nil || to != nil else {
            if cloudOperations[source] != nil { throw CloudTransferError.sourceChanged }
            return nil
        }
        let journal = try from?.transferJournal(source) ?? to?.transferJournal(folder) ?? .shared
        let saved: CloudTransferRecord
        if let id = cloudOperations[source] {
            guard let row = try journal.load(id), row.operationID == id else { throw CloudTransferError.sourceChanged }
            saved = row
        } else {
            // Discover a batch once. A scan per item repeatedly decodes unrelated
            // journals. Only use the index to find IDs, then read the current record.
            if cloudRecovered[journal.folder] == nil {
                cloudRecovered[journal.folder] = try journal.all().filter { $0.batchID == cloudBatchID }
            }
            let candidates = (cloudRecovered[journal.folder] ?? []).filter { $0.source == source && $0.destinationFolder == folder }
            guard candidates.count <= 1 else { throw CloudJournalError.invalidRecord }
            guard let id = candidates.first?.operationID else { return nil }
            guard let row = try journal.load(id), row.operationID == id else { throw CloudTransferError.sourceChanged }
            saved = row
        }
        guard (saved.shares ?? []) == originalShares, saved.batchID == cloudBatchID, saved.kind == (kind == .move ? "move" : "copy"),
            saved.source == source,
            saved.destinationFolder == folder, saved.topLevel == (!temporaryCopy && sources.contains(source))
        else { throw CloudJournalError.invalidRecord }
        cloudOperations[source] = saved.operationID
        return saved
    }

    /// A transfer checkpoint alone is never permission to delete the original.
    /// Reconcile both durable records and both sides of the move before advancing either.
    func resumeDropboxMove(
        _ record: inout CloudTransferRecord, journal: CloudTransferJournal,
        provider: DropboxProvider, sourceProvider: CloudTransferProvider?
    ) throws -> URL {
        let folder = record.destinationFolder, source = record.source
        let client = try provider.scoped(folder)
        let parentID = try provider.location(folder).itemID
        let destinationAccount = try provider.transferAccount(folder)
        guard record.destinationAccount == destinationAccount, let name = record.name, !name.isEmpty,
            let childID = record.childOperationID, let review = try client.journal.snapshot(childID)
        else { throw CloudTransferError.sourceChanged }
        let child = review.record
        guard child.phase == "done", child.rejectionEvidence == nil, let file = child.result,
            file.tag == "file", !file.id.isEmpty, file.name == name, file.rev?.isEmpty == false,
            let path = file.pathDisplay, file.pathLower == path.lowercased(),
            let hash = file.contentHash, !hash.isEmpty, let size = file.size, size >= 0
        else { throw CloudTransferError.sourceChanged }
        let target = DropboxLocation(accountID: client.accountID, itemID: file.id, namespaceID: client.namespaceID).url
        let targetSnapshot = CloudTransferSnapshot(item: client.contentSource.remoteItem(file))
        let native = record.native
        let staged = !source.isFileURL && !native
        let local: URL?
        var sourceClient: DropboxClient?
        if source.isFileURL {
            guard !native, record.sourceAccount == nil, record.stagingURL == nil else { throw CloudTransferError.sourceChanged }
            local = source
        } else {
            guard let origin = sourceProvider as? DropboxProvider, let item = record.sourceSnapshot?.item,
                let originalID = DropboxLocation(url: source)?.itemID,
                let account = record.sourceAccount, account == (try origin.transferAccount(source)),
                item.ref.account == account, item.ref.item == originalID, !item.isFolder,
                item.size == size, item.checksum == .dropbox(hash), item.revision?.isEmpty == false,
                item.revision == record.sourceRevision
            else { throw CloudTransferError.sourceChanged }
            sourceClient = try origin.scoped(source)
            if native {
                guard account == destinationAccount, child.kind == "files/move_v2", child.path == originalID,
                    child.destination == path, child.revision == item.revision, file.id == originalID,
                    file.rev == item.revision, record.stagingURL == nil
                else { throw CloudTransferError.sourceChanged }
                local = nil
            } else {
                guard let stage = record.stagingURL, record.downloadOperationID != nil else { throw CloudTransferError.sourceChanged }
                local = stage
            }
        }
        if record.phase == .committed {
            guard let receipt = record.receipt, receipt.sourceRemoved == native, receipt.url == target,
                record.targetURL == target, let snapshot = receipt.snapshot
            else { throw CloudTransferError.sourceChanged }
            var expected = targetSnapshot
            if !parentID.isEmpty, snapshot.item.parents == [parentID] || snapshot.item.parents == [file.parentPath] {
                expected.item.parents = snapshot.item.parents
            }
            guard snapshot == expected else { throw CloudTransferError.sourceChanged }
        } else {
            guard record.phase == .transferring, record.receipt == nil, record.targetURL == nil else { throw CloudTransferError.sourceChanged }
        }

        func checkLocal() throws {
            try control.checkpoint()
            guard let local else { return }
            if staged {
                guard local.lastPathComponent == record.sourceSnapshot?.item.name,
                    Self.ownsStage(local, journal: journal, operation: record.operationID)
                else { throw CloudTransferError.sourceChanged }
            }
            guard let expected = staged ? record.stagingFingerprint : record.sourceFingerprint,
                expected == child.fingerprint, expected == JobJournal.Fingerprint(local),
                let replacing = record.dropboxReplacing
            else { throw CloudTransferError.sourceChanged }
            if replacing {
                guard record.dropboxReplacement == target, record.dropboxExpectedRevision?.isEmpty == false else {
                    throw CloudTransferError.sourceChanged
                }
            } else {
                guard record.dropboxReplacement == nil, record.dropboxExpectedRevision == nil else { throw CloudTransferError.sourceChanged }
            }
            try child.validateUpload(local: local, target: path, expected: record.dropboxExpectedRevision)
        }
        func sourceFile() throws -> DropboxItem? {
            guard staged, let origin = sourceClient, let snapshot = record.sourceSnapshot else { return nil }
            let live = try CloudAwait.run { try await origin.metadata(snapshot.item.ref.item) }
            try checkLocal()
            guard live.tag == "file", origin.contentSource.remoteItem(live) == snapshot.item else { throw CloudTransferError.sourceChanged }
            return live
        }
        try checkLocal()
        _ = try sourceFile()
        for _ in 0..<2 {
            var parentPath = ""
            if !parentID.isEmpty {
                let parent = try CloudAwait.run { try await client.metadata(parentID) }
                try checkLocal()
                guard parent.tag == "folder", let display = parent.pathDisplay, !display.isEmpty,
                    parent.pathLower == display.lowercased(), (display as NSString).lastPathComponent == parent.name
                else { throw CloudTransferError.sourceChanged }
                parentPath = display
            }
            guard path == (try DropboxClient.childPath(name: name, parent: parentPath)) else { throw CloudTransferError.sourceChanged }
            let fresh = try CloudAwait.run { try await client.metadata(file.id) }
            try checkLocal()
            guard fresh.tag == "file", fresh.id == file.id, fresh.name == name,
                fresh.pathDisplay == path, fresh.pathLower == file.pathLower, fresh.size == size,
                fresh.rev == file.rev, fresh.contentHash == hash
            else { throw CloudTransferError.sourceChanged }
        }
        let original = try sourceFile()
        guard try client.journal.unchanged(review) else { throw CloudJournalError.invalidRecord }
        try checkLocal()
        record.targetURL = target
        record.receipt = CloudTransferReceipt(url: target, snapshot: targetSnapshot, sourceRemoved: native)
        if !native {
            try shareCheck?("removal", source, target)
            record.phase = .sourceRemovalPending
            try journal.save(record)
            if let original, let sourceClient {
                _ = try CloudAwait.run { try await sourceClient.delete(original) }
            } else {
                try removeOriginal(source)
            }
        }
        record.phase = .done
        try journal.save(record)
        movedItems[source] = target
        completed[source] = target
        finishProgress(source, credited: true)
        return target
    }
}

extension RemoteTransferJob {
    /// Folder merges journal each child separately. Only a native move can
    /// authorize completion of the whole subtree without reading the source.
    func resumeDropboxFolder(
        _ record: inout CloudTransferRecord, journal: CloudTransferJournal,
        provider: DropboxProvider, sourceProvider: CloudTransferProvider?
    ) throws -> URL {
        let source = record.source, folder = record.destinationFolder
        let client = try provider.scoped(folder)
        let account = try provider.transferAccount(folder)
        guard account == record.destinationAccount, record.stagingURL == nil, record.stagingFingerprint == nil,
            record.dropboxReplacing != true, record.dropboxReplacement == nil, record.dropboxExpectedRevision == nil
        else { throw CloudTransferError.sourceChanged }
        let sourceName: String
        if source.isFileURL {
            var st = stat()
            guard !record.native, record.sourceAccount == nil, record.sourceSnapshot == nil,
                let fingerprint = record.sourceFingerprint, lstat(source.path, &st) == 0,
                st.st_mode & S_IFMT == S_IFDIR, st.st_ino == fingerprint.inode
            else { throw CloudTransferError.sourceChanged }
            sourceName = source.lastPathComponent
        } else {
            guard let sourceProvider, let item = record.sourceSnapshot?.item, item.isFolder,
                item.ref.account == record.sourceAccount, try sourceProvider.transferAccount(source) == item.ref.account
            else { throw CloudTransferError.sourceChanged }
            sourceName = item.name
            if record.native {
                guard let location = DropboxLocation(url: source), location.itemID == item.ref.item,
                    item.ref.account == account, item.size == nil, item.revision == nil, item.checksum == nil,
                    record.sourceRevision == nil
                else { throw CloudTransferError.sourceChanged }
            } else {
                guard try sourceProvider.transferSnapshot(source).item == item else { throw CloudTransferError.sourceChanged }
            }
        }
        let name = record.name ?? sourceName
        let child = try record.childOperationID.map { id in
            guard let snapshot = try client.journal.snapshot(id), snapshot.record.phase == "done",
                snapshot.record.rejectionEvidence == nil, let result = snapshot.record.result,
                result.tag == "folder", !result.id.isEmpty, result.name == name, result.rev == nil,
                result.size == nil, result.contentHash == nil
            else { throw CloudTransferError.sourceChanged }
            return snapshot
        }
        let target: URL
        if let operation = child?.record, let result = operation.result, let path = result.pathDisplay {
            guard result.pathLower == path.lowercased(), operation.revision == nil else { throw CloudTransferError.sourceChanged }
            if record.native {
                guard operation.kind == "files/move_v2", operation.path == record.sourceSnapshot?.item.ref.item,
                    operation.path == result.id, operation.destination == path
                else { throw CloudTransferError.sourceChanged }
            } else {
                guard operation.kind == "files/create_folder_v2", operation.path == path, operation.destination == nil
                else { throw CloudTransferError.sourceChanged }
            }
            target = DropboxLocation(accountID: client.accountID, itemID: result.id, namespaceID: client.namespaceID).url
            guard record.targetURL == nil || record.targetURL == target else { throw CloudTransferError.sourceChanged }
        } else {
            guard !record.native, child == nil, let merge = record.targetURL else { throw CloudTransferError.sourceChanged }
            target = merge
        }
        let id = try provider.location(target).itemID
        guard !id.isEmpty, target != folder, try provider.scoped(target) === client,
            record.native || target != source
        else { throw CloudTransferError.sourceChanged }
        if record.phase == .committed {
            guard let receipt = record.receipt, receipt.url == target, record.targetURL == target,
                receipt.sourceRemoved == record.native, let snapshot = receipt.snapshot,
                snapshot.item.isFolder, snapshot.item.ref.account == account, snapshot.item.ref.item == id,
                snapshot.item.name == name
            else { throw CloudTransferError.sourceChanged }
        } else {
            guard record.phase == .transferring, record.receipt == nil else { throw CloudTransferError.sourceChanged }
        }
        let path = try CloudAwait.run { try await DropboxClient.childPath(name: name, parent: provider.path(folder)) }
        try control.checkpoint()
        let live = try CloudAwait.run { try await client.metadata(id) }
        try control.checkpoint()
        guard live.tag == "folder", live.id == id, live.name == name, live.pathDisplay == path, live.pathLower == path.lowercased(),
            child == nil || child?.record.result?.pathDisplay == path,
            record.receipt?.dropboxPath == nil || record.receipt?.dropboxPath == path
        else { throw CloudTransferError.sourceChanged }
        if let child, try !client.journal.unchanged(child) { throw CloudJournalError.invalidRecord }
        record.targetURL = target
        if record.native {
            record.receipt = .init(url: target, snapshot: .init(item: client.contentSource.remoteItem(live)), sourceRemoved: true)
            record.receipt?.dropboxPath = path
        } else {
            if source.isFileURL, JobJournal.Fingerprint(source)?.inode != record.sourceFingerprint?.inode { throw CloudTransferError.sourceChanged }
            _ = try merge(source, into: target)
        }
        record.phase = .done
        try journal.save(record)
        if record.native {
            completed[source] = target
            movedItems[source] = target
            finishProgress(source, credited: true)
        }
        return target
    }
}

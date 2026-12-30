import Foundation

extension DropboxAccountStore {
    /// Team, home and shared namespaces can each retain edits, opened copies and upload credentials.
    /// Check inactive namespaces too, before invalidating stores or touching credentials.
    nonisolated static func checkNamespaces(in owned: URL) async throws -> [UUID] {
        let fm = FileManager.default
        var sessions: [UUID] = []
        for namespace in try children(of: owned) {
            let type = try fm.attributesOfItem(atPath: namespace.path)[.type] as? FileAttributeType
            guard type != .typeSymbolicLink else { throw CloudConnectionError.unsentEdits }
            guard type == .typeDirectory else { continue }
            let edits = namespace.appendingPathComponent("Edits")
            do {
                try checkEdits(in: edits)
                let metadata = namespace.appendingPathComponent("Metadata")
                let copies = metadata.appendingPathComponent("Opened Copies")
                if try isDirectory(metadata), try isDirectory(copies) {
                    try await RemoteOpenCopyStore.checkUnchangedCopies(in: copies)
                }
            } catch { throw CloudConnectionError.unsentEdits }
            let operations = namespace.appendingPathComponent("Operations")
            if try isDirectory(operations) {
                let journal = CloudJournal<DropboxOperation>(folder: operations)
                for record in try journal.all() where record.hasSession { sessions.append(record.operationID) }
            }
        }
        return sessions
    }

    /// Missing is normal for new accounts. A failed read or redirected directory is not an empty folder.
    nonisolated private static func isDirectory(_ url: URL) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw CloudConnectionError.unsentEdits }
            return true
        } catch  where CloudMetadataOwnership.missing(error) { return false }
    }

    nonisolated private static func children(of url: URL) throws -> [URL] {
        guard try isDirectory(url) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }

    nonisolated private static func checkEdits(in edits: URL) throws {
        let fm = FileManager.default
        let paths = try children(of: edits)
        var verified = Set<UUID>()
        for path in paths where path.pathExtension == "json" {
            guard try fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType == .typeRegular else {
                throw CloudConnectionError.unsentEdits
            }
            let edit = try JSONDecoder().decode(DropboxEditStore.Session.self, from: Data(contentsOf: path))
            let folder = edits.appendingPathComponent(edit.id.uuidString)
            guard edit.uploadIntent == nil, path.lastPathComponent == edit.id.uuidString + ".json",
                edit.localURL.isFileURL, edit.localURL.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path,
                try isDirectory(folder), try fm.attributesOfItem(atPath: edit.localURL.path)[.type] as? FileAttributeType == .typeRegular,
                try DropboxContentHash.hash(edit.localURL) == edit.sentHash
            else { throw CloudConnectionError.unsentEdits }
            verified.insert(edit.id)
        }
        // A missing session record must not silently authorize removal of the working copy.
        for path in paths {
            if let id = UUID(uuidString: path.lastPathComponent), !verified.contains(id), try !children(of: path).isEmpty {
                throw CloudConnectionError.unsentEdits
            }
        }
    }
}

import Darwin
import Foundation
import PorpoiseCore

/// FAT metadata occupies paired ._ names. Refuse a user-data collision before writing either item.
public enum CopyNamePreflight {
    public static func validateDestination(_ target: URL, source: URL? = nil) throws {
        guard isPackedMetadataVolume(target.deletingLastPathComponent()) else { return }
        try check(
            target,
            generatedSource: source.map { $0.isFileURL && $0.exactFileName.hasPrefix("._") && CopyVerification.isGeneratedAppleDouble($0) }
                ?? false)
    }

    public static func validateCopy(
        _ source: URL, to target: URL, siblings: [URL], cancellation: DiskCancellation = DiskCancellation(),
        excluded: (URL) -> Bool = { _ in false }
    ) throws {
        try Selection(siblings).validateCopy(source, to: target, cancellation: cancellation, excluded: excluded)
    }

    /// Scoped to one serial job or one directory traversal. Only selected URL names are
    /// immutable. Recheck volume type, exclusions and matching sidecar contents on each use.
    final class Selection {
        private let siblings: [URL]
        private var byName: [String: [URL]]?

        init(_ siblings: [URL]) { self.siblings = siblings }

        func validateCopy(
            _ source: URL, to target: URL, cancellation: DiskCancellation, excluded: (URL) -> Bool = { _ in false }
        ) throws {
            guard let format = packedFormat(target.deletingLastPathComponent()) else { return }
            try validatePackedCopy(source, to: target, cancellation: cancellation, excluded: excluded, format: format)
        }

        private func index(cancellation: DiskCancellation) throws -> [String: [URL]] {
            if let byName { return byName }
            var names: [String: [URL]] = [:]
            names.reserveCapacity(siblings.count)
            for sibling in siblings {
                try cancellation.check()
                names[nameKey(sibling.exactFileName), default: []].append(sibling)
            }
            byName = names
            return names
        }

        func validatePackedCopy(
            _ source: URL, to target: URL, cancellation: DiskCancellation = DiskCancellation(),
            excluded: (URL) -> Bool = { _ in false }, displayParent: String = "",
            format: PackedFormat = .exFAT, isGenerated: (URL) -> Bool = CopyVerification.isGeneratedAppleDouble
        ) throws {
            try cancellation.check()
            if excluded(source) { return }
            let names = try index(cancellation: cancellation)
            let name = target.exactFileName
            let generated = source.exactFileName.hasPrefix("._") && isGenerated(source)
            let key = nameKey(name)
            if name.hasPrefix("._"), !generated, let counterparts = names[String(key.dropFirst(2))] {
                for counterpart in counterparts {
                    try cancellation.check()
                    if !excluded(counterpart) { throw reserved(name, parent: displayParent) }
                }
            }
            if let candidates = names["._" + key] {
                for sidecar in candidates.reversed() {
                    try cancellation.check()
                    if !excluded(sidecar), sidecar.exactFileName.hasPrefix("._"), !isGenerated(sidecar) {
                        throw reserved(sidecar.exactFileName, parent: displayParent)
                    }
                }
            }
            try check(target, generatedSource: generated, displayParent: displayParent)
            var info = stat()
            guard lstat(source.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // The FAT directory entry stores a per-file unsigned 32-bit length.
            // Use logical length even for sparse sources. No aggregate folder limit.
            if format == .fat, info.st_mode & S_IFMT == S_IFREG, info.st_size > Int64(UInt32.max) {
                let path = displayParent.isEmpty ? name : displayParent + "/" + name
                throw FileOperationError.failed(
                    "“\(path)” is too large for this FAT drive. Each file must be smaller than 4 GiB. Choose an exFAT or APFS destination.")
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return }
            let all = try CopyVerification.directoryNames(source.path)
            let children = CopyVerification.contentNames(all, at: source).map { source.appendingPathComponent($0) }
            let next = Selection(children)
            let childParent = displayParent.isEmpty ? source.exactFileName : displayParent + "/" + source.exactFileName
            for child in children {
                try next.validatePackedCopy(
                    child, to: target.appendingPathComponent(child.exactFileName), cancellation: cancellation,
                    excluded: excluded, displayParent: childParent, format: format, isGenerated: isGenerated)
            }
        }
    }

    private static func check(_ target: URL, generatedSource: Bool, displayParent: String = "") throws {
        let name = target.exactFileName, parent = target.deletingLastPathComponent()
        if name.hasPrefix("._"), !generatedSource, FileJob.itemExists(at: parent.appendingPathComponent(String(name.dropFirst(2)))) {
            throw reserved(name, parent: displayParent)
        }
        let sidecar = parent.appendingPathComponent("._" + name)
        if FileJob.itemExists(at: sidecar), !CopyVerification.isGeneratedAppleDouble(sidecar) {
            throw reserved(sidecar.exactFileName, parent: displayParent)
        }
    }
    private static func reserved(_ name: String, parent: String) -> FileOperationError {
        let path = parent.isEmpty ? name : parent + "/" + name
        return .failed(
            "“\(path)” is reserved for file metadata on this drive when its counterpart is present. This also applies to ._ files extracted from archives. Rename the item or choose another location."
        )
    }
    private static let nameLocale = Locale(identifier: "en_US_POSIX")
    /// Use locale-stable case folding, retaining original spelling for messages. I and dotless ı
    /// remain distinct, as on the actual FAT/exFAT volumes.
    private static func nameKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nameLocale)
    }
    enum PackedFormat { case fat, exFAT }

    static func isPackedMetadataVolume(_ folder: URL) -> Bool { packedFormat(folder) != nil }

    private static func packedFormat(_ folder: URL) -> PackedFormat? {
        guard folder.isFileURL else { return nil }
        var volume = statfs()
        guard statfs(folder.path, &volume) == 0 else { return nil }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        switch type {
        case "msdos": return .fat
        case "exfat": return .exFAT
        default: return nil
        }
    }
}

import Foundation

/// The app supplies page text synchronously. A failed page invalidates all preceding pages.
public enum DocumentReader {
    public typealias PDF = @Sendable (Data, () -> Bool, (String) throws -> Void) throws -> Void
    public static let pageLimit = 512
    private static let lock = NSLock()
    private static var installed: PDF?

    public static func install(_ reader: @escaping PDF) {
        lock.withLock { installed = reader }
    }

    enum Selection {
        case installed, none, custom(PDF)

        var pdf: PDF? {
            switch self {
            case .installed: return DocumentReader.lock.withLock { DocumentReader.installed }
            case .none: return nil
            case .custom(let reader): return reader
            }
        }
    }
}

public enum DocumentFailure: Error {
    case invalid, limit, encrypted
}

struct DocumentBody {
    static let limit = 4 * 1024 * 1024
    var data = Data()
    // Discarding a hidden paragraph must not refund expansion work.
    private var remaining = DocumentBody.limit

    mutating func append(_ text: String) throws {
        let length = text.utf8.count
        guard length <= remaining else { throw DocumentFailure.limit }
        remaining -= length
        // A stray glyph control should separate words without triggering the
        // binary-file detector used for ordinary streamed text.
        data.append(
            contentsOf: text.utf8.lazy.map { byte in
                byte < 32 && byte != 9 && byte != 10 && byte != 13 ? 32 : byte
            })
    }
}

enum DocumentText {
    // Only the requested document formats are routed to extractors. Templates,
    // standalone slide shows and macro-enabled variants get explicit skips.
    private static let unsupported: Set<String> = [
        "doc", "xls", "ppt", "docm", "xlsm", "pptm", "xlsb", "dotx", "dotm",
        "xlt", "xltx", "xltm", "ppsx", "ppsm", "potx", "potm", "rtfd",
    ]
    static let extensions = unsupported.union(["pdf", "rtf", "docx", "xlsx", "pptx", "odt", "ods", "odp"])
    struct Gates: Sendable {
        let pdf = DispatchSemaphore(value: 1)
        let other = DispatchSemaphore(value: 2)
    }
    private static let sharedGates = Gates()

    static func scan(
        fd: Int32, size: Int64, ext: String, reader: DocumentReader.Selection,
        query: String, regex: Bool, gates: Gates = sharedGates, cancelled: () -> Bool,
        read: (Int64, UnsafeMutableRawBufferPointer) -> Int
    ) -> ContentScanResult {
        guard !unsupported.contains(ext) else { return .skipped("Unsupported document format") }
        guard size > 0 else { return .skipped("Empty document") }
        // Seekable ZIP reads skip embedded media. PDF and RTF are buffered in full.
        let buffered = ext == "pdf" || ext == "rtf"
        let inputMiB: Int64 = buffered ? 16 : 128
        guard size <= inputMiB * 1024 * 1024 else {
            return .skipped("Document exceeds \(inputMiB) MiB input limit")
        }
        let gate = ext == "pdf" ? gates.pdf : gates.other
        while gate.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
            if cancelled() { return .empty }
        }
        defer { gate.signal() }
        guard !cancelled() else { return .empty }
        do {
            var body = DocumentBody()
            if buffered {
                var data = Data(count: Int(size))
                try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                    var offset = 0
                    while offset < bytes.count {
                        guard !cancelled() else { throw CancellationError() }
                        let end = min(offset + 65536, bytes.count)
                        let n = read(Int64(offset), UnsafeMutableRawBufferPointer(rebasing: bytes[offset..<end]))
                        guard n > 0 else { throw DocumentFailure.invalid }
                        offset += n
                    }
                }
                if ext == "pdf" {
                    guard let pdf = reader.pdf else { return .skipped("PDF reader unavailable") }
                    guard let header = data.prefix(1024).range(of: Data("%PDF-".utf8)),
                        data[header.upperBound...].range(of: Data("%%EOF".utf8), options: .backwards) != nil
                    else { throw DocumentFailure.invalid }
                    var pages = 0
                    try pdf(data, cancelled) { page in
                        guard !cancelled() else { throw CancellationError() }
                        pages += 1
                        guard pages <= DocumentReader.pageLimit else { throw DocumentFailure.limit }
                        if pages > 1 { try body.append("\n") }
                        try body.append(page)
                    }
                } else {
                    try body.append(RTFText.extract(Array(data), cancelled: cancelled))
                }
            } else {
                body = try OfficeText.extract(fd: fd, size: size, ext: ext, cancelled: cancelled)
            }
            guard !cancelled() else { return .empty }
            guard String(decoding: body.data, as: UTF8.self).unicodeScalars.contains(where: { !$0.properties.isWhitespace })
            else { return .skipped("Document has no searchable text") }
            return StreamingText.scan(size: Int64(body.data.count), query: query, regex: regex, cancelled: cancelled) {
                offset, buffer in
                let start = Int(offset)
                return body.data.copyBytes(to: buffer, from: start..<(start + buffer.count))
            }
        } catch is OfficeText.CompoundFile {
            return .skipped("Encrypted or legacy Office document")
        } catch let error as RTFText.UnsupportedCodePage {
            return .skipped("Unsupported RTF code page \(error.number)")
        } catch is CancellationError {
            return .empty
        } catch DocumentFailure.limit {
            return .skipped("Document exceeds extraction limits")
        } catch DocumentFailure.encrypted {
            return .skipped("Encrypted document")
        } catch {
            return .skipped("Corrupt or unsupported document")
        }
    }
}

enum RTFText {
    struct UnsupportedCodePage: Error {
        let number: Int
    }

    private struct Group {
        var ignored = false
        var hidden = false
        var fallback = 1
        var codePage = 1252
        var fontTable = false
        var font: Int?
        var alternate = false
    }

    // Decode single-byte Windows fonts only. A multibyte charset needs
    // state across escapes, so never guess CP1252 for its high bytes.
    private static let charsets = [
        0: 1252, 238: 1250, 204: 1251, 161: 1253, 162: 1254,
        128: 932, 129: 949, 134: 936, 136: 950,
    ]
    private static let decodingTables: [Int: [UInt16?]] = {
        let encodings: [Int: String.Encoding] = [
            1250: .windowsCP1250, 1251: .windowsCP1251, 1252: .windowsCP1252,
            1253: .windowsCP1253, 1254: .windowsCP1254,
        ]
        return encodings.mapValues { encoding in
            (128...255).map { String(bytes: [UInt8($0)], encoding: encoding)?.utf16.first }
        }
    }()

    private static let destinations: Set<String> = [
        "fonttbl", "colortbl", "stylesheet", "info", "pict", "object", "objdata", "fldinst",
        "filetbl", "listtable", "listoverridetable", "generator", "annotation", "datastore",
        "xmlnstbl", "themedata", "revtbl", "rsidtbl", "shp", "datafield", "private", "deleted",
        "nonshppict", "pntext", "listtext", "latentstyles", "colorschememapping", "docvar",
    ]
    private static let symbols: [String: UInt16] = [
        "par": 10, "line": 10, "page": 10, "row": 10, "cell": 9, "tab": 9,
        "emdash": 8212, "endash": 8211, "bullet": 8226, "lquote": 8216, "rquote": 8217,
        "ldblquote": 8220, "rdblquote": 8221,
    ]

    static func extract(_ bytes: [UInt8], cancelled: () -> Bool) throws -> String {
        guard bytes.starts(with: #"{\rtf1"#.utf8), bytes.count > 6, !(48...57).contains(bytes[6])
        else { throw DocumentFailure.invalid }
        var state = Group()
        var defaultFont: Int?
        var fontPages = [Int: Int]()
        var stack = [Group]()
        var output = [UInt16]()
        var i = 0
        var skip = 0
        func emit(_ unit: UInt16) {
            if skip > 0 { skip -= 1 } else if !state.ignored && !state.hidden { output.append(unit) }
        }
        func ansi(_ byte: UInt8) throws {
            if skip > 0 { skip -= 1; return }
            guard !state.ignored, !state.hidden else { return }
            if byte < 128 { emit(UInt16(byte)); return }
            let page = (state.font ?? defaultFont).flatMap { fontPages[$0] } ?? state.codePage
            guard let table = decodingTables[page] else { throw UnsupportedCodePage(number: page) }
            guard let unit = table[Int(byte) - 128] else { throw DocumentFailure.invalid }
            emit(unit)
        }
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        func hexDigit(_ byte: UInt8) throws -> UInt8 {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 65 + 10
            case 97...102: return byte - 97 + 10
            default: throw DocumentFailure.invalid
            }
        }
        var nextCheck = 0
        while i < bytes.count {
            if i >= nextCheck {
                if cancelled() { throw CancellationError() }
                nextCheck = i + 4096
            }
            guard output.count < DocumentBody.limit else { throw DocumentFailure.limit }
            let byte = bytes[i]
            i += 1
            switch byte {
            case 123:
                guard stack.count < 128 else { throw DocumentFailure.limit }
                stack.append(state)
                if state.alternate {
                    // In {\upr{ANSI}{\*\ud Unicode}}, only the Unicode
                    // destination is visible. Preserve any inherited suppression.
                    state.alternate = false
                    if bytes[i...].starts(with: #"\*\ud"#.utf8), i + 5 < bytes.count, !letter(bytes[i + 5]) {
                        i += 5
                        if bytes[i] == 32 { i += 1 }
                    } else {
                        state.ignored = true
                    }
                }
                skip = 0
            case 125:
                guard let parent = stack.popLast() else { throw DocumentFailure.invalid }
                state = parent
                skip = 0
                if stack.isEmpty {
                    // Trailing padding or other bytes are outside the RTF document.
                    guard let result = String(validating: output, as: UTF16.self)
                    else { throw DocumentFailure.invalid }
                    return result
                }
            case 10, 13: continue
            case 92:
                guard i < bytes.count else { throw DocumentFailure.invalid }
                if !letter(bytes[i]) {
                    let symbol = bytes[i]
                    i += 1
                    switch symbol {
                    case 10, 13: emit(10)
                    case 42: state.ignored = true
                    case 92, 123, 125: emit(UInt16(symbol))
                    case 126: emit(160)
                    case 95: emit(8209)
                    case 39:
                        guard i + 2 <= bytes.count else { throw DocumentFailure.invalid }
                        try ansi((hexDigit(bytes[i]) << 4) | hexDigit(bytes[i + 1]))
                        i += 2
                    default: break
                    }
                    continue
                }
                let start = i
                while i < bytes.count && letter(bytes[i]) {
                    i += 1
                    guard i - start <= 32 else { throw DocumentFailure.invalid }
                }
                let word = String(decoding: bytes[start..<i], as: UTF8.self)
                let numberStart = i
                if i < bytes.count && bytes[i] == 45 { i += 1 }
                while i < bytes.count && (48...57).contains(bytes[i]) {
                    i += 1
                    guard i - numberStart <= 11 else { throw DocumentFailure.invalid }
                }
                let number = Int(String(decoding: bytes[numberStart..<i], as: UTF8.self))
                if i < bytes.count && bytes[i] == 32 { i += 1 }
                if word == "fonttbl" { state.fontTable = true }
                if destinations.contains(word) {
                    state.ignored = true
                } else if let value = symbols[word] {
                    emit(value)
                } else {
                    switch word {
                    case "v": state.hidden = number != 0
                    case "plain": state.hidden = false; state.font = nil
                    case "deff" where !state.ignored: defaultFont = number
                    case "f": state.font = number
                    case "fcharset", "cpg":
                        if state.fontTable, let font = state.font, let number {
                            guard fontPages.count < 4096 || fontPages[font] != nil else { throw DocumentFailure.limit }
                            fontPages[font] = word == "cpg" ? number : (number == 1 ? state.codePage : charsets[number] ?? 0)
                        }
                    case "uc":
                        guard let number, (0...16).contains(number) else { throw DocumentFailure.invalid }
                        state.fallback = number
                    case "u":
                        guard let number, (-32768...65535).contains(number) else { throw DocumentFailure.invalid }
                        skip = 0
                        emit(UInt16(truncatingIfNeeded: number))
                        skip = state.fallback
                    case "bin":
                        guard let number, number >= 0, number <= bytes.count - i else { throw DocumentFailure.invalid }
                        i += number
                    case "upr": state.alternate = true
                    case "ansicpg":
                        guard let number, number > 0 else { throw DocumentFailure.invalid }
                        state.codePage = number
                    default: break
                    }
                }
            default: try ansi(byte)
            }
        }
        throw DocumentFailure.invalid
    }
}

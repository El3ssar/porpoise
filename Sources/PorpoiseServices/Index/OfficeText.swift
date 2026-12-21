import CLibArchive
import Darwin
import Foundation

enum OfficeText {
    struct CompoundFile: Error {}

    static func extract(fd: Int32, size: Int64, ext: String, cancelled: () -> Bool) throws -> DocumentBody {
        if ["docx", "xlsx", "pptx"].contains(ext), size >= 8 {
            // Password-protected OOXML uses the same container as legacy Office.
            var signature = [UInt8](repeating: 0, count: 8)
            guard pread(fd, &signature, 8, 0) == 8 else { throw DocumentFailure.invalid }
            if signature == [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1] { throw CompoundFile() }
        }
        let entries = try checkDirectory(fd: fd, size: size)
        var remaining = min(32 * 1024 * 1024, Int(size) * 200)
        func load(_ paths: Set<String>) throws -> [String: Data] {
            try unpack(fd: fd, entries: entries, paths: paths, remaining: &remaining, cancelled: cancelled)
        }
        return try withoutActuallyEscaping(cancelled) { check in
            let xml = OfficeXML(cancelled: check)
            // XMLParser may leave autoreleased delegate references behind.
            defer { xml.cancelled = { true } }
            var parts = [String: Data]()
            func parse(_ path: String, _ root: String) throws {
                guard let data = parts[path] else { throw DocumentFailure.invalid }
                try xml.parse(data, root: root, part: path)
            }
            switch ext {
            case "odt", "ods", "odp":
                parts = try load(["mimetype", "META-INF/manifest.xml", "content.xml"])
                let kind = ext == "odt" ? "text" : ext == "ods" ? "spreadsheet" : "presentation"
                guard parts["mimetype"] == Data("application/vnd.oasis.opendocument.\(kind)".utf8)
                else { throw DocumentFailure.invalid }
                xml.kind = kind
                try parse("META-INF/manifest.xml", "manifest")
                try parse("content.xml", "document-content")
            default:
                // OPC part names are producer-defined. Resolve the package root
                // before inflating the main part and its own relationship map.
                let excel = ext == "xlsx"
                parts = try load(["[Content_Types].xml", "_rels/.rels"])
                try parse("[Content_Types].xml", "Types")
                try parse("_rels/.rels", "Relationships")
                let roots = xml.targets.values.filter { $0.type == "officeDocument" }
                let kind = ext == "docx" ? "wordprocessingml.document" : excel ? "spreadsheetml.sheet" : "presentationml.presentation"
                guard roots.count == 1, let main = roots.first?.path, let name = main.split(separator: "/").last,
                    xml.contentType(main) == "application/vnd.openxmlformats-officedocument.\(kind).main+xml"
                else { throw DocumentFailure.invalid }
                let relationships = String(main.dropLast(name.count)) + "_rels/\(name).rels"
                parts = try load([main, relationships])
                try parse(main, ext == "docx" ? "document" : excel ? "workbook" : "presentation")
                if ext == "docx" && parts[relationships] == nil { return xml.body }
                try parse(relationships, "Relationships")
                var selected = [(path: String, root: String)]()
                var seen = Set<String>()
                if ext == "docx" {
                    for id in xml.targets.keys.sorted() {
                        guard let target = xml.targets[id] else { continue }
                        let root: String
                        switch target.type {
                        case "header" where xml.references["header"]?.contains(id) == true: root = "hdr"
                        case "footer" where xml.references["footer"]?.contains(id) == true: root = "ftr"
                        case "footnotes", "endnotes": root = target.type
                        default: continue
                        }
                        guard seen.insert(target.path).inserted else { continue }
                        guard seen.count <= DocumentReader.pageLimit else { throw DocumentFailure.limit }
                        selected.append((target.path, root))
                    }
                } else {
                    if excel {
                        for target in xml.targets.values where target.type == "sharedStrings" {
                            guard selected.isEmpty else { throw DocumentFailure.invalid }
                            selected.append((target.path, "sst"))
                        }
                    }
                    for id in xml.order {
                        guard let target = xml.targets[id] else { throw DocumentFailure.invalid }
                        if excel && ["chartsheet", "dialogsheet"].contains(target.type) { continue }
                        guard target.type == (excel ? "worksheet" : "slide") else { throw DocumentFailure.invalid }
                        let path = target.path
                        guard seen.insert(path).inserted else { throw DocumentFailure.invalid }
                        selected.append((path, excel ? "worksheet" : "sld"))
                    }
                }
                if !selected.isEmpty {
                    parts = try load(Set(selected.map { $0.path }))
                    for part in selected { try parse(part.path, part.root) }
                }
            }
            return xml.body
        }
    }

    // The seekable reader indexes the directory before returning the first
    // member. Bound that allocation up front and reject split and ZIP64 archives.
    private static func checkDirectory(fd: Int32, size: Int64) throws -> Int {
        let length = min(Int(size), 65535 + 22)
        var tail = Data(count: length)
        let n = tail.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            pread(fd, bytes.baseAddress!, length, size - Int64(length))
        }
        guard n == length, let end = tail.range(of: Data([80, 75, 5, 6]), options: .backwards),
            end.lowerBound + 22 <= length
        else { throw DocumentFailure.invalid }
        func word(_ offset: Int) -> Int {
            let i = end.lowerBound + offset
            return Int(tail[i]) | (Int(tail[i + 1]) << 8)
        }
        let entries = word(10)
        let bytes = word(12) | (word(14) << 16)
        let start = word(16) | (word(18) << 16)
        guard word(4) == 0, word(6) == 0, word(8) == entries,
            end.lowerBound + 22 + word(20) == length,
            start + bytes == Int(size) - length + end.lowerBound
        else { throw DocumentFailure.invalid }
        guard (1...2048).contains(entries), bytes <= 2 * 1024 * 1024 else { throw DocumentFailure.limit }
        return entries
    }

    static let partLimit = 8 * 1024 * 1024

    // Validate every member on each pass, even if its data is skipped.
    private static func unpack(
        fd: Int32, entries: Int, paths: Set<String>, remaining: inout Int,
        cancelled: () -> Bool
    ) throws -> [String: Data] {
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw DocumentFailure.invalid }
        guard let archive = archive_read_new() else { throw DocumentFailure.invalid }
        defer { archive_read_free(archive) }
        guard archive_read_support_format_zip_seekable(archive) == 0,
            archive_read_open_fd(archive, fd, 32768) == 0
        else { throw DocumentFailure.invalid }
        var names = Set<String>()
        var parts = [String: Data]()
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            if cancelled() { throw CancellationError() }
            var entry: OpaquePointer?
            let status = archive_read_next_header(archive, &entry)
            if status == 1 {
                guard names.count == entries else { throw DocumentFailure.invalid }
                return parts
            }
            guard status == 0, let entry, let raw = archive_entry_pathname_utf8(entry),
                let name = String(validatingUTF8: raw), safe(name),
                names.insert(name).inserted, names.count <= 2048,
                archive_entry_symlink(entry) == nil,
                archive_entry_hardlink(entry) == nil, !name.lowercased().hasSuffix("vbaproject.bin")
            else { throw DocumentFailure.invalid }
            guard archive_entry_is_encrypted(entry) == 0 else { throw DocumentFailure.encrypted }
            let length = archive_entry_size(entry)
            guard archive_entry_size_is_set(entry) != 0, length >= 0 else { throw DocumentFailure.invalid }
            if archive_entry_filetype(entry) == S_IFDIR && length == 0 { continue }
            guard archive_entry_filetype(entry) == S_IFREG else { throw DocumentFailure.invalid }
            guard paths.contains(name) else {
                guard archive_read_data_skip(archive) == 0 else { throw DocumentFailure.invalid }
                continue
            }
            guard length <= remaining, length <= partLimit else { throw DocumentFailure.limit }
            remaining -= Int(length)
            var data = Data()
            var count = 0
            while true {
                if cancelled() { throw CancellationError() }
                let n = archive_read_data(archive, &buffer, buffer.count)
                if n == 0 { break }
                guard n > 0, count + n <= length else { throw DocumentFailure.invalid }
                count += n
                data.append(contentsOf: buffer.prefix(n))
            }
            guard count == length else { throw DocumentFailure.invalid }
            parts[name] = data
        }
    }

    // A source such as word/document.xml owns word/_rels/document.xml.rels.
    // Resolve only within the package, never against a filesystem or URL.
    static func resolve(_ target: String, relationships: String) throws -> String {
        guard target.utf8.count <= 512, !target.contains("//"), !target.contains(":"),
            !target.contains("\\")
        else { throw DocumentFailure.invalid }
        var components = Array(relationships.split(separator: "/").dropLast(2))
        if target.hasPrefix("/") { components.removeAll() }
        for component in target.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                guard components.popLast() != nil else { throw DocumentFailure.invalid }
            default: components.append(component)
            }
        }
        let path = components.joined(separator: "/")
        guard safe(path) else { throw DocumentFailure.invalid }
        return path
    }

    static func safe(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 512, !path.hasPrefix("/"),
            !path.contains("\\"), !path.contains(":"), !path.contains("//")
        else { return false }
        let components = path.split(separator: "/")
        return components.count <= 32 && !components.contains(".") && !components.contains("..")
    }
}

final class OfficeXML: NSObject, XMLParserDelegate {
    var cancelled: () -> Bool
    var body = DocumentBody()
    var kind = ""
    var targets = [String: (type: String, path: String)]()
    private var overrides = [String: String]()
    private var defaults = [String: String]()

    func contentType(_ path: String) -> String? {
        overrides["/" + path] ?? defaults[(path as NSString).pathExtension.lowercased()]
    }

    var order = [String]()
    var references = [String: Set<String>]()
    private var tableStyle: String?
    private var hiddenTables = Set<String>()
    private var paragraphs = [(depth: Int, start: Int)]()
    private var isWord = false
    private var shared = [String]()
    private var cellType = ""
    private var value = ""
    private var root = ""
    private var relationshipPart = ""
    private var stack = [String]()
    private var ignoredDepth: Int?
    private var hiddenRunDepth: Int?
    private var pages = 0
    private var softBreaks = 0
    private var failure: Error?
    private var sawRoot = false

    init(cancelled: @escaping () -> Bool) { self.cancelled = cancelled }

    func parse(_ data: Data, root: String, part: String = "") throws {
        if cancelled() { throw CancellationError() }
        // Even a minimal <x/> needs four bytes. The part and aggregate
        // byte limits bound element counts without penalizing dense sheets.
        guard data.count <= OfficeText.partLimit else { throw DocumentFailure.limit }
        // Reject DTDs before the parser can expand internal entities. Only accept
        // UTF-8 input, excluding alternate wide encodings of the declaration.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
            data.range(of: Data("<!DOCTYPE".utf8)) == nil,
            data.range(of: Data("<!ENTITY".utf8)) == nil
        else { throw DocumentFailure.invalid }
        isWord = ["document", "hdr", "ftr", "footnotes", "endnotes"].contains(root)
        self.root = root
        sawRoot = false
        if root == "Relationships" {
            relationshipPart = part
            targets.removeAll()
        }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        let success = parser.parse()
        if let failure { throw failure }
        guard success, parser.parserError == nil, sawRoot, stack.isEmpty else { throw DocumentFailure.invalid }
    }

    private func process(_ parser: XMLParser, _ action: () throws -> Void) {
        guard failure == nil else { return }
        do {
            if cancelled() { throw CancellationError() }
            try action()
        } catch {
            failure = error
            parser.abortParsing()
        }
    }

    private func local(_ name: String) -> String {
        String(name.split(separator: ":").last ?? "")
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes a: [String: String] = [:]
    ) {
        process(parser) {
            guard stack.count < 96, a.count <= 128, elementName.utf8.count <= 256
            else { throw DocumentFailure.limit }
            let tag = local(elementName)
            if stack.isEmpty {
                guard tag == root, !sawRoot else { throw DocumentFailure.invalid }
                sawRoot = true
            }
            stack.append(tag)
            if ignoredDepth != nil { return }
            // A presentation slide can have both an unqualified numeric id
            // and a qualified relationship id. Prefixes are producer-defined.
            func qualified(_ name: String) -> String? {
                a.first { !$0.key.hasPrefix("xmlns:") && $0.key.hasSuffix(":" + name) }?.value
            }
            if root == "document-content" {
                switch tag {
                case "image", "image-map", "event-listeners", "contour-path", "contour-polygon":
                    ignoredDepth = stack.count
                    return
                case "title", "desc":
                    if tag == "desc" || elementName.hasPrefix("svg:") || stack.dropLast().last == "frame" {
                        ignoredDepth = stack.count
                        return
                    }
                case "style":
                    tableStyle = qualified("family") == "table" ? qualified("name") : nil
                case "table-properties":
                    if let tableStyle, ["false", "0"].contains(qualified("display") ?? "") {
                        hiddenTables.insert(tableStyle)
                    }
                case "p", "h":
                    if inParagraph { paragraphs.append((stack.count, body.data.count)) }
                case "hidden-paragraph":
                    // The marker can follow visible runs in the same paragraph.
                    if ["true", "1"].contains(qualified("is-hidden") ?? ""), let paragraph = paragraphs.popLast() {
                        body.data.removeSubrange(paragraph.start...)
                        ignoredDepth = paragraph.depth
                        return
                    }
                default: break
                }
                if (tag == "table" && hiddenTables.contains(qualified("style-name") ?? ""))
                    || (tag == "table-row" && ["collapse", "filter"].contains(qualified("visibility") ?? ""))
                    || (tag == "page" && qualified("visibility") == "hidden")
                    || (tag == "section" && (qualified("display") == "none" || qualified("is-hidden") == "true"))
                    || (tag == "hidden-text" && ["true", "1"].contains(qualified("is-hidden") ?? ""))
                {
                    ignoredDepth = stack.count
                    return
                }
            }
            if isWord {
                switch tag {
                case "headerReference", "footerReference", "footnoteReference", "endnoteReference":
                    if let id = qualified("id"), hiddenRunDepth == nil {
                        references[String(tag.dropLast("Reference".count)), default: []].insert(id)
                    }
                case "footnote", "endnote":
                    if references[tag]?.contains(qualified("id") ?? "") != true {
                        ignoredDepth = stack.count
                        return
                    }
                case "vanish":
                    if hiddenRunDepth == nil, stack.suffix(3).elementsEqual(["r", "rPr", "vanish"]),
                        !["0", "false", "off"].contains(qualified("val") ?? "")
                    {
                        hiddenRunDepth = stack.count - 2
                    }
                case "tab":
                    // Paragraph properties declare tab stops without emitting text.
                    if stack.dropLast().last == "r" && inParagraph { try body.append("\t") }
                case "br", "cr": if inParagraph { try body.append("\n") }
                default: break
                }
            }
            if [
                "annotation", "notes", "del", "moveFrom", "rPh", "script", "scripts", "binary-data",
                "tracked-changes", "Fallback", "extLst", "metadata",
            ].contains(tag)
                || (tag == "row" && ["1", "true"].contains(a["hidden"] ?? ""))
                || (tag == "sld" && ["0", "false"].contains(a["show"] ?? ""))
                || (tag == "table" && a["table:display"] == "false")
            {
                ignoredDepth = stack.count
                return
            }
            switch (root, tag) {
            case ("manifest", "encryption-data"): throw DocumentFailure.encrypted
            case ("Types", "Override"), ("Types", "Default"):
                guard let type = a["ContentType"]?.lowercased(), !type.contains("macroenabled"),
                    !type.contains("vbaproject")
                else { throw DocumentFailure.invalid }
                if tag == "Override" {
                    guard let path = a["PartName"], overrides[path] == nil else { throw DocumentFailure.invalid }
                    overrides[path] = type
                } else {
                    guard let ext = a["Extension"]?.lowercased(), defaults[ext] == nil else { throw DocumentFailure.invalid }
                    defaults[ext] = type
                }
            case ("Relationships", "Relationship"):
                // Relationship targets are identifiers in the in-memory map only.
                guard a["TargetMode"] != "External" else { return }
                guard let type = a["Type"]?.split(separator: "/").last else { throw DocumentFailure.invalid }
                switch type {
                case "officeDocument", "header", "footer", "footnotes", "endnotes",
                    "worksheet", "chartsheet", "dialogsheet", "slide", "sharedStrings":
                    guard let id = a["Id"], targets[id] == nil, let target = a["Target"]
                    else { throw DocumentFailure.invalid }
                    let path = try OfficeText.resolve(target, relationships: relationshipPart)
                    targets[id] = (String(type), path)
                default: break
                }
            case ("workbook", "sheet"), ("presentation", "sldId"):
                if ["hidden", "veryHidden"].contains(a["state"] ?? "") { return }
                guard let id = qualified("id") else { throw DocumentFailure.invalid }
                guard order.count < DocumentReader.pageLimit else { throw DocumentFailure.limit }
                order.append(id)
            case ("document-content", "page") where kind == "presentation",
                ("document-content", "table") where stack.dropLast().last == "spreadsheet":
                pages += 1
                guard pages <= DocumentReader.pageLimit else { throw DocumentFailure.limit }
            case ("document-content", "soft-page-break"):
                // Layout hints cost one XML event each, without opening another sheet or slide.
                softBreaks += 1
                guard softBreaks <= 8192 else { throw DocumentFailure.limit }
            case ("document-content", "s") where inParagraph:
                guard let count = Int(qualified("c") ?? "1"), (1...4096).contains(count) else { throw DocumentFailure.limit }
                try body.append(String(repeating: " ", count: count))
            case ("document-content", "tab"):
                if inParagraph { try body.append("\t") }
            case ("document-content", "line-break"), ("sld", "br"):
                if inParagraph { try body.append("\n") }
            case ("worksheet", "c"):
                cellType = a["t"] ?? "n"
                value = ""
            case ("sst", "si"): value = ""
            default: break
            }
        }
    }

    private var inParagraph: Bool {
        guard hiddenRunDepth == nil else { return false }
        // Section references in pPr still need processing, but its formatting
        // instructions never contribute paragraph text.
        if isWord && stack.contains("pPr") { return false }
        switch root {
        case "document": return stack.contains("body") && stack.contains("p")
        case "hdr", "ftr", "footnotes", "endnotes": return stack.contains("p")
        case "sld": return stack.contains("cSld") && stack.contains("p")
        case "document-content":
            // An inline frame suspends its enclosing paragraph. A nested
            // text box starts its own paragraph inside the frame.
            if let frame = stack.lastIndex(of: "frame") {
                guard stack[(frame + 1)...].contains(where: { $0 == "p" || $0 == "h" }) else { return false }
            }
            return stack.contains("body") && stack.contains(kind) && (stack.contains("p") || stack.contains("h"))
        default: return false
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        process(parser) {
            guard ignoredDepth == nil else { return }
            let textRun = stack.last == "t" && (stack.contains("r") || (root == "sld" && stack.contains("fld")))
            if inParagraph && (root == "document-content" || textRun) {
                try body.append(string)
            } else if root == "sst" && stack.last == "t" && stack.contains("si")
                || root == "worksheet" && stack.contains("sheetData") && stack.contains("c")
                    && (stack.last == "v" || (stack.last == "t" && stack.contains("is")))
            {
                guard value.utf8.count + string.utf8.count <= DocumentBody.limit else { throw DocumentFailure.limit }
                value += string
            }
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        process(parser) {
            guard let tag = stack.last else { throw DocumentFailure.invalid }
            defer { stack.removeLast() }
            if hiddenRunDepth == stack.count { hiddenRunDepth = nil }
            if let depth = ignoredDepth {
                if depth == stack.count { ignoredDepth = nil }
                return
            }
            if root == "document-content" {
                if tag == "style" { tableStyle = nil }
                if paragraphs.last?.depth == stack.count { paragraphs.removeLast() }
            }
            if (tag == "p" || tag == "h") && inParagraph {
                try body.append("\n")
            } else if root == "sst" && tag == "si" {
                shared.append(value)
            } else if root == "worksheet" && tag == "c" && stack.contains("sheetData") {
                if cellType == "s" {
                    guard let index = Int(value), shared.indices.contains(index) else { throw DocumentFailure.invalid }
                    try body.append(shared[index])
                } else {
                    try body.append(value)
                }
                try body.append("\t")
            } else if root == "worksheet" && tag == "row" {
                try body.append("\n")
            }
        }
    }
}

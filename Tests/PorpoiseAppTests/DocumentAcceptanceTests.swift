#if M6_DOCUMENTS
import CoreGraphics
import CoreText
import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices
@testable import Porpoise

struct DocumentAcceptanceTests {
    init() { DocumentReaders.install() }

    @Test(arguments: ["doc", "xls", "ppt"])
    func unsupportedLegacyOfficeIsReported(_ ext: String) throws {
        let scratch = try Scratch()
        let file = try scratch.file("old." + ext, phrase)
        let result = ContentScanner.scan(file, query: phrase, regex: false, cancelled: { false })
        #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
    }

    private static let formats = ["pdf", "docx", "xlsx", "pptx", "odt", "ods", "odp", "rtf"]
    private let phrase = "Harbor 7462"

    @Test(arguments: formats)
    func searchesDocumentBodyOnly(_ format: String) throws {
        let scratch = try Scratch()
        let url = scratch.path("FilenameDecoy." + format)
        switch format {
        case "pdf": try pdf(url)
        case "rtf": try scratch.file(url.lastPathComponent, #"{\rtf1\ansi Harbor \b 7462\b0\par}"#)
        case "odt", "ods", "odp": try openDocument(scratch, url)
        default: try office(scratch, url)
        }

        for (query, regex) in [("Harbor", false), (#"Harbor [0-9]{4}"#, true)] {
            let hit = ContentScanner.scan(url, query: query, regex: regex, cancelled: { false })
            #expect(hit.skipReason == nil)
            #expect(hit.snippet?.contains(phrase) == true)
        }
        let miss = ContentScanner.scan(url, query: "FilenameDecoy", regex: false, cancelled: { false })
        #expect(miss.snippet == nil && miss.skipReason == nil)
    }

    @Test(arguments: formats)
    func rejectsBrokenContainersRatherThanReadingRawBytes(_ format: String) throws {
        let scratch = try Scratch()
        let file = try scratch.file("broken." + format, "not a document " + phrase)
        let result = ContentScanner.scan(file, query: phrase, regex: false, cancelled: { false })
        #expect(result.snippet == nil)
        #expect(result.skipReason?.isEmpty == false)
    }

    @Test func noOCRForScannedPages() throws {
        let scratch = try Scratch()
        let file = scratch.path("scan.pdf")
        try pdf(file, imageOnly: true)
        let result = ContentScanner.scan(file, query: phrase, regex: false, cancelled: { false })
        #expect(result.snippet == nil)
        #expect(result.skipReason?.isEmpty == false)
    }

    private func pdf(_ url: URL, imageOnly: Bool = false) throws {
        var box = CGRect(x: 0, y: 0, width: 250, height: 100)
        let page = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        page.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        let text = NSAttributedString(string: phrase, attributes: [.init(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(text)
        func draw(_ context: CGContext) {
            context.textPosition = CGPoint(x: 15, y: 40)
            CTLineDraw(line, context)
        }
        if imageOnly {
            let bitmap = try #require(
                CGContext(
                    data: nil, width: 250, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            draw(bitmap)
            page.draw(try #require(bitmap.makeImage()), in: box)
        } else {
            draw(page)
        }
        page.endPDFPage()
        page.closePDF()
    }

    private func pack(_ scratch: Scratch, _ url: URL, files: [String]) throws {
        let zip = scratch.path("fixture.zip")
        // Keep the mimetype first and uncompressed for OpenDocument, compress all XML.
        if files.first == "mimetype" {
            try run("/usr/bin/zip", ["-qX0", zip.path, "mimetype"], in: scratch.url)
        }
        try run("/usr/bin/zip", ["-qX", zip.path] + files.filter { $0 != "mimetype" }, in: scratch.url)
        try FileManager.default.moveItem(at: zip, to: url)
    }

    private func openDocument(_ s: Scratch, _ url: URL) throws {
        let od = "urn:oasis:names:tc:opendocument:xmlns:"
        let kind: String
        let body: String
        let p = "<text:p>\(phrase)</text:p>"
        switch url.pathExtension {
        case "ods":
            kind = "spreadsheet"
            body = """
                <table:table table:name="Sheet1"><table:table-row>
                <table:table-cell office:value-type="string">\(p)</table:table-cell>
                </table:table-row></table:table>
                """
        case "odp":
            kind = "presentation"
            body = """
                <draw:page draw:name="Slide1" draw:master-page-name="Default">
                <draw:frame><draw:text-box>\(p)</draw:text-box></draw:frame></draw:page>
                """
        default:
            kind = "text"
            body = p
        }
        let mime = "application/vnd.oasis.opendocument." + kind
        try s.file("mimetype", mime)
        try s.file(
            "META-INF/manifest.xml",
            """
            <manifest:manifest xmlns:manifest="\(od)manifest:1.0" manifest:version="1.2">
            <manifest:file-entry manifest:full-path="/" manifest:media-type="\(mime)"/>
            <manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>
            </manifest:manifest>
            """)
        try s.file(
            "content.xml",
            """
            <office:document-content xmlns:office="\(od)office:1.0" xmlns:text="\(od)text:1.0"
             xmlns:table="\(od)table:1.0" xmlns:draw="\(od)drawing:1.0" office:version="1.2">
            <office:body><office:\(kind)>\(body)</office:\(kind)></office:body></office:document-content>
            """)
        try pack(s, url, files: ["mimetype", "META-INF/manifest.xml", "content.xml"])
    }

    private func office(_ s: Scratch, _ url: URL) throws {
        let schema = "http://schemas.openxmlformats.org/"
        let rel = schema + "officeDocument/2006/relationships"
        let package = schema + "package/2006/"
        var files = [String]()
        var overrides = ""
        func relation(_ path: String, _ type: String, _ target: String) throws {
            try s.file(
                path,
                """
                <Relationships xmlns="\(package)relationships">
                <Relationship Id="rId1" Type="\(rel)/\(type)" Target="\(target)"/></Relationships>
                """)
            files.append(path)
        }
        func part(_ path: String, _ type: String, _ xml: String) throws {
            try s.file(path, xml)
            files.append(path)
            overrides += """
                <Override PartName="/\(path)" ContentType="application/vnd.openxmlformats-officedocument.\(type)+xml"/>
                """
        }
        switch url.pathExtension {
        case "docx":
            try relation("_rels/.rels", "officeDocument", "word/document.xml")
            try part(
                "word/document.xml", "wordprocessingml.document.main",
                """
                <w:document xmlns:w="\(schema)wordprocessingml/2006/main"><w:body>
                <w:p><w:r><w:t>\(phrase)</w:t></w:r></w:p></w:body></w:document>
                """)
        case "xlsx":
            let ns = schema + "spreadsheetml/2006/main"
            try relation("_rels/.rels", "officeDocument", "xl/workbook.xml")
            try relation("xl/_rels/workbook.xml.rels", "worksheet", "worksheets/sheet1.xml")
            try part(
                "xl/workbook.xml", "spreadsheetml.sheet.main",
                """
                <workbook xmlns="\(ns)" xmlns:r="\(rel)"><sheets>
                <sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>
                """)
            try part(
                "xl/worksheets/sheet1.xml", "spreadsheetml.worksheet",
                """
                <worksheet xmlns="\(ns)"><sheetData><row r="1">
                <c r="A1" t="inlineStr"><is><t>\(phrase)</t></is></c></row></sheetData></worksheet>
                """)
        default:
            let ns = schema + "presentationml/2006/main"
            try relation("_rels/.rels", "officeDocument", "ppt/presentation.xml")
            try relation("ppt/_rels/presentation.xml.rels", "slide", "slides/slide1.xml")
            try part(
                "ppt/presentation.xml", "presentationml.presentation.main",
                """
                <p:presentation xmlns:p="\(ns)" xmlns:r="\(rel)"><p:sldIdLst>
                <p:sldId id="256" r:id="rId1"/></p:sldIdLst>
                <p:notesSz cx="6858000" cy="9144000"/></p:presentation>
                """)
            try part(
                "ppt/slides/slide1.xml", "presentationml.slide",
                """
                <p:sld xmlns:p="\(ns)" xmlns:a="\(schema)drawingml/2006/main"><p:cSld><p:spTree>
                <p:nvGrpSpPr><p:cNvPr id="1" name="Group"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>
                <p:sp><p:nvSpPr><p:cNvPr id="2" name="Box"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>
                <p:spPr/><p:txBody><a:bodyPr/><a:p><a:r><a:t>\(phrase)</a:t></a:r></a:p></p:txBody>
                </p:sp></p:spTree></p:cSld></p:sld>
                """)
        }
        try s.file(
            "[Content_Types].xml",
            """
            <Types xmlns="\(package)content-types">
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
            <Default Extension="xml" ContentType="application/xml"/>\(overrides)</Types>
            """)
        try pack(s, url, files: ["[Content_Types].xml"] + files)
    }
}
#endif

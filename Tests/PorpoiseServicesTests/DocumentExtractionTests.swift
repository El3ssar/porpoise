import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct DocumentExtractionTests {
    private func scan(
        _ file: URL, _ query: String = "Harbor", regex: Bool = false,
        reader: DocumentReader.Selection, cancelled: () -> Bool = { false }
    ) -> ContentScanResult {
        ContentScanner.scan(file, query: query, regex: regex, reader: reader, cancelled: cancelled)
    }

    private func expectSkip(_ result: ContentScanResult) {
        #expect(result.snippet == nil)
        #expect(result.skipReason?.isEmpty == false)
    }

    @Test func explicitReaderAndNoReaderAreIndependentOfAppStartup() throws {
        let scratch = try Scratch()
        let file = try scratch.file("pages.pdf", "%PDF-1.7\nRawDecoy\n%%EOF")
        let fake = DocumentReader.Selection.custom { _, _, emit in
            try emit("First page")
            try emit("Harbor 7462")
        }
        let hit = scan(file, reader: fake)
        #expect(hit.snippet?.contains("First page\nHarbor 7462") == true)
        #expect(scan(file, "RawDecoy", reader: fake).snippet == nil)
        let missing = scan(file, reader: .none)
        expectSkip(missing)
        #expect(missing.skipReason?.contains("reader") == true)
        expectSkip(
            scan(
                file,
                reader: .custom { _, _, emit in
                    try emit("Harbor")
                    throw CocoaError(.fileReadCorruptFile)
                }))
        expectSkip(
            scan(
                file,
                reader: .custom { _, _, emit in
                    for _ in 0...DocumentReader.pageLimit { try emit("Harbor") }
                }))
        expectSkip(
            scan(
                file,
                reader: .custom { _, _, emit in
                    try emit("Harbor")
                    try emit(String(repeating: "a", count: DocumentBody.limit))
                }))
    }

    @Test func changedDuringExtraction() throws {
        let scratch = try Scratch()
        let file = try scratch.file("edit.pdf", "%PDF-1.4\n%%EOF")
        let result = scan(
            file,
            reader: .custom { _, _, emit in
                try emit("Harbor")
                try Data("replacement".utf8).write(to: file, options: .atomic)
            })
        expectSkip(result)
        #expect(result.skipReason?.contains("changed") == true)
    }

    @Test func rtfRoutingAndEdits() throws {
        let scratch = try Scratch()
        let file = try scratch.file("body.RTF", #"{\rtf1\ansi{\info{\title Decoy}}Har{\b bor} \u55?46\'32\par}"#)
        #expect(scan(file, #"Harbor \d+"#, regex: true, reader: .none).snippet?.contains("Harbor 7462") == true)
        let miss = scan(file, "Decoy", reader: .none)
        #expect(miss.snippet == nil && miss.skipReason == nil)
        try scratch.file("body.RTF", #"{\rtf1 Revised}"#)
        #expect(scan(file, reader: .none).snippet == nil)
        #expect(scan(file, "Revised", reader: .none).snippet != nil)
        try scratch.file("body.RTF", #"{\rtf1 Harbor {\b broken}"#)
        expectSkip(scan(file, reader: .none))
    }

    @Test(arguments: ["\n", "\r", "\r\n"])
    func textEditParagraphs(_ newline: String) throws {
        let scratch = try Scratch()
        let text =
            #"{\rtf1\ansi{\fonttbl{\f0 \'81\'40;}}{\info \'8d}one"# + "\\" + newline
            + #"t\u119\'90o}"#
        let file = try scratch.file("text.rtf", text)
        #expect(scan(file, "one\ntwo", reader: .none).snippet?.contains("one\ntwo") == true)
        #expect(scan(file, "^two$", regex: true, reader: .none).snippet != nil)
        #expect(scan(file, "onetwo", reader: .none).snippet == nil)
    }

    @Test func unicodeRTFWithAlternateAndTrailingBytes() throws {
        let scratch = try Scratch()
        let text = #"{\rtf1\ansi\ansicpg1251 Har{\upr{Decoy}{\*\ud bor}}\u1046\'c6}"# + "\0Decoy"
        let file = try scratch.file("alternate.rtf", text)
        #expect(scan(file, "HarborЖ", reader: .none).snippet == "HarborЖ")
        #expect(scan(file, "Decoy", reader: .none).snippet == nil)
        let encoded = try scratch.file("encoded.rtf", #"{\rtf1\ansi\ansicpg1251 Harbor\'c6}"#)
        #expect(scan(encoded, "HarborЖ", reader: .none).snippet != nil)
        let unsupported = try scratch.file("multibyte.rtf", #"{\rtf1\ansi\ansicpg932 Harbor\'81\'40}"#)
        let result = scan(unsupported, reader: .none)
        expectSkip(result)
        #expect(result.skipReason?.contains("code page 932") == true)
    }

    @Test func fontCharsetFollowsGroupScope() throws {
        let scratch = try Scratch()
        let text = #"{\rtf1\ansi\ansicpg1252\deff0{\fonttbl{\f0\fcharset0 Arial;}{\f1\fcharset204 Arial;}}\f0\'c6{\f1\'c6}\'c6}"#
        let file = try scratch.file("fonts.rtf", text)
        #expect(scan(file, "ÆЖÆ", reader: .none).snippet == "ÆЖÆ")
    }

    @Test func controlGlyphsSeparateWords() throws {
        let scratch = try Scratch()
        let file = try scratch.file("control.rtf", #"{\rtf1 Harbor\'01Pier\u1?Dock}"#)
        #expect(scan(file, "Harbor Pier Dock", reader: .none).snippet == "Harbor Pier Dock")
    }

    @Test func signedHexEscapeIsInvalid() throws {
        let scratch = try Scratch()
        let file = try scratch.file("signed.rtf", #"{\rtf1 Harbor \'+1}"#)
        expectSkip(scan(file, reader: .none))
    }

    @Test func cancellationDuringTokenization() {
        let bytes = Array((#"{\rtf1 Harbor "# + String(repeating: "a", count: 60000) + "}").utf8)
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try RTFText.extract(bytes) {
                checks += 1
                return checks >= 8
            }
        }
    }

    @Test func cancellationDuringArchiveReadAndXMLCallbacks() throws {
        let scratch = try Scratch()
        let file = try pack(scratch, "docx", ["[Content_Types].xml": String(repeating: "x", count: 200000)], store: true)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        var reads = 0
        #expect(throws: CancellationError.self) {
            _ = try OfficeText.extract(fd: handle.fileDescriptor, size: size, ext: "docx") {
                reads += 1
                return reads >= 5
            }
        }
        var callbacks = 0
        let parser = OfficeXML {
            callbacks += 1
            return callbacks >= 12
        }
        let xml = "<document><body><p><r><t>Harbor</t></r></p><p><r><t>More</t></r></p></body></document>"
        #expect(throws: CancellationError.self) {
            try parser.parse(Data(xml.utf8), root: "document")
        }
        #expect(String(decoding: parser.body.data, as: UTF8.self).contains("Harbor"))
    }

    @Test func pdfCancellationAndReasons() throws {
        let scratch = try Scratch()
        let file = try scratch.file("padded.pdf", " \n%PDF-1.4\n%%EOF" + String(repeating: " ", count: 2048))
        let stop = DispatchSemaphore(value: 0)
        let result = scan(
            file,
            reader: .custom { _, _, emit in
                try emit("Harbor")
                stop.signal()
                try emit("Second")
                Issue.record("A cancelled page was accepted")
            }
        ) {
            stop.wait(timeout: .now()) == .success
        }
        #expect(result.snippet == nil && result.skipReason == nil)
        for (error, reason) in [(DocumentFailure.encrypted, "Encrypted"), (.limit, "limits")] {
            let failure = scan(file, reader: .custom { _, _, _ in throw error })
            #expect(failure.skipReason?.contains(reason) == true)
        }
        let empty = scan(file, reader: .custom { _, _, emit in try emit("") })
        #expect(empty.skipReason?.contains("no searchable text") == true)
    }

    @Test func oversizedInput() throws {
        let scratch = try Scratch()
        let file = try scratch.file("large.rtf", size: 16 * 1024 * 1024 + 1)
        let result = scan(file, reader: .none)
        expectSkip(result)
        #expect(result.skipReason?.contains("16 MiB") == true)

        let package = try scratch.file("large.pptx", size: 128 * 1024 * 1024 + 1)
        let oversized = scan(package, reader: .none)
        expectSkip(oversized)
        #expect(oversized.skipReason?.contains("128 MiB") == true)
    }

    @Test(arguments: ["pdf", "rtf"])
    func concurrentExtractionLimit(_ ext: String) {
        let gates = DocumentText.Gates()
        let gate = ext == "pdf" ? gates.pdf : gates.other
        let capacity = ext == "pdf" ? 1 : 2
        var held = 0
        defer { for _ in 0..<held { gate.signal() } }
        for _ in 0..<capacity {
            guard gate.wait(timeout: .now()) == .success else {
                Issue.record("Fewer extraction slots than expected")
                return
            }
            held += 1
        }
        // All slots are held. The next scan must poll cancellation before doing I/O.
        var polls = 0
        let result = DocumentText.scan(
            fd: -1, size: 1, ext: ext, reader: .none,
            query: "x", regex: false, gates: gates,
            cancelled: {
                polls += 1
                return polls >= 3
            }
        ) { _, _ in
            Issue.record("Read past the extraction concurrency limit")
            return 0
        }
        #expect(polls == 3 && result.skipReason == nil && result.snippet == nil)
    }

    @Test func compoundOfficeContainer() throws {
        let scratch = try Scratch()
        let file = scratch.path("protected.docx")
        try Data([0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]).write(to: file)
        let result = scan(file, reader: .none)
        expectSkip(result)
        #expect(result.skipReason?.contains("Encrypted or legacy") == true)
    }

    @Test(arguments: ["dot", "pot", "pps"])
    func ambiguousExtensionsStillStreamText(_ ext: String) throws {
        let scratch = try Scratch()
        let text = ext == "dot" ? "digraph { Harbor -> Pier }" : #"msgid "Harbor""#
        let file = try scratch.file("source." + ext, text)
        #expect(scan(file, reader: .none).snippet?.contains("Harbor") == true)
        #expect(scan(file, "Har[b]or", regex: true, reader: .none).snippet?.contains("Harbor") == true)
    }

    @Test(arguments: ["doc", "ppt", "xls", "docm", "xlsm", "pptm", "xlsb", "dotx", "xltx", "potx", "ppsx"])
    func unsupported(_ ext: String) throws {
        let scratch = try Scratch()
        expectSkip(scan(try scratch.file("old." + ext, "Harbor"), reader: .none))
    }

    private func pack(_ scratch: Scratch, _ ext: String, _ files: [String: String], store: Bool = false) throws -> URL {
        let folder = try scratch.folder("package")
        for (path, text) in files { try scratch.file("package/" + path, text) }
        let zip = scratch.path("body.zip")
        try run("/usr/bin/zip", [store ? "-qX0" : "-qX", zip.path] + files.keys.sorted(), in: folder)
        let file = scratch.path("body." + ext)
        try FileManager.default.moveItem(at: zip, to: file)
        return file
    }

    private func types(_ main: String, _ kind: String) -> String {
        """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Override PartName="/\(main)" ContentType="application/vnd.openxmlformats-officedocument.\(kind).main+xml"/>
        </Types>
        """
    }

    private func word(_ xml: String, properties: String = "") -> [String: String] {
        [
            "[Content_Types].xml": types("word/document.xml", "wordprocessingml.document"),
            "_rels/.rels": """
            <Relationships><Relationship Id="main" Type="officeDocument" Target="word/document.xml"/>
            <Relationship Id="link" Type="hyperlink" TargetMode="External" Target="https://example.invalid/Decoy"/>
            </Relationships>
            """,
            "word/document.xml": """
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
            <w:body><w:p>\(properties)<w:r><w:t>Har</w:t></w:r><w:r><w:t>bor</w:t></w:r>\(xml)</w:p></w:body></w:document>
            """,
            "docProps/core.xml": "<title>Decoy</title>",
        ]
    }

    @Test func relocatedWorkbookAndSheet() throws {
        let scratch = try Scratch()
        let main = "books/second.xml"
        let schema = "http://schemas.openxmlformats.org/"
        let rel = schema + "officeDocument/2006/relationships"
        let ns = schema + "spreadsheetml/2006/main"
        let files = [
            "[Content_Types].xml": types(main, "spreadsheetml.sheet").replacingOccurrences(
                of: "</Types>",
                with: """
                    <Override PartName="/data/one.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
                    </Types>
                    """),
            "_rels/.rels": """
            <Relationships xmlns="\(schema)package/2006/relationships">
            <Relationship Id="main" Type="\(rel)/officeDocument" Target="/\(main)"/></Relationships>
            """,
            main: """
            <workbook xmlns="\(ns)" xmlns:r="\(rel)"><sheets>
            <sheet name="First" sheetId="1" r:id="sheet"/></sheets></workbook>
            """,
            "books/_rels/second.xml.rels": """
            <Relationships xmlns="\(schema)package/2006/relationships">
            <Relationship Id="sheet" Type="\(rel)/worksheet" Target="../data/one.xml"/></Relationships>
            """,
            "data/one.xml": """
            <worksheet xmlns="\(ns)"><sheetData><row r="1">
            <c r="A1" t="inlineStr"><is><t>Harbor</t></is></c></row></sheetData></worksheet>
            """,
        ]
        let file = try pack(scratch, "xlsx", files)
        #expect(scan(file, reader: .none).snippet?.contains("Harbor") == true)
    }

    @Test func wordTabStopsDoNotIndentParagraphs() throws {
        let scratch = try Scratch()
        let files = word(
            "<w:r><w:tab/><w:t>7462</w:t></w:r>",
            properties: """
                <w:pPr><w:tabs><w:tab w:val="right" w:pos="1440"/></w:tabs></w:pPr>
                """)
        let file = try pack(scratch, "docx", files)
        let hit = scan(file, "^Harbor", regex: true, reader: .none)
        #expect(hit.snippet?.contains("Harbor\t7462") == true)
    }

    @Test func inlineRunsAndExternalLinks() throws {
        let scratch = try Scratch()
        let file = try pack(
            scratch, "docx",
            word(
                """
                <w:r><w:rPr><w:vanish/></w:rPr><w:t>Decoy</w:t></w:r>
                <w:r><w:t> 7462</w:t></w:r>
                """))
        #expect(scan(file, reader: .none).snippet?.contains("Harbor 7462") == true)
        let miss = scan(file, "Decoy", reader: .none)
        #expect(miss.snippet == nil && miss.skipReason == nil)
    }

    @Test func onlyCurrentRunPropertiesHideText() throws {
        let scratch = try Scratch()
        let file = try pack(
            scratch, "docx",
            word(
                """
                <w:r><w:rPr><w:rPrChange><w:rPr><w:vanish/></w:rPr></w:rPrChange></w:rPr>
                <w:t>Current</w:t></w:r>
                <w:r><w:drawing><w:txbxContent><w:p>
                <w:pPr><w:rPr><w:vanish/></w:rPr></w:pPr>
                <w:r><w:t>Textbox</w:t></w:r></w:p></w:txbxContent></w:drawing></w:r>
                """))
        #expect(scan(file, "Current", reader: .none).snippet != nil)
        #expect(scan(file, "Textbox", reader: .none).snippet != nil)
    }

    @Test func externalHeaderCannotSelectLocalPart() throws {
        let scratch = try Scratch()
        var files = word(
            """
            <w:sectPr xmlns:r="urn:relationships"><w:headerReference r:id="h"/></w:sectPr>
            """)
        files["word/_rels/document.xml.rels"] = """
            <Relationships><Relationship Id="h" Type="header" TargetMode="External"
            Target="header.xml"/></Relationships>
            """
        files["word/header.xml"] = "<hdr><p><r><t>ExternalHeader</t></r></p></hdr>"
        let file = try pack(scratch, "docx", files)
        #expect(scan(file, reader: .none).snippet != nil)
        let miss = scan(file, "ExternalHeader", reader: .none)
        #expect(miss.snippet == nil && miss.skipReason == nil)
    }

    @Test func unrelatedXMLDoesNotConsumeExpansionBudget() throws {
        let scratch = try Scratch()
        var files = word("")
        files["customXml/item1.xml"] = "<item>" + String(repeating: "x", count: OfficeText.partLimit) + "</item>"
        let file = try pack(scratch, "docx", files)
        #expect(scan(file, reader: .none).snippet?.contains("Harbor") == true)
    }

    @Test func mediaDoesNotConsumeXMLBudget() throws {
        let scratch = try Scratch()
        var files = word("")
        files["word/media/photo.jpg"] = String(repeating: "x", count: 17 * 1024 * 1024)
        let file = try pack(scratch, "docx", files, store: true)
        #expect(scan(file, reader: .none).snippet?.contains("Harbor") == true)
    }

    @Test func inlineImageDescriptionsAreNotParagraphText() throws {
        let scratch = try Scratch()
        let file = try pack(
            scratch, "odt",
            [
                "mimetype": "application/vnd.oasis.opendocument.text",
                "META-INF/manifest.xml": "<manifest/>",
                "content.xml": """
                <document-content xmlns:draw="urn:draw" xmlns:text="urn:text"
                    xmlns:svg="urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0">
                <body><text><text:p>Har<draw:frame><draw:image/><svg:title>Decoy</svg:title>
                <svg:desc>Decoy description</svg:desc></draw:frame>bor</text:p></text></body>
                </document-content>
                """,
            ])
        #expect(scan(file, reader: .none).snippet?.contains("Harbor") == true)
        let miss = scan(file, "Decoy", reader: .none)
        #expect(miss.snippet == nil && miss.skipReason == nil)
    }

    @Test func encryptedOpenDocumentCannotPublishPlaintext() throws {
        let scratch = try Scratch()
        let file = try pack(
            scratch, "odt",
            [
                "mimetype": "application/vnd.oasis.opendocument.text",
                "META-INF/manifest.xml": "<manifest><file-entry><encryption-data/></file-entry></manifest>",
                "content.xml": "<document-content><body><text><p>Harbor</p></text></body></document-content>",
            ])
        let result = scan(file, reader: .none)
        expectSkip(result)
        #expect(result.skipReason?.contains("Encrypted") == true)
    }

    @Test func denseWorksheetsWithinByteBudget() throws {
        let parser = OfficeXML(cancelled: { false })
        let rows = String(repeating: "<row><c><v>1</v></c></row>", count: 100_000)
        let part = Data(("<worksheet><sheetData>" + rows + "</sheetData></worksheet>").utf8)
        try parser.parse(part, root: "worksheet")
        try parser.parse(part, root: "worksheet")
        #expect(parser.body.data.count == 600_000)
    }

    @Test func workbookOrderAndReferencedStringsOnly() throws {
        let scratch = try Scratch()
        let file = try pack(
            scratch, "xlsx",
            [
                "[Content_Types].xml": types("xl/workbook.xml", "spreadsheetml.sheet"),
                "_rels/.rels": """
                <Relationships><Relationship Id="main" Type="officeDocument" Target="xl/workbook.xml"/></Relationships>
                """,
                "xl/workbook.xml": """
                <workbook xmlns:rel="urn:relationships"><sheets><sheet rel:id="b"/><sheet rel:id="chart"/>
                <sheet rel:id="dialog"/><sheet rel:id="a"/><sheet rel:id="hidden" state="veryHidden"/></sheets></workbook>
                """,
                "customXml/item1.xml": "<text>Decoy</text>",
                "xl/_rels/workbook.xml.rels": """
                <Relationships>
                <Relationship Id="custom" Type="customXml" Target="../customXml/item1.xml"/>
                <Relationship Id="strings" Type="sharedStrings" Target="sharedStrings.xml"/>
                <Relationship Id="a" Type="worksheet" Target="worksheets/sheet1.xml"/>
                <Relationship Id="chart" Type="chartsheet" Target="chartsheets/chart.xml"/>
                <Relationship Id="dialog" Type="dialogsheet" Target="dialogsheets/dialog.xml"/>
                <Relationship Id="hidden" Type="worksheet" Target="worksheets/hidden.xml"/>
                <Relationship Id="b" Type="worksheet" Target="worksheets/sheet2.xml"/></Relationships>
                """,
                "xl/worksheets/hidden.xml": "<worksheet><sheetData><row><c><v>Decoy</v></c></row></sheetData></worksheet>",
                "xl/sharedStrings.xml": "<sst><si><t>Decoy</t></si><si><r><t>Har</t></r><r><t>bor</t></r></si></sst>",
                "xl/worksheets/sheet1.xml": "<worksheet><sheetData><row><c t=\"s\"><v>1</v></c></row></sheetData></worksheet>",
                "xl/worksheets/sheet2.xml":
                    "<worksheet><sheetData><row hidden=\"1\"><c><v>Decoy</v></c></row><row><c><v>7462</v></c></row></sheetData></worksheet>",
            ])
        #expect(scan(file, reader: .none).snippet?.contains("7462\t\nHarbor") == true)
        #expect(scan(file, "Decoy", reader: .none).snippet == nil)
    }

    @Test func relatedWordParts() throws {
        let scratch = try Scratch()
        var files = word(
            """
            <x:r xmlns:x="urn:word"><x:rPr><x:vanish x:val="off"/></x:rPr><x:t>Visible</x:t>
            <x:footnoteReference x:id="1"/><x:endnoteReference x:id="2"/></x:r>
            <w:sectPr xmlns:rel="urn:relationships"><w:headerReference rel:id="h"/>
            <w:footerReference rel:id="f"/></w:sectPr>
            """)
        files["word/_rels/document.xml.rels"] = """
            <Relationships>
            <Relationship Id="custom" Type="customXml" Target="../customXml/item1.xml"/>
            <Relationship Id="unused" Type="image" Target="../../outside.jpg"/>
            <Relationship Id="h" Type="header" Target="../word/header1.xml"/>
            <Relationship Id="f" Type="footer" Target="/word/footer1.xml"/>
            <Relationship Id="n" Type="footnotes" Target="footnotes.xml"/>
            <Relationship Id="e" Type="endnotes" Target="endnotes.xml"/>
            </Relationships>
            """
        files["customXml/item1.xml"] = "<text>Unused</text>"
        files["word/header1.xml"] = "<hdr><p><r><t>Masthead</t></r></p></hdr>"
        files["word/footer1.xml"] = "<ftr><p><r><t>Colophon</t></r></p></ftr>"
        files["word/footnotes.xml"] = """
            <footnotes xmlns:x="urn:word"><footnote x:id="1"><p><r><t>Source</t></r></p></footnote>
            <footnote x:id="9"><p><r><t>Unused</t></r></p></footnote></footnotes>
            """
        files["word/endnotes.xml"] = """
            <endnotes xmlns:x="urn:word"><endnote x:id="2"><p><r><t>Appendix</t></r></p></endnote></endnotes>
            """
        let file = try pack(scratch, "docx", files)
        for query in ["Visible", "Masthead", "Colophon", "Source", "Appendix"] {
            #expect(scan(file, query, reader: .none).snippet != nil)
        }
        #expect(scan(file, "Unused", reader: .none).snippet == nil)
    }

    @Test func presentationOrderFieldsAndHiddenSlides() throws {
        let scratch = try Scratch()
        let file = try pack(
            scratch, "pptx",
            [
                "[Content_Types].xml": types("ppt/presentation.xml", "presentationml.presentation"),
                "_rels/.rels": """
                <Relationships><Relationship Id="main" Type="officeDocument" Target="ppt/presentation.xml"/></Relationships>
                """,
                "ppt/presentation.xml": """
                <presentation xmlns:rel="urn:relationships"><sldIdLst>
                <sldId id="256" rel:id="b"/><sldId id="257" rel:id="c"/><sldId id="258" rel:id="a"/>
                </sldIdLst></presentation>
                """,
                "customXml/item1.xml": "<text>Decoy</text>",
                "ppt/_rels/presentation.xml.rels": """
                <Relationships>
                <Relationship Id="custom" Type="customXml" Target="../customXml/item1.xml"/>
                <Relationship Id="a" Type="slide" Target="slides/one.xml"/>
                <Relationship Id="b" Type="slide" Target="slides/two.xml"/>
                <Relationship Id="c" Type="slide" Target="slides/three.xml"/></Relationships>
                """,
                "ppt/slides/one.xml": "<sld><cSld><p><r><t>Har</t></r><fld><t>bor</t></fld></p></cSld></sld>",
                "ppt/slides/two.xml": "<sld><cSld><p><r><t>First</t></r></p></cSld></sld>",
                "ppt/slides/three.xml": "<sld show=\"0\"><cSld><p><r><t>Decoy</t></r></p></cSld></sld>",
            ])
        #expect(scan(file, reader: .none).snippet?.contains("First\nHarbor") == true)
        #expect(scan(file, "Decoy", reader: .none).snippet == nil)
    }

    @Test func discardedParagraphsStillConsumeExpansionBudget() throws {
        let scratch = try Scratch()
        let hidden = #"<p><s t:c="4096"/><hidden-paragraph t:is-hidden="true"/></p>"#
        let file = try pack(
            scratch, "odt",
            [
                "mimetype": "application/vnd.oasis.opendocument.text",
                "META-INF/manifest.xml": "<manifest/>",
                "content.xml": """
                <document-content xmlns:t="urn:text"><body><text><p>Harbor</p>
                \(String(repeating: hidden, count: 1024))</text></body></document-content>
                """,
            ], store: true)
        let result = scan(file, reader: .none)
        expectSkip(result)
        #expect(result.skipReason?.contains("limits") == true)
    }

    @Test func softPageBreaksPreserveVisibleText() throws {
        let scratch = try Scratch()
        let breaks = String(repeating: "<text:soft-page-break/>", count: 600)
        let file = try pack(
            scratch, "odt",
            [
                "mimetype": "application/vnd.oasis.opendocument.text",
                "META-INF/manifest.xml": "<manifest/>",
                "content.xml": """
                <document-content xmlns:text="urn:text"><body><text>
                \(breaks)<text:p>Har<text:hidden-paragraph/><text:hidden-text>bor</text:hidden-text></text:p>
                </text></body></document-content>
                """,
            ])
        #expect(scan(file, reader: .none).snippet?.contains("Harbor") == true)
    }

    @Test(arguments: ["odt", "ods", "odp"])
    func openDocumentVisibility(_ ext: String) throws {
        let scratch = try Scratch()
        let kind = ext == "odt" ? "text" : ext == "ods" ? "spreadsheet" : "presentation"
        let text = """
            <text:p>First</text:p>
            <text:p>Decoy<text:hidden-paragraph text:is-hidden="true"/>Decoy</text:p>
            <text:p>Har<text:hidden-text text:is-hidden="true">Decoy</text:hidden-text><text:meta>bor</text:meta></text:p>
            """
        let body: String
        switch ext {
        case "ods":
            body = """
                <table:table table:style-name="secret"><text:p>Decoy</text:p></table:table>
                <table:table><table:table-row table:visibility="collapse"><text:p>Decoy</text:p></table:table-row>
                <table:table-row><table:table-cell>\(text)</table:table-cell></table:table-row></table:table>
                """
        case "odp":
            body = """
                <draw:page presentation:visibility="hidden"><text:p>Decoy</text:p></draw:page>
                <draw:page>\(text)<presentation:notes><text:p>Decoy</text:p></presentation:notes></draw:page>
                """
        default:
            body = "<text:section text:display=\"none\"><text:p>Decoy</text:p></text:section>" + text
        }
        let file = try pack(
            scratch, ext,
            [
                "mimetype": "application/vnd.oasis.opendocument." + kind,
                "META-INF/manifest.xml": "<manifest/>",
                "content.xml": """
                <document-content xmlns:table="urn:table" xmlns:style="urn:style" xmlns:text="urn:text"
                    xmlns:draw="urn:draw" xmlns:presentation="urn:presentation">
                <automatic-styles><style:style style:name="secret" style:family="table">
                <style:table-properties table:display="false"/></style:style></automatic-styles>
                <body><\(kind)>\(body)</\(kind)></body></document-content>
                """,
            ])
        #expect(scan(file, reader: .none).snippet?.contains("First\nHarbor") == true)
        #expect(scan(file, "Decoy", reader: .none).snippet == nil)
    }

    @Test func packagePathsStayInsideArchive() throws {
        for path in ["../outside.xml", "/word/document.xml", "file:outside.xml", "word\\document.xml"] {
            #expect(!OfficeText.safe(path))
        }
        for target in ["../outside.xml", "/../outside.xml", "file:outside.xml", "word\\document.xml"] {
            #expect(throws: DocumentFailure.invalid) {
                try OfficeText.resolve(target, relationships: "_rels/.rels")
            }
        }
        // OPC absolute targets are relative to the package root.
        let path = try OfficeText.resolve("/word/header.xml", relationships: "word/_rels/document.xml.rels")
        #expect(path == "word/header.xml")
    }

    @Test(arguments: ["type", "macro", "unsafe", "escape", "expansion", "malformed", "entity", "external", "depth"])
    func rejectsWholePackage(_ problem: String) throws {
        let scratch = try Scratch()
        var files = word("")
        switch problem {
        case "type": files["[Content_Types].xml"] = types("word/document.xml", "spreadsheetml.sheet")
        case "macro": files["[Content_Types].xml"] = types("word/document.xml", "wordprocessingml.document.macroEnabled")
        case "unsafe": files["../outside.xml"] = "<text/>"
        case "escape":
            files["_rels/.rels"] = """
                <Relationships><Relationship Id="main" Type="officeDocument" Target="../word/document.xml"/></Relationships>
                """
        case "expansion": files = word("<w:r><w:t>" + String(repeating: "x", count: 2_000_000) + "</w:t></w:r>")
        case "malformed": files["word/document.xml"]! += "<broken>"
        case "entity":
            files["word/document.xml"] =
                #"<!DOCTYPE document [<!ENTITY x SYSTEM "file:///Decoy">]>"#
                + (files["word/document.xml"] ?? "")
        case "external":
            files["_rels/.rels"] = """
                <Relationships><Relationship Id="main" Type="officeDocument" TargetMode="External"
                Target="word/document.xml"/></Relationships>
                """
        default: files = word(String(repeating: "<x>", count: 100) + String(repeating: "</x>", count: 100))
        }
        let result = scan(try pack(scratch, "docx", files), reader: .none)
        expectSkip(result)
        let limited = problem == "expansion" || problem == "depth"
        #expect(result.skipReason == (limited ? "Document exceeds extraction limits" : "Corrupt or unsupported document"))
    }
}

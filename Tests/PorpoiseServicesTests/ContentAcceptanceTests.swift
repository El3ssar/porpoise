#if M6_TEXT
import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct ContentAcceptanceTests {
    @Test func literalAndPatternAreDifferent() throws {
        let scratch = try Scratch()
        let url = try scratch.file("needle.txt", "a line\nbefore CAFÉ 405 after\nno match")
        func scan(_ query: String, regex: Bool = false) -> ContentScanResult {
            ContentScanner.scan(url, query: query, regex: regex, cancelled: { false })
        }
        let literal = scan("cafe")
        #expect(literal.snippet?.contains("before CAFÉ 405 after") == true && literal.skipReason == nil)
        let pattern = scan("CAFÉ [0-9]{3}", regex: true)
        #expect(pattern.snippet?.contains("before CAFÉ 405 after") == true && pattern.skipReason == nil)
        for query in ["needle", "CAFÉ [0-9]{3}"] {
            let miss = scan(query)
            #expect(miss.snippet == nil && miss.skipReason == nil)
        }
        let malformed = scan("[", regex: true)
        #expect(malformed.snippet == nil && malformed.skipReason?.isEmpty == false)
    }

    @Test func unsupportedFilesAreDistinctFromNoMatch() throws {
        let scratch = try Scratch()
        let file = try scratch.file("plain", "needle")
        let binary = try scratch.file("binary", "a\0needle")
        let link = try scratch.symlink("shortcut", to: file.path)
        for url in [binary, link, scratch.path("missing")] {
            let result = ContentScanner.scan(url, query: "needle", regex: false, cancelled: { false })
            #expect(result.snippet == nil && result.skipReason?.isEmpty == false)
        }
    }

    @Test func crossesOldSizeAndChunkLimitsWithBoundedContext() throws {
        let scratch = try Scratch()
        let url = try scratch.file("large.log", String(repeating: "a", count: 8 * 1024 * 1024 - 2) + "📌needle tail")
        let result = ContentScanner.scan(url, query: "📌needle", regex: false, cancelled: { false })
        let context = try #require(result.snippet)
        #expect(context.contains("📌needle") && context.utf8.count <= 4096 && result.skipReason == nil)
        let stopped = ContentScanner.scan(url, query: "needle", regex: false, cancelled: { true })
        #expect(stopped.snippet == nil && stopped.skipReason == nil)
    }
}
#endif

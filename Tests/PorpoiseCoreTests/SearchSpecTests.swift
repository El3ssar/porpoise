import Foundation
import Testing

@testable import PorpoiseCore

struct SearchSpecTests {
    @Test func repeatedBoundsIntersectInEitherOrder() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let day: TimeInterval = 1_767_225_600  // 2026-01-01 UTC
        let samples: [(String, Int64, TimeInterval)] = [
            ("before", 0, day - 1), ("start", 5, day), ("end", 10, day + 86399), ("after", .max, day + 86400),
        ]
        var index = NameIndex()
        let root = index.append(name: "/test", directory: true)
        for (name, size, time) in samples { index.append(name: name, parent: root, size: size, modified: time) }
        let cases: [(String, [String])] = [
            ("size:>=10 size:>0", ["end", "after"]),
            ("size:<=5 size:<11", ["before", "start"]),
            ("size:>5 size:5", []),
            ("size:0 size:<0", []),
            ("size:>9223372036854774784 size:>=10", ["after"]),
            ("dm:>=2026-01-01 dm:>=2025-01-01", ["start", "end", "after"]),
            ("dm:<2026-01-02 dm:<=2026-01-02", ["before", "start", "end"]),
            ("dm:2026-01-01 dm:>2025-12-31", ["start", "end"]),
            ("dm:>2026-01-01 dm:2026-01-01", []),
        ]
        for (text, expected) in cases {
            for order in [text, text.split(separator: " ").reversed().joined(separator: " ")] {
                let spec = try SearchSpec("file: " + order, calendar: utc)
                let scanned = samples.compactMap { name, size, time in
                    spec.metadataMatches(path: "/test/" + name, isDirectory: false, size: size, modified: Date(timeIntervalSince1970: time))
                        ? name : nil
                }
                #expect(scanned == expected, "\(order)")
                #expect(index.search(spec.query).map { index.name($0) } == expected, "\(order)")
            }
        }
    }

    @Test func foldedAndTermsAndMetadataApplyTogether() throws {
        let spec = try SearchSpec("CAFÉ report ext:pdf path:reports size:>=10 file: dm:>=2026-01-01")
        #expect(spec.nameMatches("CafE annual REPORT.pdf"))
        #expect(!spec.nameMatches("Cafe.pdf"))
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(spec.metadataMatches(path: "/Reports/cafe report.PDF", isDirectory: false, size: 12, modified: modified))
        #expect(!spec.metadataMatches(path: "/Reports/cafe report.txt", isDirectory: false, size: 12, modified: modified))
        #expect(!spec.metadataMatches(path: "/other/cafe report.pdf", isDirectory: false, size: 12, modified: modified))
        #expect(!spec.metadataMatches(path: "/Reports/cafe report.pdf", isDirectory: true, size: 12, modified: modified))
        #expect(!spec.metadataMatches(path: "/Reports/cafe report.pdf", isDirectory: false, size: 9, modified: modified))
        #expect(!spec.metadataMatches(path: "/Reports/cafe report.pdf", isDirectory: false, size: 12, modified: nil))
        #expect(!spec.supportsSpotlight)
    }

    @Test func contentQueriesKeepOperatorsAndSpacesLiteral() throws {
        let spec = try SearchSpec("ext:pdf café", contents: true)
        #expect(spec.query.extensions.isEmpty && spec.nameMatches("EXT:PDF CAFE.txt"))
        #expect(spec.contentMatches("literal EXT:PDF CAFE inside") && !spec.contentMatches("pdf cafe"))
        #expect(try SearchSpec("foo:bar").nameMatches("my FOO:BAR.txt"))
        #expect(try SearchSpec("\"annual report\"").nameMatches("annual report.pdf"))
        #expect(try SearchSpec("café report").supportsSpotlight)
        #expect(try !SearchSpec("a+b(1").nameMatches("ab1"))
        #expect(try !SearchSpec("a*b").supportsSpotlight)
    }

    @Test func boundsFoldersRegexAndNoExtensionMatchIndexRules() throws {
        let spec = try SearchSpec("folder: size:<=20 dm:<2026-01-01 regex:^caf")
        #expect(spec.nameMatches("Café") && !spec.nameMatches("decaf"))
        #expect(spec.metadataMatches(path: "/Cafe", isDirectory: true, size: 20, modified: nil))
        #expect(!spec.metadataMatches(path: "/Cafe", isDirectory: true, size: 21, modified: nil))
        #expect(!spec.metadataMatches(path: "/Cafe", isDirectory: true, size: 20, modified: .distantFuture))
        let noExtension = try SearchSpec("ext:.")
        #expect(noExtension.metadataMatches(path: "/.bashrc", isDirectory: false, size: 1, modified: nil))
        #expect(!noExtension.metadataMatches(path: "/folder", isDirectory: true, size: 0, modified: nil))
        #expect(throws: IndexQuery.Invalid.self) { try SearchSpec("ext:") }
    }
}

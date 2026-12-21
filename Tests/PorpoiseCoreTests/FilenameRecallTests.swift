import Foundation
import Testing

@testable import PorpoiseCore

struct FilenameRecallTests {
    @Test func sharedNamesKeepDistinctPathsMetadataAndOrder() throws {
        var index = NameIndex()
        let root = index.append(name: "/sample", directory: true)
        var paths = [String]()
        for n in 0..<5020 {
            let parent = index.append(name: "dir\(n)", parent: root, directory: true)
            let name = n.isMultiple(of: 2) ? "Résumé.txt" : "RESUME.txt"
            index.append(name: name, parent: parent, size: n == 4 ? 12_000_000 : 3)
            paths.append("/sample/dir\(n)/" + name)
        }
        let restored = try NameIndex(encoded: index.encoded())
        for data in [index, restored] {
            let query = try IndexQuery("resume ext:txt")
            let all = data.search(query, limit: 6000).map(data.path)
            #expect(all == paths)
            let capped = data.search(query, limit: 5000, excluding: ["/sample/dir1"]).map(data.path)
            let expected = Array(paths.enumerated().filter { $0.offset != 1 }.map { $0.element }.prefix(5000))
            #expect(capped == expected)
            #expect(try data.search(IndexQuery("resume size:>10mb")).map(data.path) == [paths[4]])
            #expect(data.search(query, scope: "/sample/dir10").map(data.path) == [paths[10]])
        }
    }
}

import Darwin
import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

struct ParallelTreeTests {
    private func fixture(_ scratch: Scratch) throws -> URL {
        let root = try scratch.folder("source")
        for i in 0..<137 { try scratch.file("source/\(i)", "value \(i)") }
        return root
    }

    @Test func flatCopyPreservesDirectoryMetadataAndReportsEachFileOnce() throws {
        let scratch = try Scratch(), source = try fixture(scratch)
        let date = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o750, .modificationDate: date], ofItemAtPath: source.path)
        let destination = scratch.path("stage")
        var count = 0, bytes: Int64 = 0, steps = 0
        var root: stat?
        let copied = try ParallelTree.copy(
            source: source, destination: destination, expectedFiles: 137, control: JobControl(), workerLimit: 4,
            progress: { _, files, length in
                steps += 1
                count += files
                bytes += length
            }, created: { root = $0 })
        try #require(copied)
        #expect(steps > 1 && count == 137)
        #expect(bytes == (0..<137).reduce(Int64.zero) { $0 + Int64("value \($1)".utf8.count) })
        let info = try #require(root)
        #expect(info.st_mode & 0o777 == 0o750)
        #expect(info.st_mtimespec.tv_sec == Int(date.timeIntervalSince1970))
        for i in 0..<137 { #expect(scratch.read("stage/\(i)") == "value \(i)") }
    }

    @Test(arguments: ["hardlink", "sidecar", "link", "directory"])
    func unsupportedChildrenDeclineBeforeWriting(_ kind: String) throws {
        let scratch = try Scratch(), source = try fixture(scratch)
        switch kind {
        case "hardlink": try FileManager.default.linkItem(at: source.appendingPathComponent("0"), to: source.appendingPathComponent("alias"))
        case "sidecar": try scratch.file("source/._file", "user metadata")
        case "link": try scratch.symlink("source/link", to: "0")
        default: try scratch.folder("source/nested")
        }
        let stage = scratch.path("stage")
        let copied = try ParallelTree.copy(
            source: source, destination: stage, expectedFiles: 138, control: JobControl(), workerLimit: 4,
            progress: { _, _, _ in Issue.record("Unexpected progress") }, created: { _ in Issue.record("Unexpected output") })
        #expect(!copied && !FileJob.itemExists(at: stage))
    }

    @Test(arguments: ["cancel", "interrupt", "changedSource", "replacedStage", "extraOutput"])
    func abortNeverPublishesOrDeletesAnotherWritersData(_ event: String) throws {
        let scratch = try Scratch(), source = try fixture(scratch)
        let stage = scratch.path("stage"), control = JobControl()
        var attempted = false
        do {
            _ = try ParallelTree.copy(
                source: source, destination: stage, expectedFiles: 137, control: control, workerLimit: 4,
                progress: { name, _, _ in
                    guard !attempted else { return }
                    attempted = true
                    do {
                        switch event {
                        case "cancel": control.cancel()
                        case "interrupt": control.interrupt()
                        case "changedSource": try scratch.file("source/\(name)", "different bytes")
                        case "replacedStage":
                            try FileManager.default.moveItem(at: stage, to: scratch.path("saved"))
                            try scratch.file("stage/foreign", "external")
                        default: try scratch.file("stage/foreign", "external")
                        }
                    } catch { Issue.record(error) }
                }, created: { _ in Issue.record("Unexpected publication") })
            Issue.record("Expected failure")
        } catch {
            #expect(attempted)
            if event == "replacedStage" || event == "extraOutput" {
                #expect(scratch.read("stage/foreign") == "external")
            } else {
                #expect(!FileJob.itemExists(at: stage))
            }
        }
    }

    @Test func nestedLeavesAndEmptyDirectoriesRetainTheirOwnMetadata() throws {
        let scratch = try Scratch(), source = try scratch.folder("source")
        let nested = try scratch.folder("source/group/inner")
        try scratch.folder("source/group/empty")
        try scratch.folder("source/sibling")
        for i in 0..<90 {
            try scratch.file("source/group/inner/\(i)", "nested")
            try scratch.file("source/sibling/\(i)", "sibling")
        }
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o750, .modificationDate: date], ofItemAtPath: nested.path)
        let stage = scratch.path("stage")
        var count = 0
        let copied = try ParallelTree.copy(
            source: source, destination: stage, expectedFiles: 180, expectedFolders: 5, control: JobControl(), workerLimit: 4,
            progress: { _, n, _ in count += n }, created: { _ in })
        try #require(copied)
        #expect(count == 180)
        #expect(scratch.listing("stage/group").sorted() == ["empty", "inner"])
        #expect(scratch.listing("stage/group/empty").isEmpty)
        #expect(scratch.read("stage/group/inner/0") == "nested")
        #expect(scratch.read("stage/sibling/0") == "sibling")
        var info = stat()
        try #require(lstat(scratch.path("stage/group/inner").path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o750)
        #expect(info.st_mtimespec.tv_sec == Int(date.timeIntervalSince1970))
    }

    @Test(arguments: ["copy", "replaceSource", "replaceOutput", "extra"])
    func siblingWorkersJoinBeforePublicationOrRollback(_ event: String) throws {
        let scratch = try Scratch(), source = try scratch.folder("source")
        for i in 0..<12 {
            for j in 0..<17 { try scratch.file("source/\(i)/child/\(j)", "original") }
            let date = Date(timeIntervalSince1970: Double(1_500_000_000 + i))
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: scratch.path("source/\(i)/child").path)
        }
        let stage = scratch.path("stage")
        var count = 0, published = false
        do {
            let copied = try ParallelTree.copy(
                source: source, destination: stage, expectedFiles: 204, expectedFolders: 25, control: JobControl(), workerLimit: 4,
                progress: { _, n, _ in
                    count += n
                    guard count == 204 else { return }
                    do {
                        switch event {
                        case "replaceSource": try scratch.file("source/11/child/16", "changed")
                        case "replaceOutput": try scratch.file("stage/11/child/16", "changed")
                        case "extra": try scratch.file("stage/11/child/extra", "changed")
                        default: break
                        }
                    } catch { Issue.record(error) }
                }, created: { _ in published = true })
            try #require(copied && published && event == "copy")
            for i in 0..<12 {
                var info = stat()
                try #require(lstat(scratch.path("stage/\(i)/child").path, &info) == 0)
                #expect(info.st_mtimespec.tv_sec == 1_500_000_000 + i)
                #expect(scratch.listing("stage/\(i)/child").count == 17)
            }
        } catch let error as POSIXError {
            #expect(error.code == .ESTALE && !published && event != "copy")
            if event == "replaceSource" {
                #expect(!FileJob.itemExists(at: stage))
            } else {
                let name = event == "extra" ? "extra" : "16"
                #expect(scratch.listing("stage") == ["11"])
                #expect(scratch.listing("stage/11/child") == [name])
                #expect(scratch.read("stage/11/child/\(name)") == "changed")
            }
        }
        #expect(count == 204)
    }

    @Test(arguments: ["link", "sidecar", "deep"])
    func unsupportedNestedTreeFallsBackBeforeStaging(_ kind: String) throws {
        let scratch = try Scratch(), source = try fixture(scratch)
        try scratch.folder("source/group")
        if kind == "link" { try scratch.symlink("source/group/link", to: "..") }
        if kind == "sidecar" { try scratch.file("source/group/._file", "not generated") }
        if kind == "deep" { try scratch.folder("source/group/a/b/c/d/e/f/g") }
        let stage = scratch.path("stage")
        let copied = try ParallelTree.copy(
            source: source, destination: stage, expectedFiles: kind == "deep" ? 137 : 138, expectedFolders: kind == "deep" ? 9 : 2,
            control: JobControl(), workerLimit: 4, progress: { _, _, _ in Issue.record("Unexpected progress") },
            created: { _ in Issue.record("Unexpected output") })
        #expect(!copied && !FileJob.itemExists(at: stage))
    }

    @Test(arguments: ["cancel", "move", "moveAndCancel", "extra"])
    func nestedRollbackProtectsChangedDirectories(_ event: String) throws {
        let scratch = try Scratch(), source = try scratch.folder("source")
        for i in 0..<137 { try scratch.file("source/group/inner/\(i)", "input") }
        let stage = scratch.path("stage"), control = JobControl()
        var attempted = false
        do {
            _ = try ParallelTree.copy(
                source: source, destination: stage, expectedFiles: 137, expectedFolders: 3, control: control, workerLimit: 4,
                progress: { _, _, _ in
                    guard !attempted else { return }
                    attempted = true
                    if event == "cancel" { control.cancel(); return }
                    do {
                        if event.hasPrefix("move") {
                            try FileManager.default.moveItem(at: scratch.path("stage/group"), to: scratch.path("moved"))
                        }
                        try scratch.file("stage/group/inner/extra", "someone else")
                        if event == "moveAndCancel" { control.cancel() }
                    } catch { Issue.record(error) }
                }, created: { _ in Issue.record("Unexpected publication") })
            Issue.record("Expected failure")
        } catch {
            #expect(attempted)
            if event == "cancel" {
                #expect(!FileJob.itemExists(at: stage))
            } else {
                #expect(scratch.read("stage/group/inner/extra") == "someone else")
            }
            if event.hasPrefix("move") { #expect(scratch.listing("moved/inner").isEmpty == false) }
        }
    }
}

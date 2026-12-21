import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

/// ADBProvider without a phone: adb is a `RecordingTool`, so these check the commands a device would run and how
/// its replies are read.
@Suite struct ADBProviderTests {
    let adb: RecordingTool
    let provider: ADBProvider

    init() throws {
        adb = try RecordingTool()
        provider = ADBProvider(serial: "R58N123", adb: adb.path)
    }

    private func url(_ path: String) -> URL { URL(string: "adb://R58N123" + path)! }

    /// The script passed to `adb -s SERIAL shell`.
    private var shellScripts: [String] {
        adb.calls.compactMap { c in c.args.prefix(3) == ["-s", "R58N123", "shell"] ? c.args.last : nil }
    }

    static let toybox = """
        total 24
        drwxrwx--x  4 root sdcard_rw 3452 2024-05-01 10:12 .
        drwxrwx--x  4 root sdcard_rw 3452 2024-05-01 10:12 ..
        drwxrws---  2 u0_a1 media_rw 3452 2025-02-03 08:00 DCIM
        -rw-rw----  1 u0_a1 media_rw 2048 2025-02-03 08:01 it's a photo.jpg

        """

    @Test func theRootIsSharedStorage() throws {
        try adb.reply(Self.toybox)
        let items = try provider.list(url("/"))
        #expect(shellScripts == ["ls -la '/sdcard/'"])
        #expect(items.map(\.name) == ["DCIM", "it's a photo.jpg"])
        #expect(items[0].url.absoluteString == "adb://R58N123/sdcard/DCIM/")
        #expect(items[1].size == 2048 && items[1].modificationDate != nil)
    }

    @Test func transferChecksTheExactDestinationName() throws {
        try adb.reply("__PORPOISE_EXISTS__")
        let source = url("/sdcard/%EF%BB%BFbom")
        #expect(throws: RemoteError.self) { try provider.move([source], into: url("/sdcard/out")) }
        let script = try #require(shellScripts.first)
        #expect(script.contains("-e '/sdcard/out/\u{FEFF}bom'"))
        #expect(script.contains("-L '/sdcard/out/\u{FEFF}bom'"))
        #expect(!script.contains("'/sdcard/out/bom'"))
    }

    @Test func pathsAreQuotedForTheDeviceShell() throws {
        try adb.reply("")
        _ = try provider.list(url("/sdcard/it's%20$(reboot)"))
        try provider.makeFolder(url("/sdcard/new%20%60x%60"))
        try provider.delete([url("/sdcard/a%20b"), url("/sdcard/-rf")])
        try provider.copy([url("/sdcard/a")], into: url("/sdcard/b%20c"))
        try provider.move([url("/sdcard/a"), url("/sdcard/d")], into: url("/sdcard/e"))
        #expect(
            shellScripts == [
                "ls -la '/sdcard/it'\\''s $(reboot)/'",
                "mkdir -p '/sdcard/new `x`'",
                "rm -rf '/sdcard/a b' '/sdcard/-rf'",
                "if [ -e '/sdcard/b c/a' ] || [ -L '/sdcard/b c/a' ]; then echo __PORPOISE_EXISTS__; else cp -r '/sdcard/a' '/sdcard/b c'/; fi",
                "if [ -e '/sdcard/e/a' ] || [ -L '/sdcard/e/a' ]; then echo __PORPOISE_EXISTS__; else mv '/sdcard/a' '/sdcard/e'/; fi",
                "if [ -e '/sdcard/e/d' ] || [ -L '/sdcard/e/d' ]; then echo __PORPOISE_EXISTS__; else mv '/sdcard/d' '/sdcard/e'/; fi",
            ])
    }

    @Test func copyAndMoveRefuseAnOccupiedDeviceTarget() throws {
        try adb.reply("__PORPOISE_EXISTS__")
        #expect(throws: (any Error).self) { try provider.copy([url("/sdcard/a")], into: url("/sdcard/b")) }
        #expect(throws: (any Error).self) { try provider.move([url("/sdcard/a")], into: url("/sdcard/b")) }
        #expect(shellScripts.count == 2)
        #expect(shellScripts.allSatisfy { $0.contains("[ -L '/sdcard/b/a' ]") })
    }

    @Test func renameChecksTheTargetOnTheDevice() throws {
        try adb.reply("")
        try provider.rename(url("/sdcard/old.txt"), to: "new it's.txt")
        #expect(
            shellScripts == [
                "if [ -e '/sdcard/new it'\\''s.txt' ] || [ -L '/sdcard/new it'\\''s.txt' ]; then echo __PORPOISE_EXISTS__; "
                    + "else mv '/sdcard/old.txt' '/sdcard/new it'\\''s.txt'; fi"
            ])
        // Older adb doesn't pass exit codes on: the marker in the output is what tells.
        try adb.reply("__PORPOISE_EXISTS__\n")
        #expect { try provider.rename(url("/sdcard/old.txt"), to: "taken.txt") } throws: {
            $0.localizedDescription.contains("already exists")
        }
    }

    @Test func renamePreservesADanglingDestinationLink() throws {
        let scratch = try Scratch()
        let source = try scratch.file("original", "keep")
        let target = scratch.path("dangling")
        try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: "missing")
        var remote = URLComponents(); remote.scheme = "adb"; remote.host = "R58N123"; remote.path = source.path
        try adb.reply("")
        try provider.rename(try #require(remote.url), to: "dangling")
        let script = try #require(shellScripts.last)
        // Execute the emitted POSIX shell against scratch paths, with no actual device involved.
        let result = try Shell.run("/bin/sh", ["-c", script])
        #expect(String(decoding: result.out, as: UTF8.self).contains("__PORPOISE_EXISTS__"))
        #expect(scratch.read("original") == "keep")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == "missing")
    }

    @Test func refusesTopFoldersAndUnsafeNamesWithoutRunningAnything() {
        for top in ["/", "/sdcard", "/sdcard/", ""] {
            #expect(throws: (any Error).self) { try provider.delete([url(top)]) }
        }
        for name in ["..", "a/b", "x\r\ny"] {
            #expect(throws: (any Error).self) { try provider.rename(url("/sdcard/a"), to: name) }
        }
        #expect(adb.calls.isEmpty)
    }

    @Test func pushesIntoTheFolder() throws {
        let local = try Scratch()
        let file = try local.file("-photo [1].jpg", "x")
        try adb.reply("")
        try provider.upload(file, into: url("/sdcard/DCIM"))
        #expect(adb.calls.first?.args == ["-s", "R58N123", "push", file.path, "/sdcard/DCIM/"])
    }

    @Test func failuresBecomeErrors() throws {
        try adb.reply("", status: 1)
        #expect { try provider.makeFolder(url("/sdcard/x")) } throws: { $0.localizedDescription == "adb failed (1)" }
        try adb.reply("ls: /data: Permission denied\n")
        #expect { try provider.list(url("/data")) } throws: { $0.localizedDescription == "Permission denied" }
    }

    /// W-236 (W-235 R22): the serial at once, never adb on the asking thread; the name once adb gave it, asked once.
    /// Waits for the lookup itself, not for a time: a busy runner can take long to start the stand-in adb.
    @Test func titleIsTheModelAskedOnceInTheBackground() async throws {
        try adb.reply("List of devices attached\nR58N123 device usb:1-1 product:x model:Galaxy_S21 device:o1s\n")
        provider.titleTimeout = 60
        let posted = Locked(0)
        let observer = NotificationCenter.default.addObserver(forName: RemoteFS.titlesChanged, object: nil, queue: nil) { _ in
            posted.change { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        #expect(provider.rootTitle(url("/")) == "R58N123")
        provider.waitForTitleLookup()
        #expect(provider.rootTitle(url("/")) == "Galaxy S21")
        #expect(adb.calls.map(\.args) == [["devices", "-l"]])
        // The breadcrumbs hear of it on the main thread (other tests may post it too: at least once).
        await MainActor.run {}
        #expect(posted.value >= 1)
    }

    @Test func titleFallsBackToTheSerial() async throws {
        try adb.reply("List of devices attached\n")
        provider.titleTimeout = 60
        #expect(provider.rootTitle(url("/")) == "R58N123")
        provider.waitForTitleLookup()
        #expect(adb.calls.count == 1)
        // Not listed: asked again only after a while, not on every redraw.
        #expect(provider.rootTitle(url("/")) == "R58N123")
        provider.waitForTitleLookup()
        #expect(adb.calls.count == 1)
    }
}

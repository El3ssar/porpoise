import Foundation
import PorpoiseTestSupport
import Testing

@testable import PorpoiseFileSystem

struct CopyStorageTests {
    private let ssd = CopyStorage.Medium.local(device: 1, solidState: true, apfs: true)
    private let hdd = CopyStorage.Medium.local(device: 2, solidState: false, apfs: true)

    @Test func independentDevicesAllowReadAheadEvenWhenOneIsRotational() {
        for route in [CopyStorage.plan(ssd, hdd), CopyStorage.plan(hdd, ssd)] {
            #expect(route.workers == 1 && route.pipeline)
            #expect(route.initialBlock == 2 << 20 && route.maxBlock == 4 << 20)
        }
        let partition = CopyStorage.Medium.local(device: 2, solidState: false, apfs: false)
        let shared = CopyStorage.plan(hdd, partition)
        #expect(!shared.pipeline && shared.workers == 1)
    }

    @Test func parallelFilesRequireSolidStateAPFSOnBothEnds() {
        let local = CopyStorage.plan(ssd, ssd)
        #expect(local.workers == 4 && !local.pipeline)
        #expect(local.initialBlock == 512 << 10 && local.maxBlock == 2 << 20)
        let separate = CopyStorage.plan(ssd, .local(device: 3, solidState: true, apfs: true))
        #expect(separate.workers == 4 && separate.pipeline)
        let otherFormat = CopyStorage.plan(.local(device: 3, solidState: true, apfs: false), ssd)
        #expect(otherFormat.workers == 1 && otherFormat.pipeline)
    }

    @Test func unknownAndRemoteStorageStaySerial() {
        for medium in [CopyStorage.Medium.network, .unknown] {
            for route in [CopyStorage.plan(ssd, medium), CopyStorage.plan(medium, ssd)] {
                #expect(route.workers == 1 && !route.pipeline)
                #expect(route.initialBlock <= route.maxBlock)
                if medium == .network { #expect(route.initialBlock == 4 << 20) }
            }
        }
    }

    @Test func missingPathsAndLeafLinksNeverOptIn() throws {
        let scratch = try Scratch()
        let input = try scratch.file("file", "abc")
        let symlink = try scratch.symlink("shortcut", to: "file")
        let fallback = CopyStorage.plan(.unknown, .unknown)
        #expect(CopyStorage.route(source: symlink, destination: scratch.path("out")) == fallback)
        #expect(CopyStorage.route(source: input, destination: scratch.path("missing/out")) == fallback)
        #expect(CopyStorage.route(source: scratch.path("missing"), destination: scratch.path("out")) == fallback)
        let route = CopyStorage.route(source: input, destination: scratch.path("out"))
        #expect(!route.pipeline)
        #expect(!FileManager.default.fileExists(atPath: scratch.path("out").path))
    }

    @Test func clonePoolStartsWideAndBacksOffWithinTheDeviceLimit() {
        var pool = CopyStorage.Tuner(limit: 32, cloning: true)
        #expect(pool.width == 12)
        for seconds in [1.0, 2, 2, 4, 4] { pool.record(items: 120, seconds: seconds) }
        #expect(pool.width == 4)
        #expect(CopyStorage.Tuner(limit: 2, cloning: true).width == 2)
        #expect(CopyStorage.Tuner(limit: 1, cloning: true).width == 1)
    }

    @Test func tunerIgnoresIncompleteSamplesAndShortStallsThenBacksOffAndRecovers() {
        var tuner = CopyStorage.Tuner(limit: 8)
        #expect(tuner.width == 2)
        for seconds in [Double.nan, .infinity, -1, 0] { tuner.record(items: 2, seconds: seconds) }
        tuner.record(items: 1, seconds: 1)
        #expect(tuner.width == 2)
        tuner.record(items: 2, seconds: 0.1)
        #expect(tuner.width == 4)
        tuner.record(items: 4, seconds: 1)
        tuner.record(items: 4, seconds: 0.2)
        tuner.record(items: 4, seconds: 1)
        #expect(tuner.width == 4)
        tuner.record(items: 4, seconds: 1)
        #expect(tuner.width == 2)
        for _ in 0..<6 { tuner.record(items: 2, seconds: 0.5) }
        #expect(tuner.width == 4)
        var serial = CopyStorage.Tuner(limit: 0)
        for _ in 0..<10 { serial.record(items: 10, seconds: 0.1) }
        #expect(serial.width == 1)
    }
}

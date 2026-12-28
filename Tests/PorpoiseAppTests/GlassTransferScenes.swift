import AppKit
import PorpoiseCore
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor func captureTransfers(_ dark: Bool, _ wc: MainWindowController) async throws {
    let source = wc.tab.primary
    let prints = source.url.deletingLastPathComponent().appendingPathComponent("Prints", isDirectory: true)
    wc.tab.openSplit(url: prints, animated: false)
    let target = try #require(wc.tab.secondary)
    wc.tab.setActive(secondary: false)
    defer { wc.tab.closeSplit(closeActive: false, animated: false) }
    wc.tab.setSplitShare(0.5)
    wc.syncToActiveView()
    wc.window?.makeFirstResponder(source.list)
    wc.window?.layoutIfNeeded()
    for _ in 0..<100 where target.model.items.count < 12 { try await Task.sleep(for: .milliseconds(25)) }
    let incoming = try #require(source.model.items.first { $0.name == "Cedar.png" })
    let existing = try #require(target.model.items.first { $0.name == "Cedar.png" })
    let photos = source.model.items.filter { $0.name.hasSuffix(".png") }
    let fuji = try #require(photos.first { $0.name == "Fuji.png" })
    let urls = [fuji.url] + photos.filter { $0.url != fuji.url }.map(\.url)
    let operations = FileOperationsController()
    let job = Activity(kind: .copy, sources: urls, destination: prints, job: nil)
    job.originWindow = wc.window
    job.state = .running
    job.startedAt = Date().addingTimeInterval(-6)
    job.speedHistory = TransferSpeedHistory()
    var progress = JobProgress(
        kind: .copy, totalBytes: photos.reduce(0) { $0 + $1.size }, doneBytes: 0,
        totalItems: photos.count, doneItems: 0, currentName: fuji.name, destination: prints)
    progress.countsAreComplete = true
    progress.totalFiles = photos.count
    // Deterministic cumulative byte counters. No transfer is enqueued.
    for (tick, bytes) in [0, 900, 3400, 4800, 7700, 9200, 12500, 15100, 17200, 20700, 22500, 24800, 27600].enumerated() {
        progress.doneBytes = Int64(bytes) * 1000
        job.updateProgress(progress, at: Double(tick) / 2)
    }
    operations.activities = [job]
    let transfers = ActivityWindowController(controller: operations, cloudEditing: CloudEditing())
    let window = try #require(transfers.window)
    defer { window.close() }
    let conflict = ConflictDialog(
        info: ConflictInfo(source: incoming, destination: existing, suggestedName: "Cedar (1).png"), kind: .copy)
    conflict.window.isReleasedWhenClosed = false
    defer { conflict.window.close() }
    try await Task.sleep(for: .milliseconds(500))
    try GlassCapture.save(window, scene: 5, dark: dark, over: wc.window)
    try GlassCapture.save(conflict.window, scene: 7, dark: dark, over: wc.window, sheet: true)
}

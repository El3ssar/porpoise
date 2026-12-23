import Darwin
import Foundation
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

// Test-only process-death probe. The caller creates an isolated fixture with these exact children.
guard CommandLine.arguments.count == 3 else { exit(64) }
let root = URL(fileURLWithPath: CommandLine.arguments[1])
guard root.lastPathComponent.hasPrefix("porpoise-test-") else { exit(64) }
let mode = CommandLine.arguments[2]
if mode == "move-placed" {
    let source = root.appendingPathComponent("source")
    let destination = root.appendingPathComponent("destination", isDirectory: true)
    let store = JournalStore(folder: root.appendingPathComponent("jobs"))
    let job = JobJournal(id: UUID(), kind: .move, sources: [source], destination: destination)
    try store.persist(job)
    let move = FileJob(kind: .move, sources: [source], destinationFolder: destination)
    // Exercise copy-then-remove on one scratch filesystem.
    move.transferPlan = [(true, false, false)]
    move.validateTransfer = { _, _, _, _ in true }
    move.allowsClone = false
    move.onEvent = { event in
        store.record(event, id: job.id)
        guard case .placed = event else { return }
        do {
            try store.synchronizeEvents(for: job.id)
            kill(getpid(), SIGKILL)
        } catch { exit(65) }
    }
    _ = try move.run()
    exit(1)
}
if mode == "job-checkpoint" || mode == "mid-write" {
    let source = root.appendingPathComponent("source")
    let destination = root.appendingPathComponent("destination", isDirectory: true)
    let store = JournalStore(folder: root.appendingPathComponent("jobs"))
    let job = JobJournal(id: UUID(), kind: .copy, sources: [source], destination: destination)
    try store.persist(job)
    let copy = FileJob(kind: .copy, sources: [source], destinationFolder: destination)
    copy.allowsClone = false
    copy.chunkDelay = 0.3
    var durableOffset: Int64?
    copy.onProgress = { [weak copy] progress in
        if mode == "mid-write" {
            if let offset = durableOffset, progress.doneBytes > offset { kill(getpid(), SIGKILL) }
        } else if progress.doneBytes > 0 {
            copy?.interrupt()
        }
    }
    copy.onEvent = { event in
        store.record(event, id: job.id)
        guard case .copied(_, let point) = event, point.offset > 0 else { return }
        do {
            try store.synchronizeEvents(for: job.id)
            if mode == "mid-write" {
                durableOffset = point.offset
                return
            }
            // Die before FileJob unwinds, with an incomplete next append.
            let events = store.folder.appendingPathComponent(job.id.uuidString + ".events.jsonl")
            let tail = try FileHandle(forWritingTo: events)
            try tail.seekToEnd()
            try tail.write(contentsOf: Data(#"{"event":{"copied":"#.utf8))
            try tail.synchronize()
            kill(getpid(), SIGKILL)
        } catch { exit(65) }
    }
    _ = try copy.run()
    exit(1)
}
let journal = TransferStageJournal(folder: root.appendingPathComponent("journal"))
if mode == "replacement" {
    let volume = root.appendingPathComponent("mnt-PPPUB")
    try FilePublication.replace(
        volume.appendingPathComponent("incoming"), at: volume.appendingPathComponent("target"),
        dispose: {
            try FileManager.default.removeItem(at: $0)
        },
        checkpoint: { checkpoint in
            try journal.publicationCheckpoint(checkpoint)
            if case .previousClaimed = checkpoint { kill(getpid(), SIGKILL) }
        })
    exit(1)
}
var deletions = 0
let receipt = try LocalMoveRemovalReceipt(
    source: root.appendingPathComponent("source"),
    onCheckpoint: { checkpoint in
        try journal.checkpoint(checkpoint)
        if case .claimed(_, _, _, true) = checkpoint, mode == "verified" { kill(getpid(), SIGKILL) }
        if case .claimed(_, _, _, false) = checkpoint, mode == "claimed",
            !FileManager.default.fileExists(atPath: root.appendingPathComponent("source").path)
        {
            kill(getpid(), SIGKILL)
        }
        if case .deletingEntry = checkpoint {
            deletions += 1
            if mode == "deleting", deletions == 2 { kill(getpid(), SIGKILL) }
        }
    })
try receipt.removeSource(afterVerifying: root.appendingPathComponent("target"))
exit(1)  // Every selected checkpoint must kill the process before completion.

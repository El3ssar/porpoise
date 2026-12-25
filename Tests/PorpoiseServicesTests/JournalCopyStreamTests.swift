import Foundation
import PorpoiseCore
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct JournalCopyStreamTests {
    private struct Checkpoint: Decodable {
        let event: JobEvent
    }

    @Test func unstagedCloneCheckpointsRoundTripEscapedTargetsThroughOrdinaryDecoder() throws {
        let scratch = try Scratch(), folder = try scratch.folder("jobs"), destination = try scratch.folder("out")
        let source = try scratch.file("src/file"), id = UUID()
        let journal = JobJournal(id: id, kind: .copy, sources: [source], destination: destination)
        let store = JournalStore(folder: folder)
        store.begin { journal }
        let target = destination.appendingPathComponent("quoted \"é\" %2F\\#?\n🍎", isDirectory: false)
        let events: [JobEvent] = [.started(index: 0, staging: nil), .placed(index: 0, target: target), .finished(index: 0, outcome: .done)]
        for event in events { store.record(event, id: id) }
        try store.synchronizeEvents(for: id)
        let data = try Data(contentsOf: scratch.path("jobs/\(id.uuidString).events.jsonl"))
        let decoded = try data.split(separator: 10).map { try JSONDecoder().decode(Checkpoint.self, from: Data($0)).event }
        #expect(decoded == events)
        let item = try #require(JournalStore(folder: folder).all().first?.items.first)
        #expect(item.state == .done && item.target == target && item.stagingWasAbsent == nil)
    }

    @Test func interleavedWorkersPreserveEveryCheckpointAndReopenCleanly() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("jobs")
        let destination = try scratch.folder("out")
        let sources = try (0..<64).map { try scratch.file("src/item-\($0)") }
        let journal = JobJournal(id: UUID(), kind: .copy, sources: sources, destination: destination)
        let store = JournalStore(folder: folder)
        let id = journal.id
        let log = scratch.path("jobs/\(id.uuidString).events.jsonl")
        store.begin { journal }
        var events = [JobEvent]()
        for i in sources.indices {
            events.append(.started(index: i, staging: scratch.path("out/.stage-\(i)")))
        }
        for i in sources.indices.reversed() {
            events.append(.placed(index: i, target: scratch.path("out/item-\(i)")))
            events.append(.finished(index: i, outcome: .done))
        }
        for event in events { store.record(event, id: id) }
        try store.synchronizeEvents(for: id)
        let data = try Data(contentsOf: log)
        let decoded = try data.split(separator: 10).map { try JSONDecoder().decode(Checkpoint.self, from: Data($0)).event }
        #expect(decoded == events)
        let restored = try #require(JournalStore(folder: folder).all().first)
        #expect(restored.items.allSatisfy { $0.state == .done && $0.stagingWasAbsent == true })
        #expect(restored.items.map { $0.target?.lastPathComponent } == sources.map { Optional($0.lastPathComponent) })

        // The stream is still open. Removing the baseline must prevent new events.
        try FileManager.default.removeItem(at: scratch.path("jobs/\(id.uuidString).json"))
        store.record(.finished(index: 0, outcome: .cancelled), id: id)
        #expect(try Data(contentsOf: log) == data)

        // Rewriting the baseline closes the old stream and starts a fresh one.
        try store.persist(journal)
        store.record(.finished(index: 0, outcome: .skipped), id: id)
        try store.synchronizeEvents(for: id)
        let fresh = try #require(JournalStore(folder: folder).all().first)
        #expect(fresh.items[0].state == .skipped)
        #expect(fresh.items.dropFirst().allSatisfy { $0.state == .pending })
    }
}

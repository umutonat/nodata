import Foundation
import NoData
import Testing

/// Runs seeded random operations against a store and an in-memory dictionary, checking that they always agree,
/// including across reopen and compaction. Set `NODATA_MODEL_STEPS` for longer runs.
struct ModelTests {
    private static let steps = Int(ProcessInfo.processInfo.environment["NODATA_MODEL_STEPS"] ?? "") ?? 400
    private let indexes: [NoDataIndex<Note>] = [NoDataIndex(\.title), .elements(\.tags)]

    @Test(arguments: [NoDataEngine.json, .protobuf], [UInt64(1), 2])
    func storeMatchesDictionaryModel(_ engine: NoDataEngine, seed: UInt64) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent("database")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var random = SplitMix(seed: seed)
        var model: [String: Note] = [:]
        var store: NoData<Note>? = try NoData<Note>(engine, at: url, indexes: indexes)
        let ids = (0 ..< 25).map { "id\($0)" }

        for step in 0 ..< Self.steps {
            let operation = random.next() % 10
            if operation == 8 {
                store = nil
                store = try NoData<Note>(engine, at: url, indexes: indexes)
            }
            let current = try #require(store)
            let id = try #require(ids.randomElement(using: &random))
            switch operation {
            case 0, 1, 2:
                let note = randomNote(using: &random)
                _ = try await current.put(note, id: id)
                model[id] = note
            case 3:
                let fresh = ids.filter { model[$0] == nil }.shuffled(using: &random).prefix(3)
                let entries = fresh.map { (id: $0, value: randomNote(using: &random)) }
                _ = try await current.insert(Array(entries))
                for entry in entries {
                    model[entry.id] = entry.value
                }
            case 4:
                #expect(try await current.delete(id: id) == (model.removeValue(forKey: id) != nil))
            case 5:
                if model[id] != nil {
                    let title = randomTitle(using: &random)
                    _ = try await current.update(id: id) { $0.title = title }
                    model[id]?.title = title
                }
            case 6:
                let other = try #require(ids.randomElement(using: &random))
                let note = randomNote(using: &random)
                _ = try await current.transaction { transaction in
                    try transaction.put(note, id: id)
                    if other != id {
                        try transaction.delete(id: other)
                    }
                }
                model[id] = note
                if other != id {
                    model[other] = nil
                }
            case 7:
                let expected = await current.revision(of: id) ?? 0
                let stale = random.next() % 2 == 0 && expected > 0
                let note = randomNote(using: &random)
                if stale {
                    await #expect(throws: NoDataError.revisionConflict) {
                        try await current.put(note, id: id, ifRevision: expected - 1)
                    }
                } else {
                    _ = try await current.put(note, id: id, ifRevision: expected)
                    model[id] = note
                }
            case 8:
                break
            default:
                try await current.compact(through: current.currentRevision)
            }
            if step % 20 == 0 || step == Self.steps - 1 {
                try await verify(#require(store), against: model, ids: ids)
            }
        }
    }

    private func verify(_ store: NoData<Note>, against model: [String: Note], ids: [String]) async throws {
        #expect(try await store.count == model.count)
        #expect(try await store.ids() == model.keys.sorted())
        for id in ids {
            #expect(try await store.get(id: id) == model[id])
        }
        for title in ["alpha", "beta", "gamma"] {
            let indexed = try await store.query(index: "\\Note.title", equals: title).map(\.id)
            #expect(indexed == model.filter { $0.value.title == title }.keys.sorted())
        }
        let tagged = try await store.query(#Predicate<Note> { $0.tags.contains("red") }).map(\.id)
        #expect(tagged == model.filter { $0.value.tags.contains("red") }.keys.sorted())
        let ranged = try await store.query(index: "\\Note.title", in: "b" ..< "h").map(\.id)
        let expected = model.filter { ("b" ..< "h").contains($0.value.title) }
            .sorted { ($0.value.title, $0.key) < ($1.value.title, $1.key) }.map(\.key)
        #expect(ranged == expected)
    }

    private func randomNote(using random: inout SplitMix) -> Note {
        let tags = ["red", "green", "blue"].filter { _ in random.next() % 2 == 0 }
        return Note(title: randomTitle(using: &random), tags: tags, counters: ["n": Int64(random.next() % 100)], unsignedCounters: [:])
    }

    private func randomTitle(using random: inout SplitMix) -> String {
        ["alpha", "beta", "gamma", "delta"].randomElement(using: &random)!
    }
}

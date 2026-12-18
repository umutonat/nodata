import Foundation
@testable import NoData
import Testing

struct HintTests {
    @Test(arguments: [NoDataEngine.json, .protobuf])
    func reopenUsesHintAndReplaysNewerTail(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.insert((0 ..< 50).map { (id: "\($0)", value: note("v1")) })
        }
        #expect(FileManager.default.fileExists(atPath: JournalHint.url(for: url).path))
        let hintBytes = try Data(contentsOf: JournalHint.url(for: url))
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.put(note("v2"), id: "7")
            _ = try await store.delete(id: "8")
        }
        // Restore the older hint so reopening must replay the two newer records after it.
        try hintBytes.write(to: JournalHint.url(for: url))
        let reopened = try NoData<Note>(engine, at: url)
        #expect(await reopened.count == 49)
        #expect(await reopened.currentRevision == 52)
        #expect(try await reopened.get(id: "7")?.title == "v2")
        #expect(try await reopened.get(id: "8") == nil)
        #expect(try await reopened.get(id: "9")?.title == "v1")
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func corruptOrForeignHintFallsBackToReplay(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.insert((0 ..< 10).map { (id: "\($0)", value: note("v1")) })
        }
        var bytes = try Data(contentsOf: JournalHint.url(for: url))
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: JournalHint.url(for: url))
        do {
            let reopened = try NoData<Note>(engine, at: url)
            #expect(await reopened.count == 10)
            #expect(try await reopened.get(id: "3")?.title == "v1")
        }

        let other = temporaryURL()
        defer { try? FileManager.default.removeItem(at: other.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: other)
            _ = try await store.put(note("foreign"), id: "z")
        }
        try FileManager.default.removeItem(at: JournalHint.url(for: url))
        try FileManager.default.copyItem(at: JournalHint.url(for: other), to: JournalHint.url(for: url))
        let reopened = try NoData<Note>(engine, at: url)
        #expect(await reopened.count == 10)
        #expect(try await reopened.get(id: "z") == nil)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func compactionAndRestoreInvalidateOldHints(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        let backup = url.deletingLastPathComponent().appendingPathComponent("backup")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.insert((0 ..< 10).map { (id: "\($0)", value: note("v1")) })
            try await store.backup(to: backup)
            _ = try await store.delete(ids: ["0", "1", "2"])
            try await store.compact(through: store.currentRevision)
            _ = try await store.put(note("after"), id: "new")
        }
        do {
            let reopened = try NoData<Note>(engine, at: url)
            #expect(await reopened.count == 8)
            #expect(await reopened.oldestAvailableRevision == 13)
            #expect(await reopened.currentRevision == 14)
            #expect(try await reopened.get(id: "new")?.title == "after")
        }
        try NoData<Note>.restore(from: backup, engine: engine, at: url)
        let restored = try NoData<Note>(engine, at: url)
        #expect(await restored.count == 10)
        #expect(await restored.currentRevision == 10)
        #expect(try await restored.get(id: "new") == nil)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func hintRespectsLiveDocumentLimit(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.insert([(id: "a", value: note("a")), (id: "b", value: note("b"))])
        }
        #expect(throws: NoDataError.capacityExceeded) {
            try NoData<Note>(engine, at: url, maximumLiveDocuments: 1)
        }
        try FileManager.default.removeItem(at: JournalHint.url(for: url))
        #expect(throws: NoDataError.capacityExceeded) {
            try NoData<Note>(engine, at: url, maximumLiveDocuments: 1)
        }
        let reopened = try NoData<Note>(engine, at: url)
        #expect(await reopened.count == 2)
    }

    @Test func hintRefreshedByAWriteIncludesThatWrite() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for round in 0 ..< 12 {
            let store = try DocumentStore<Note>(at: url, hintThreshold: 1)
            _ = try await store.put(note("v\(round)"), id: "\(round)")
        }
        let reopened = try DocumentStore<Note>(at: url)
        #expect(await reopened.count == 12)
        #expect(try await reopened.get(id: "11")?.title == "v11")
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func singleDocumentReadDetectsCorruptBytes(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let filler = String(repeating: "f", count: 8000)
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.insert([
                (id: "0", value: note(filler)), (id: "a", value: note("alpha-marker")),
                (id: "b", value: note("beta")), (id: "z", value: note(filler)),
            ])
        }
        // The corrupt byte is outside the hint's head and tail checks, so reopening trusts the hint and skips replay.
        let hint = try Data(contentsOf: JournalHint.url(for: url))
        var bytes = try Data(contentsOf: url)
        let range = try #require(bytes.range(of: Data("alpha-marker".utf8)))
        bytes[range.lowerBound] = UInt8(ascii: "A")
        let writer = try FileHandle(forWritingTo: url)
        try writer.seek(toOffset: UInt64(range.lowerBound))
        try writer.write(contentsOf: bytes[range.lowerBound ..< range.lowerBound + 1])
        try writer.close()
        try hint.write(to: JournalHint.url(for: url))
        let store = try NoData<Note>(engine, at: url)
        await #expect(throws: NoDataError.corruptLog) { try await store.get(id: "a") }
        #expect(try await store.get(id: "b")?.title == "beta")
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func savedIndexesAreReusedOnlyForTheSameJournal(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let indexes = [NoDataIndex(\Note.title)]
        do {
            let store = try NoData<Note>(engine, at: url, indexes: indexes)
            _ = try await store.insert((0 ..< 20).map { (id: "\($0)", value: note("t\($0 % 3)")) })
            #expect(try await store.query(#Predicate { $0.title == "t0" }).count == 7)
        }
        #expect(FileManager.default.fileExists(atPath: IndexSnapshot.url(for: url).path))
        let stale = try Data(contentsOf: IndexSnapshot.url(for: url))
        do {
            let store = try NoData<Note>(engine, at: url, indexes: indexes)
            #expect(try await store.query(#Predicate { $0.title == "t0" }).count == 7)
            _ = try await store.put(note("t0"), id: "new")
            _ = try await store.delete(id: "0")
        }
        try stale.write(to: IndexSnapshot.url(for: url))
        let reopened = try NoData<Note>(engine, at: url, indexes: indexes)
        let indexed = try await reopened.query(#Predicate { $0.title == "t0" }).map(\.id)
        let scanned = try await reopened.query { $0.title == "t0" }.map(\.id)
        #expect(indexed == scanned)
        #expect(indexed.contains("new") && !indexed.contains("0"))
    }

    @Test func savedIndexesAreInstalledNotRebuilt() async throws {
        for engine in [NoDataEngine.json, .protobuf] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let indexes = [
                NoDataIndex(\Note.title), .elements(\Note.tags),
                NoDataIndex("compound") { NoDataCompoundKey($0.title, $0.tags.count) },
            ]
            func open() throws -> NoDataBackend<Note> {
                engine == .json
                    ? try .json(DocumentStore(at: url, indexes: indexes))
                    : try .protobuf(ProtobufDocumentStore(at: url, indexes: indexes))
            }
            do {
                let store = try NoData<Note>(engine, at: url, indexes: indexes)
                _ = try await store.insert((0 ..< 50).map { (id: "\($0)", value: Note(
                    title: "t\($0 % 4)", tags: ($0 % 3 == 0) ? [] : ["a", "b\($0 % 5)"], counters: [:], unsignedCounters: [:]
                )) })
                _ = try await store.delete(id: "3")
                #expect(try await store.query(index: "compound", equals: NoDataCompoundKey("t1", 2)).count > 0)
            }
            let reopened = try open()
            switch reopened {
            case let .json(store):
                let found = try await store.query(index: "\\Note.title", equals: IndexKey("t1")).map(\.id)
                #expect(await store.usedSavedIndex)
                #expect(try await found == store.query { $0.title == "t1" }.map(\.id))
                #expect(try await store.query(index: "\\Note.tags", equals: IndexKey("b2")).count == 7)
            case let .protobuf(store):
                let found = try await store.query(index: "\\Note.title", equals: IndexKey("t1")).map(\.id)
                #expect(await store.usedSavedIndex)
                #expect(try await found == store.query { $0.title == "t1" }.map(\.id))
                #expect(try await store.query(index: "\\Note.tags", equals: IndexKey("b2")).count == 7)
            }
        }
    }

    private func note(_ title: String) -> Note {
        Note(title: title, tags: [], counters: [:], unsignedCounters: [:])
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("database")
    }
}

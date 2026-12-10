import Foundation
@testable import NoData
import Testing

struct IndexTests {
    private let indexes: [NoDataIndex<Note>] = [
        NoDataIndex("title") { $0.title },
        .elements("tag") { $0.tags },
    ]

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func indexTracksPutsUpdatesDeletesAndTransactions(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(engine, at: url, indexes: indexes)
        _ = try await store.insert([
            (id: "1", value: note("red", tags: ["a", "b"])),
            (id: "2", value: note("blue", tags: ["b"])),
        ])
        #expect(try await store.query(index: "title", equals: "red").map(\.id) == ["1"])
        #expect(try await store.query(index: "tag", equals: "b").map(\.id) == ["1", "2"])

        _ = try await store.put(note("red", tags: ["c"]), id: "3")
        _ = try await store.update(id: "1") { $0.title = "green" }
        _ = try await store.delete(id: "2")
        _ = try await store.transaction { transaction in
            try transaction.put(note("red", tags: ["b"]), id: "4")
            try transaction.delete(id: "3")
        }
        #expect(try await store.query(index: "title", equals: "red").map(\.id) == ["4"])
        #expect(try await store.query(index: "title", equals: "green").map(\.id) == ["1"])
        #expect(try await store.query(index: "title", equals: "blue").isEmpty)
        #expect(try await store.query(index: "tag", equals: "b").map(\.id) == ["1", "4"])
        #expect(try await store.query(index: "tag", equals: "c").isEmpty)
        await #expect(throws: NoDataError.unknownIndex) {
            try await store.query(index: "missing", equals: "x")
        }
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func indexMatchesPredicateAfterCompactionAndReopen(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url, indexes: indexes)
            _ = try await store.insert((0 ..< 200).map { (id: "\($0)", value: note("t\($0 % 7)", tags: ["k\($0 % 3)"])) })
            _ = try await store.query(index: "title", equals: "t0")
            _ = try await store.delete(ids: (0 ..< 50).map(String.init))
            try await store.compact(through: store.currentRevision)
            _ = try await store.update(ids: ["60", "61"]) { $0.title = "t0" }
        }
        let reopened = try NoData<Note>(engine, at: url, indexes: indexes)
        for title in (0 ..< 7).map({ "t\($0)" }) {
            let indexed = try await reopened.query(index: "title", equals: title).map(\.id)
            let scanned = try await reopened.query { $0.title == title }.map(\.id)
            #expect(indexed == scanned)
        }
        let indexed = try await reopened.query(index: "tag", equals: "k1").map(\.id)
        #expect(try await indexed == (reopened.query { $0.tags.contains("k1") }.map(\.id)))
    }

    @Test(arguments: [NoDataEngine.json, .protobuf], [false, true])
    func manyCandidatesReadInFileOrderMatchScan(_ engine: NoDataEngine, encrypted: Bool) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let encryption = encrypted ? try NoDataEncryption(key: .init(size: .bits256)) : nil
        let store = try NoData<Note>(engine, at: url, indexes: indexes, encryption: encryption)
        _ = try await store.insert((0 ..< 300).map { (id: "\($0)", value: note("t\($0 % 2)", tags: ["k\($0 % 3)"])) })
        for id in 300 ..< 360 {
            _ = try await store.put(note("t\(id % 2)", tags: ["k\(id % 3)"]), id: "\(id)")
        }
        _ = try await store.update(ids: (0 ..< 40).map(String.init)) { $0.title = "t1" }
        let indexed = try await store.query(index: "title", equals: "t1")
        let scanned = try await store.query { $0.title == "t1" }
        #expect(indexed.count > CandidateReads.serialLimit)
        #expect(indexed.map(\.id) == scanned.map(\.id))
        #expect(indexed.map(\.value) == scanned.map(\.value))
        let predicate = try await store.query(#Predicate<Note> { $0.title == "t1" && $0.tags.contains("k2") })
        #expect(try await predicate.map(\.id) == store.query { $0.title == "t1" && $0.tags.contains("k2") }.map(\.id))
    }

    @Test func failedWriteLeavesIndexUnchanged() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let failing = FailureSwitch()
        let store = try DocumentStore<Note>(at: url, indexes: indexes) { point in
            if failing.isOn, point == .beforeFileSync {
                throw POSIXError(.EIO)
            }
        }
        _ = try await store.put(note("red", tags: []), id: "1")
        #expect(try await store.query(index: "title", equals: IndexKey("red")).map(\.id) == ["1"])
        failing.isOn = true
        await #expect(throws: POSIXError.self) { try await store.put(note("blue", tags: []), id: "1") }
        #expect(try await store.query(index: "title", equals: IndexKey("red")).map(\.id) == ["1"])
        #expect(try await store.query(index: "title", equals: IndexKey("blue")).isEmpty)
    }

    @Test func duplicateIndexNamesAreRejected() {
        #expect(throws: NoDataError.invalidIndex) {
            try NoData<Note>(at: temporaryURL(), indexes: [NoDataIndex("a") { $0.title }, NoDataIndex("a") { $0.title }])
        }
    }

    private func note(_ title: String, tags: [String]) -> Note {
        Note(title: title, tags: tags, counters: [:], unsignedCounters: [:])
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("database")
    }
}

private final class FailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

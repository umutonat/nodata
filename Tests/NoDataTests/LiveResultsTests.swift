import Foundation
import NoData
import Testing

struct LiveResultsTests {
    @Test(arguments: [NoDataEngine.json, .protobuf])
    func resultsFollowWritesAndRecoverFromLargeBatches(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(engine, at: url)
        _ = try await store.put(note("keep"), id: "a")
        _ = try await store.put(note("skip"), id: "b")

        var iterator = store.results { $0.title.hasPrefix("keep") }.makeAsyncIterator()
        #expect(try await iterator.next()?.map(\.id) == ["a"])

        // A write that never matches publishes nothing, so the next result reflects the following matching write.
        _ = try await store.put(note("skip again"), id: "z")
        _ = try await store.put(note("keep too"), id: "c")
        #expect(try await iterator.next()?.map(\.id) == ["a", "c"])
        _ = try await store.update(id: "a") { $0.title = "skip now" }
        #expect(try await iterator.next()?.map(\.id) == ["c"])

        // More changes than an observer buffers: the stream re-reads instead of failing.
        _ = try await store.insert((0 ..< 600).map { (id: "n\($0)", value: note("keep \($0)")) })
        var latest: [NoDataDocument<Note>] = []
        while latest.count != 601 {
            latest = try #require(try await iterator.next())
        }
        #expect(latest.first?.id == "c")
    }

    @Test @MainActor
    func observableResultsUpdateOnTheMainActor() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(.protobuf, at: url)
        _ = try await store.put(note("one"), id: "1")
        let results = NoDataResults(store, matching: #Predicate<Note> { $0.title != "hidden" })
        try await waitUntil { results.documents.map(\.id) == ["1"] }
        #expect(results.isLoaded)
        _ = try await store.put(note("two"), id: "2")
        _ = try await store.put(note("hidden"), id: "3")
        try await waitUntil { results.documents.map(\.id) == ["1", "2"] }
        #expect(results.error == nil)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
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

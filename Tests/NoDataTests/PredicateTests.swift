import Foundation
@testable import NoData
import Testing

struct PredicateTests {
    private let indexes: [NoDataIndex<Note>] = [NoDataIndex(\Note.title), .elements(\Note.tags)]

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func indexedPredicateMatchesFullScan(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let indexed = try NoData<Note>(engine, at: url, indexes: indexes)
        _ = try await indexed.insert((0 ..< 300).map { (id: "\($0)", value: note("t\($0 % 7)", tags: ["k\($0 % 5)"])) })
        _ = try await indexed.delete(ids: (0 ..< 40).map(String.init))
        _ = try await indexed.update(ids: ["50", "51"]) { $0.title = "t0" }

        let wanted = "t0"
        let predicates: [Predicate<Note>] = [
            #Predicate { $0.title == "t3" },
            #Predicate { wanted == $0.title },
            #Predicate { $0.tags.contains("k2") },
            #Predicate { $0.title == "t1" && $0.tags.contains("k4") },
            #Predicate { $0.title == "t1" || $0.title == "t2" },
            #Predicate { $0.title.starts(with: "t") && $0.tags.contains("k1") },
            #Predicate { $0.title == "missing" },
        ]
        for predicate in predicates {
            let viaIndex = try await indexed.query(predicate).map(\.id)
            let viaScan = try await indexed.query { (try? predicate.evaluate($0)) ?? false }.map(\.id)
            #expect(viaIndex == viaScan)
        }
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func predicateWithoutIndexStillScans(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(engine, at: url)
        _ = try await store.insert([(id: "a", value: note("x", tags: [])), (id: "b", value: note("y", tags: []))])
        #expect(try await store.query(#Predicate { $0.title == "y" }).map(\.id) == ["b"])
    }

    @Test func plannerReadsOnlyIndexableTerms() {
        let both = PredicatePlanner.plan(for: #Predicate<Note> { $0.title == "a" && $0.tags.contains("b") })
        #expect(both?.terms.map(\.path) == [IndexPath(\Note.title, elements: false), IndexPath(\Note.tags, elements: true)])
        let either = PredicatePlanner.plan(for: #Predicate<Note> { $0.title == "a" || $0.title == "b" })
        guard case .any? = either else {
            Issue.record("expected a union plan")
            return
        }
        #expect(PredicatePlanner.plan(for: #Predicate<Note> { $0.title == "a" || $0.title != "b" }) == nil)
        #expect(PredicatePlanner.plan(for: #Predicate<Note> { $0.title != "a" }) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NODATA_OPERATION_BENCHMARK"] != nil))
    func indexedPredicateBenchmark() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(.protobuf, at: url, indexes: indexes)
        for start in stride(from: 0, to: 200_000, by: 2000) {
            _ = try await store.insert((start ..< start + 2000).map { (id: "\($0)", value: note("t\($0 % 1000)", tags: [])) })
        }
        _ = try await store.query(#Predicate { $0.title == "t0" })
        let clock = ContinuousClock()
        var start = clock.now
        let scanned = try await store.query { $0.title == "t7" }
        let scan = start.duration(to: clock.now)
        start = clock.now
        let indexed = try await store.query(#Predicate { $0.title == "t7" })
        let lookup = start.duration(to: clock.now)
        #expect(scanned.map(\.id) == indexed.map(\.id))
        print("200K documents, 200 matches: closure scan \(scan), indexed #Predicate \(lookup)")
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

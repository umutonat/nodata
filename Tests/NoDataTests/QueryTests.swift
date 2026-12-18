import Foundation
import NoData
import Testing

struct QueryTests {
    private let indexes: [NoDataIndex<Ticket>] = [
        NoDataIndex(\.priority),
        NoDataIndex(\.due),
        NoDataIndex(\.email, unique: true),
        NoDataIndex("project-priority") { NoDataCompoundKey($0.project, $0.priority) },
        .words("title") { $0.title },
    ]

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func rangeQueriesMatchSortedScan(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Ticket>(engine, at: url, indexes: indexes)
        _ = try await store.insert((0 ..< 200).map { (id: String(format: "%03d", $0), value: ticket($0)) })
        _ = try await store.query(index: "\\Ticket.priority", in: 0 ..< 1)
        // Writes after the ordered view exists must keep it current.
        _ = try await store.update(ids: ["001", "002"]) { $0.priority = 99 }
        _ = try await store.delete(ids: ["003", "010"])
        _ = try await store.put(ticket(500, priority: 1000), id: "500")

        let all = try await store.query { _ in true }
        let expected = all.filter { (10 ..< 20).contains($0.value.priority) }
            .sorted { ($0.value.priority, $0.id) < ($1.value.priority, $1.id) }
        let ranged = try await store.query(index: "\\Ticket.priority", in: 10 ..< 20)
        #expect(ranged.map(\.id) == expected.map(\.id))

        let descending = try await store.query(index: "\\Ticket.priority", in: 10..., order: .reverse, limit: 5)
        let expectedDescending = all.filter { $0.value.priority >= 10 }
            .sorted { ($0.value.priority, $0.id) > ($1.value.priority, $1.id) }.prefix(5)
        #expect(descending.map(\.id) == expectedDescending.map(\.id))
        #expect(descending.first?.id == "500")

        let page = try await store.query(index: "\\Ticket.priority", in: ...20, limit: 3, offset: 2)
        let expectedPage = all.filter { $0.value.priority <= 20 }
            .sorted { ($0.value.priority, $0.id) < ($1.value.priority, $1.id) }.dropFirst(2).prefix(3)
        #expect(page.map(\.id) == expectedPage.map(\.id))

        #expect(try await store.count(index: "\\Ticket.priority", in: 10 ..< 20) == expected.count)
        #expect(try await store.count(index: "\\Ticket.priority", equals: 99) == all.count { $0.value.priority == 99 })
        #expect(try await store.query(index: "\\Ticket.priority", in: "a" ..< "z").isEmpty)

        let start = Date(timeIntervalSinceReferenceDate: 50 * 86400)
        let dated = try await store.query(index: "\\Ticket.due", in: start ..< start.addingTimeInterval(10 * 86400))
        #expect(dated.map(\.id) == all.filter { $0.value.due >= start && $0.value.due < start.addingTimeInterval(10 * 86400) }
            .sorted { ($0.value.due, $0.id) < ($1.value.due, $1.id) }.map(\.id))

        let ordered = try await store.query(index: "\\Ticket.priority", limit: 4)
        #expect(ordered.map(\.value.priority) == all.map(\.value.priority).sorted().prefix(4).map { $0 })

        let planned = try await store.query(#Predicate<Ticket> {
            $0.priority >= 10 && $0.priority < 20 && $0.project == "p1"
        })
        let scanned = all.filter { $0.value.priority >= 10 && $0.value.priority < 20 && $0.value.project == "p1" }
        #expect(planned.map(\.id) == scanned.map(\.id))
        let before = try await store.query(#Predicate<Ticket> { $0.due < start })
        #expect(before.map(\.id) == all.filter { $0.value.due < start }.map(\.id))
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func orAndPrefixPredicatesUseIndexesAndMatchScans(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Ticket>(engine, at: url, indexes: indexes + [NoDataIndex(\.project)])
        _ = try await store.insert((0 ..< 300).map { (id: String(format: "%03d", $0), value: ticket($0)) })
        _ = try await store.put(ticket(900, title: "user9z"), id: "odd")
        let all = try await store.query { _ in true }

        let either = try await store.query(#Predicate<Ticket> { $0.priority == 3 || $0.project == "p2" })
        #expect(either.map(\.id) == all.filter { $0.value.priority == 3 || $0.value.project == "p2" }.map(\.id))

        let nested = try await store.query(#Predicate<Ticket> {
            ($0.priority < 2 || $0.priority > 37) && $0.project == "p1"
        })
        #expect(nested.map(\.id) == all.filter {
            ($0.value.priority < 2 || $0.value.priority > 37) && $0.value.project == "p1"
        }.map(\.id))

        // One unindexed branch makes `||` unplannable; the scan fallback must still be exact.
        let mixed = try await store.query(#Predicate<Ticket> { $0.priority == 3 || $0.title == "Ticket 7" })
        #expect(mixed.map(\.id) == all.filter { $0.value.priority == 3 || $0.value.title == "Ticket 7" }.map(\.id))

        let prefixed = try await store.query(#Predicate<Ticket> { $0.email.starts(with: "user1") })
        #expect(prefixed.map(\.id) == all.filter { $0.value.email.hasPrefix("user1") }.map(\.id))
        let none = try await store.query(#Predicate<Ticket> { $0.email.starts(with: "nobody") })
        #expect(none.isEmpty)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func compoundIndexesMatchEqualityAndRange(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Ticket>(engine, at: url, indexes: indexes)
        _ = try await store.insert((0 ..< 60).map { (id: "\($0)", value: ticket($0)) })
        let exact = try await store.query(index: "project-priority", equals: NoDataCompoundKey("p1", 4))
        #expect(exact.map(\.id) == ["4"])
        let range = try await store.query(
            index: "project-priority", in: NoDataCompoundKey("p1", 0) ..< NoDataCompoundKey("p1", 20)
        )
        #expect(range.map(\.value.priority) == (0 ..< 60).filter { $0 % 3 == 1 }.map { $0 % 40 }.filter { $0 < 20 }.sorted())
        #expect(range.allSatisfy { $0.value.project == "p1" })
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func uniqueIndexesRejectDuplicatesIncludingAfterReopen(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Ticket>(engine, at: url, indexes: indexes)
            _ = try await store.insert([(id: "a", value: ticket(1)), (id: "b", value: ticket(2))])
            await #expect(throws: NoDataError.uniqueConstraintViolated) {
                try await store.put(ticket(1), id: "c")
            }
            await #expect(throws: NoDataError.uniqueConstraintViolated) {
                try await store.insert([(id: "c", value: ticket(3)), (id: "d", value: ticket(3))])
            }
            _ = try await store.update(id: "a") { $0.title = "same email is fine" }
            // Swapping keys inside one transaction is allowed because the final state is unique.
            _ = try await store.transaction { transaction in
                try transaction.put(ticket(2, title: "swapped"), id: "a")
                try transaction.put(ticket(1, title: "swapped"), id: "b")
            }
            _ = try await store.delete(id: "a")
            _ = try await store.put(ticket(2), id: "c")
            #expect(try await store.count == 2)
        }
        // Unsaved index: the first write after reopening must rebuild it before checking.
        try? FileManager.default.removeItem(at: url.appendingPathExtension("index"))
        let reopened = try NoData<Ticket>(engine, at: url, indexes: indexes)
        await #expect(throws: NoDataError.uniqueConstraintViolated) {
            try await reopened.put(ticket(1), id: "z")
        }
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func wordSearchIsCaseAndAccentInsensitive(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Ticket>(engine, at: url, indexes: indexes)
        _ = try await store.insert([
            (id: "1", value: ticket(1, title: "Café crash on launch")),
            (id: "2", value: ticket(2, title: "Crash when CAFE menu opens")),
            (id: "3", value: ticket(3, title: "Launch screen typo")),
        ])
        #expect(try await store.search(index: "title", matching: "cafe crash").map(\.id) == ["1", "2"])
        #expect(try await store.search(index: "title", matching: "LAUNCH").map(\.id) == ["1", "3"])
        #expect(try await store.search(index: "title", matching: "crash laun", prefix: true).map(\.id) == ["1"])
        #expect(try await store.search(index: "title", matching: "crash laun").isEmpty)
        #expect(try await store.search(index: "title", matching: "  ").isEmpty)
    }

    @Test(arguments: [NoDataDurability.barrier, .full])
    func strongerDurabilityModesPersist(_ durability: NoDataDurability) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Ticket>(.protobuf, at: url, durability: durability)
            _ = try await store.put(ticket(1), id: "1")
        }
        #expect(try await NoData<Ticket>(.protobuf, at: url).get(id: "1") == ticket(1))
    }

    private func ticket(_ number: Int, priority: Int? = nil, title: String? = nil) -> Ticket {
        Ticket(
            title: title ?? "Ticket \(number)", priority: priority ?? number % 40,
            due: Date(timeIntervalSinceReferenceDate: Double(number % 100) * 86400),
            email: "user\(number)@example.com", project: "p\(number % 3)"
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("database")
    }
}

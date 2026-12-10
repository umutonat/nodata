import CryptoKit
import Foundation
import NoData
import Testing

struct MigrationTests {
    @Test(arguments: [NoDataEngine.json, .protobuf])
    func migrateChangesTypeEngineAndEncryption(_ engine: NoDataEngine) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldURL = directory.appendingPathComponent("old")
        let newURL = directory.appendingPathComponent("new")
        let old = try NoData<Ticket>(engine, at: oldURL)
        _ = try await old.insert((0 ..< 2500).map { (id: "t\($0)", value: ticket($0)) })
        _ = try await old.delete(id: "t7")

        let target: NoDataEngine = engine == .json ? .protobuf : .json
        let encryption = try NoDataEncryption(key: SymmetricKey(size: .bits256))
        let new = try NoData<TicketV2>(target, at: newURL, encryption: encryption)
        let copied = try await new.migrate(from: old, batchSize: 700) { _, ticket in
            ticket.priority == 0 ? nil : TicketV2(title: ticket.title, urgent: ticket.priority > 30, owner: ticket.email)
        }
        let expected = (0 ..< 2500).filter { $0 != 7 && $0 % 40 != 0 }
        #expect(copied == expected.count)
        #expect(try await new.count == expected.count)
        #expect(try await new.get(id: "t35") == TicketV2(title: "Ticket 35", urgent: true, owner: "user35@example.com"))
        #expect(try await new.get(id: "t40") == nil)
        #expect(try await old.count == 2499)

        let picked = try await new.get(ids: ["t3", "missing", "t1"])
        #expect(picked.map(\.id) == ["t3", "t1"])
        #expect(try await new.ids().count == expected.count)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func batchPutInsertsAndReplacesInOneRecord(_ engine: NoDataEngine) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try NoData<Ticket>(engine, at: directory.appendingPathComponent("store"))
        _ = try await store.put(ticket(1), id: "a")
        let before = await store.currentRevision
        let receipts = try await store.put([(id: "a", value: ticket(2)), (id: "b", value: ticket(3))])
        #expect(receipts.map(\.revision) == [before + 1, before + 2])
        #expect(try await store.get(id: "a") == ticket(2))
        #expect(try await store.count == 2)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func automaticCompactionReclaimsOverwrittenSpace(_ engine: NoDataEngine) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("store")
        let store = try NoData<Ticket>(
            engine, at: url, indexes: [NoDataIndex(\.priority)],
            compaction: .automatic(wasteRatio: 0.5, minimumBytes: 64 * 1024)
        )
        _ = try await store.query(index: "\\Ticket.priority", equals: 1)
        for round in 0 ..< 6 {
            for id in 0 ..< 200 {
                _ = try await store.put(ticket(id + round), id: "\(id)")
            }
        }
        #expect(await store.oldestAvailableRevision > 0)
        let size = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        #expect(size < 200 * 6 * 150)
        #expect(try await store.count == 200)
        #expect(try await store.get(id: "7") == ticket(12))
        let indexed = try await store.query(index: "\\Ticket.priority", equals: 12).map(\.id)
        #expect(try await indexed == store.query { $0.priority == 12 }.map(\.id))

        await #expect(throws: NoDataError.invalidCapacity) {
            try NoData<Ticket>(engine, at: directory.appendingPathComponent("bad"), compaction: .automatic(wasteRatio: 1))
        }
    }

    @Test(arguments: [NoDataCompression.lzfse, .zlib], [false, true])
    func compressedDocumentsShrinkAndMixWithPlainOnes(_ compression: NoDataCompression, encrypted: Bool) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let encryption = encrypted ? try NoDataEncryption(key: SymmetricKey(size: .bits256)) : nil
        let plainURL = directory.appendingPathComponent("plain")
        let packedURL = directory.appendingPathComponent("packed")
        let documents = (0 ..< 300).map { index in
            (id: "\(index)", value: Ticket(
                title: String(repeating: "Repeated title text \(index % 7) ", count: 8), priority: index,
                due: Date(timeIntervalSinceReferenceDate: 0), email: "u\(index)@example.com", project: "p"
            ))
        }
        do {
            let plain = try NoData<Ticket>(.protobuf, at: plainURL, encryption: encryption)
            _ = try await plain.insert(documents)
            let packed = try NoData<Ticket>(.protobuf, at: packedURL, encryption: encryption, compression: compression)
            _ = try await packed.insert(documents)
            _ = try await packed.put(documents[0].value, id: "single")
        }
        let plainSize = try #require(FileManager.default.attributesOfItem(atPath: plainURL.path)[.size] as? Int)
        let packedSize = try #require(FileManager.default.attributesOfItem(atPath: packedURL.path)[.size] as? Int)
        #expect(packedSize * 3 < plainSize * 2, "\(packedSize) vs \(plainSize)")

        // Reopening with compression off still reads compressed documents, and new ones are written plain.
        let reopened = try NoData<Ticket>(.protobuf, at: packedURL, encryption: encryption)
        _ = try await reopened.put(documents[1].value, id: "later")
        #expect(try await reopened.get(id: "17") == documents[17].value)
        #expect(try await reopened.get(id: "later") == documents[1].value)
        #expect(try await reopened.query { $0.priority >= 0 }.count == 302)
        #expect(try await reopened.changes(after: 300).map(\.value) == [documents[0].value, documents[1].value])
    }

    @Test(arguments: [false, true], [NoDataCompression.none, .lzfse])
    func partialUpdatesWriteOnlyChangedFields(_ encrypted: Bool, _ compression: NoDataCompression) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("store")
        let encryption = encrypted ? try NoDataEncryption(key: SymmetricKey(size: .bits256)) : nil
        // A large field that never changes; each update touches only small ones.
        let body = (0 ..< 400).map { "word\($0)" }.joined(separator: " ")
        let large = Ticket(
            title: body, priority: 0, due: Date(timeIntervalSinceReferenceDate: 0), email: "a@example.com", project: "p"
        )
        let indexes = [NoDataIndex(\Ticket.priority)]
        do {
            let store = try NoData<Ticket>(.protobuf, at: url, indexes: indexes, encryption: encryption, compression: compression)
            _ = try await store.put(large, id: "big")
            _ = try await store.query(index: "\\Ticket.priority", equals: 0)
            let before = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
            for step in 1 ... 20 {
                _ = try await store.update(id: "big") { $0.priority = step; $0.email = "user\(step)@example.com" }
            }
            let after = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
            // Twenty full rewrites would add twenty copies of the body.
            #expect((after - before) * 4 < (before - 64) * 20, "\(after - before) vs \(before)")
            var expected = large
            expected.priority = 20
            expected.email = "user20@example.com"
            #expect(try await store.get(id: "big") == expected)
            #expect(try await store.query { $0.priority == 20 }.map(\.id) == ["big"])
            #expect(try await store.query(index: "\\Ticket.priority", equals: 20).map(\.id) == ["big"])
            #expect(try await store.query(index: "\\Ticket.priority", equals: 19).isEmpty)
            let history = try await store.changes(after: 0)
            #expect(history.count == 21)
            #expect(history[5].value?.priority == 5)
            #expect(history[5].value?.title == body)
            try await store.compact(through: store.currentRevision)
            #expect(try await store.get(id: "big") == expected)
            _ = try await store.update(id: "big") { $0.project = "after compaction" }
        }
        let reopened = try NoData<Ticket>(.protobuf, at: url, indexes: indexes, encryption: encryption)
        #expect(try await reopened.get(id: "big")?.project == "after compaction")
        #expect(try await reopened.get(id: "big")?.title == body)
        #expect(try await reopened.query { $0.title == body }.count == 1)
    }

    private func ticket(_ number: Int) -> Ticket {
        Ticket(
            title: "Ticket \(number)", priority: number % 40, due: Date(timeIntervalSinceReferenceDate: 0),
            email: "user\(number)@example.com", project: "p"
        )
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
}

import Foundation
@testable import NoData
import Testing

struct TransactionTests {
    @Test(arguments: [NoDataEngine.json, .protobuf])
    func transactionCommitsMixedWritesAtomically(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url)
            _ = try await store.insert([(id: "a", value: note("A")), (id: "b", value: note("B"))])
            let receipts = try await store.transaction { transaction in
                var a = try #require(try transaction.get(id: "a"))
                a.title = "A2"
                try transaction.put(a, id: "a")
                try transaction.delete(id: "b")
                try transaction.put(note("C"), id: "c")
                #expect(try transaction.get(id: "b") == nil)
                #expect(try transaction.get(id: "c")?.title == "C")
            }
            #expect(receipts.map(\.revision) == [3, 4, 5])
        }
        let reopened = try NoData<Note>(engine, at: url)
        #expect(try await reopened.get(id: "a")?.title == "A2")
        #expect(try await reopened.get(id: "b") == nil)
        #expect(try await reopened.get(id: "c")?.title == "C")
        #expect(try await reopened.changes(after: 2).map(\.id) == ["a", "b", "c"])
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func failedTransactionWritesNothing(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(engine, at: url)
        _ = try await store.put(note("A"), id: "a")
        await #expect(throws: NoDataError.revisionConflict) {
            try await store.transaction { transaction in
                try transaction.put(note("B"), id: "b")
                try transaction.expect(id: "a", revision: 99)
            }
        }
        #expect(await store.currentRevision == 1)
        #expect(try await store.get(id: "b") == nil)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func conditionalWritesRejectStaleRevisions(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(engine, at: url)
        let created = try await store.put(note("A"), id: "a", ifRevision: 0)
        await #expect(throws: NoDataError.revisionConflict) {
            try await store.put(note("dup"), id: "a", ifRevision: 0)
        }
        let updated = try await store.put(note("A2"), id: "a", ifRevision: created.revision)
        await #expect(throws: NoDataError.revisionConflict) {
            try await store.put(note("stale"), id: "a", ifRevision: created.revision)
        }
        #expect(await store.revision(of: "a") == updated.revision)
        await #expect(throws: NoDataError.revisionConflict) {
            try await store.delete(id: "a", ifRevision: created.revision)
        }
        #expect(try await store.delete(id: "a", ifRevision: updated.revision))
        #expect(await store.revision(of: "a") == nil)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func transactionCapacityCountsDeletes(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<Note>(engine, at: url, maximumLiveDocuments: 1)
        _ = try await store.put(note("A"), id: "a")
        _ = try await store.transaction { transaction in
            try transaction.delete(id: "a")
            try transaction.put(note("B"), id: "b")
        }
        await #expect(throws: NoDataError.capacityExceeded) {
            try await store.transaction { transaction in
                try transaction.put(note("C"), id: "c")
            }
        }
        #expect(await store.count == 1)
    }

    @Test func failedRollbackBlocksWritesUntilReopen() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try DocumentStore<Note>(at: url) { point in
                if point == .beforeFileSync || point == .beforeRollback {
                    throw POSIXError(.EIO)
                }
            }
            await #expect(throws: NoDataError.rollbackFailed) { try await store.put(note("A"), id: "a") }
            await #expect(throws: NoDataError.rollbackFailed) { try await store.put(note("B"), id: "b") }
        }
        let reopened = try DocumentStore<Note>(at: url)
        #expect(try await reopened.get(id: "b") == nil)
        _ = try await reopened.put(note("C"), id: "c")
        #expect(try await reopened.get(id: "c")?.title == "C")
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func concurrentWritesShareSyncsAndAllPersist(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url)
            let receipts = try await withThrowingTaskGroup(of: WriteReceipt.self) { group in
                for index in 0 ..< 200 {
                    group.addTask { try await store.put(note("n\(index)"), id: "\(index)") }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(Set(receipts.map(\.revision)) == Set(1 ... 200))
            #expect(try await store.get(id: "199")?.title == "n199")
            #expect(await store.count == 200)
        }
        let reopened = try NoData<Note>(engine, at: url)
        #expect(await reopened.count == 200)
        #expect(try await reopened.changes(after: 0, limit: 500).map(\.revision) == Array(1 ... 200))
    }

    @Test func failedSharedSyncRollsBackEveryWriteInTheGroup() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let failing = SyncFailureSwitch()
        do {
            let store = try DocumentStore<Note>(at: url) { point in
                if failing.isOn, point == .beforeFileSync {
                    throw POSIXError(.EIO)
                }
            }
            _ = try await store.put(note("kept"), id: "kept")
            failing.isOn = true
            let results = await withTaskGroup(of: Bool.self) { group in
                for index in 0 ..< 20 {
                    group.addTask { await (try? store.put(note("lost"), id: "lost-\(index)")) != nil }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
            #expect(!results.contains(true))
            failing.isOn = false
            #expect(await store.count == 1)
            #expect(await store.currentRevision == 1)
            _ = try await store.put(note("after"), id: "after")
            #expect(await store.currentRevision == 2)
        }
        let reopened = try DocumentStore<Note>(at: url)
        #expect(await reopened.count == 2)
        #expect(try await reopened.get(id: "lost-0") == nil)
        #expect(try await reopened.changes(after: 0).map(\.revision) == [1, 2])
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

private final class SyncFailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

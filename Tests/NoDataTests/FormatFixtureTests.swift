import CryptoKit
import Foundation
import NoData
import Testing

/// Opens journals written by an earlier release, so format changes cannot silently break existing files.
/// Regenerate only for an intentional, documented format change: `NODATA_WRITE_FIXTURES=1 swift test --filter FormatFixtureTests`,
/// then delete the generated `.hint` and `.lock` files; only the journals are fixtures.
struct FormatFixtureTests {
    private static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/v1", isDirectory: true)
    private static let writing = ProcessInfo.processInfo.environment["NODATA_WRITE_FIXTURES"] != nil

    @Test(arguments: [NoDataEngine.json, .protobuf], [false, true])
    func earlierJournalsStillOpen(_ engine: NoDataEngine, encrypted: Bool) async throws {
        let name = "\(engine == .json ? "json" : "protobuf")-\(encrypted ? "encrypted" : "plain")"
        let fixture = Self.directory.appendingPathComponent(name)
        let encryption = encrypted ? try NoDataEncryption(key: SymmetricKey(data: Data(repeating: 7, count: 32))) : nil
        if Self.writing {
            try? FileManager.default.removeItem(at: fixture)
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            let store = try NoData<Note>(engine, at: fixture, encryption: encryption)
            _ = try await store.insert([(id: "a", value: note("first")), (id: "b", value: note("second")), (id: "c", value: note("third"))])
            _ = try await store.update(id: "a") { $0.title = "first, edited" }
            _ = try await store.delete(id: "b")
            _ = try await store.put(note("fourth"), id: "d")
            return
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let url = copy.appendingPathComponent("database")
        try FileManager.default.copyItem(at: fixture, to: url)

        let store = try NoData<Note>(engine, at: url, encryption: encryption)
        #expect(try await store.ids() == ["a", "c", "d"])
        #expect(try await store.get(id: "a") == note("first, edited"))
        #expect(try await store.get(id: "d") == note("fourth"))
        #expect(await store.currentRevision == 6)
        let history = try await store.changes(after: 0)
        #expect(history.map(\.id) == ["a", "b", "c", "a", "b", "d"])
        #expect(history.map { $0.value == nil } == [false, false, false, false, true, false])
        _ = try await store.put(note("fifth"), id: "e")
        #expect(try await store.count == 4)
    }

    @Test(arguments: [NoDataEngine.json, .protobuf], [false, true])
    func inspectionSummarizesWithoutTheKey(_ engine: NoDataEngine, encrypted: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("database")
        let encryption = encrypted ? try NoDataEncryption(key: SymmetricKey(size: .bits256)) : nil
        do {
            let store = try NoData<Note>(engine, at: url, encryption: encryption)
            _ = try await store.insert([(id: "a", value: note("1")), (id: "b", value: note("2"))])
            try await store.compact(through: store.currentRevision)
            _ = try await store.delete(id: "a")
            _ = try await store.put(note("3"), id: "c")
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("partial".utf8))
        try handle.close()

        let report = try NoDataInspection.inspect(url)
        #expect(report.engine == engine)
        #expect(report.typeName == String(reflecting: Note.self))
        #expect(report.isEncrypted == encrypted)
        #expect(report.liveDocuments == 2)
        #expect(report.deletedDocuments == 1)
        #expect(report.latestRevision == 4)
        #expect(report.compactedThrough == 2)
        #expect(report.incompleteTailBytes == 7)
        // Checkpoint, one snapshot record, then the delete and the put.
        #expect(report.recordCount == 4)
    }

    private func note(_ title: String) -> Note {
        Note(title: title, tags: ["fixture"], counters: ["views": 3], unsignedCounters: ["likes": UInt64.max])
    }
}

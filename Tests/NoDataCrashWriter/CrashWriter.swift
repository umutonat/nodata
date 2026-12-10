import CryptoKit
import Foundation
import NoData

/// `write` mutates the store until killed, logging each acknowledged revision; `verify` checks the reopened store.
struct CrashWriter {
    private static let maximumBatch = 6
    private static let concurrentWriters = 12

    private let isWriter: Bool
    private let engine: NoDataEngine
    private let database: URL
    private let acknowledgements: URL

    init(arguments: [String]) throws {
        guard arguments.count == 5, ["write", "verify"].contains(arguments[1]),
              ["json", "protobuf"].contains(arguments[2])
        else { throw CrashFailure("usage: NoDataCrashWriter write|verify json|protobuf <database> <acks>") }
        isWriter = arguments[1] == "write"
        engine = arguments[2] == "json" ? .json : .protobuf
        database = URL(fileURLWithPath: arguments[3])
        acknowledgements = URL(fileURLWithPath: arguments[4])
    }

    func run() async throws {
        let store = try NoData<CrashDocument>(
            engine, at: database, indexes: [NoDataIndex("parity") { $0.revision % 2 }],
            encryption: NoDataEncryption(key: SymmetricKey(data: Data(repeating: 0x2A, count: 32)))
        )
        if isWriter {
            try await write(to: store)
        } else {
            try await verify(store)
        }
    }

    private func write(to store: NoData<CrashDocument>) async throws {
        if !FileManager.default.fileExists(atPath: acknowledgements.path) {
            FileManager.default.createFile(atPath: acknowledgements.path, contents: nil)
        }
        let log = try FileHandle(forWritingTo: acknowledgements)
        _ = try log.seekToEnd()
        for step in 1... {
            if step.isMultiple(of: 40) {
                try await store.compact(through: store.currentRevision)
                continue
            }
            if step.isMultiple(of: 7) {
                try await writeConcurrently(to: store, log: log)
                continue
            }
            let base = await store.currentRevision
            let receipts: [WriteReceipt]
            switch Int.random(in: 0 ..< 10) {
            case 0 ..< 3:
                receipts = try await [store.put(Self.document(base + 1), id: Self.randomID())]
            case 3 ..< 5:
                var fresh: [String] = []
                for id in Set((0 ..< Int.random(in: 1 ... Self.maximumBatch)).map { _ in Self.randomID() }) {
                    if await store.revision(of: id) == nil {
                        fresh.append(id)
                    }
                }
                receipts = try await store.insert(fresh.enumerated().map { offset, id in
                    (id: id, value: Self.document(base + UInt64(offset) + 1))
                })
            default:
                let ids = Array(Set((0 ..< Int.random(in: 1 ... Self.maximumBatch)).map { _ in Self.randomID() }))
                receipts = try await store.transaction { transaction in
                    for (offset, id) in ids.enumerated() {
                        if Bool.random(), try transaction.get(id: id) != nil {
                            try transaction.delete(id: id)
                        } else {
                            try transaction.put(Self.document(base + UInt64(offset) + 1), id: id)
                        }
                    }
                }
            }
            guard let last = receipts.last else { continue }
            guard last.revision == base + UInt64(receipts.count) else {
                throw CrashFailure("receipts did not use consecutive revisions after \(base)")
            }
            try log.write(contentsOf: Data("\(last.revision)\n".utf8))
        }
    }

    /// Several writers share fsyncs; the highest revision is acknowledged once every writer has returned.
    private func writeConcurrently(to store: NoData<CrashDocument>, log: FileHandle) async throws {
        let ids = Array(Set((0 ..< Self.concurrentWriters).map { _ in Self.randomID() }))
        let revisions = try await withThrowingTaskGroup(of: UInt64.self) { group in
            for id in ids {
                group.addTask {
                    // Revisions are assigned in actor order, so the single put lands at the current revision + 1.
                    let receipt = try await store.transaction { transaction in
                        try transaction.put(Self.document(transaction.currentRevision + 1), id: id)
                    }
                    return receipt[0].revision
                }
            }
            return try await group.reduce(into: [UInt64]()) { $0.append($1) }
        }
        if let highest = revisions.max() {
            try log.write(contentsOf: Data("\(highest)\n".utf8))
        }
    }

    private func verify(_ store: NoData<CrashDocument>) async throws {
        let log = (try? String(contentsOf: acknowledgements, encoding: .utf8)) ?? ""
        let acknowledged = log.split(separator: "\n").last.flatMap { UInt64($0) } ?? 0
        let current = await store.currentRevision
        guard current >= acknowledged else {
            throw CrashFailure("lost acknowledged revision \(acknowledged); store is at \(current)")
        }
        guard current - acknowledged <= UInt64(max(Self.maximumBatch, Self.concurrentWriters)) else {
            throw CrashFailure("store is at \(current), beyond one in-flight write after \(acknowledged)")
        }

        var latest: [String: NoDataChange<CrashDocument>] = [:]
        var cursor = await store.oldestAvailableRevision
        while true {
            let page = try await store.changes(after: cursor, limit: 256)
            guard !page.isEmpty else { break }
            for change in page {
                guard change.revision == cursor + 1 else {
                    throw CrashFailure("change history skips from \(cursor) to \(change.revision)")
                }
                cursor = change.revision
                latest[change.id] = change
            }
        }
        guard cursor == current else { throw CrashFailure("change history ends at \(cursor), not \(current)") }

        let live = try await store.query { _ in true }
        guard await live.count == (store.count) else { throw CrashFailure("live count differs from a full scan") }
        for (id, value) in live {
            guard await store.revision(of: id) == value.revision else {
                throw CrashFailure("\(id) is indexed at a different revision than its value \(value.revision)")
            }
            if let change = latest[id], change.value != value {
                throw CrashFailure("\(id) differs from its latest change at \(change.revision)")
            }
        }
        for (id, change) in latest where change.value == nil {
            guard try await store.get(id: id) == nil else { throw CrashFailure("deleted \(id) is still readable") }
        }
        for parity: UInt64 in [0, 1] {
            let indexed = try await store.query(index: "parity", equals: parity).map(\.id)
            let scanned = live.filter { $0.value.revision % 2 == parity }.map(\.id)
            guard indexed == scanned else { throw CrashFailure("parity \(parity) index differs from a full scan") }
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: database.deletingLastPathComponent().path)
            .filter { $0.hasSuffix(".tmp") || $0.hasSuffix(".tmp.lock") }
        guard leftovers.isEmpty else { throw CrashFailure("interrupted replacement files remain: \(leftovers)") }
        print("OK revision=\(current) acknowledged=\(acknowledged) live=\(live.count)")
    }

    private static func document(_ revision: UInt64) -> CrashDocument {
        CrashDocument(revision: revision, payload: String(repeating: "x", count: Int.random(in: 0 ... 3000)))
    }

    private static func randomID() -> String {
        "doc-\(Int.random(in: 0 ..< 300))"
    }
}

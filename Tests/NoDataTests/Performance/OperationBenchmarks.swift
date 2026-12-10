import CryptoKit
import Darwin
import Foundation
import NoData
import Testing

/// Per-call costs through the public API: `NODATA_OPERATION_BENCHMARK=1 swift test -c release --filter OperationBenchmarks`.
struct OperationBenchmarks {
    private static let isEnabled = ProcessInfo.processInfo.environment["NODATA_OPERATION_BENCHMARK"] != nil
    private static let preload = 100_000
    private static let operations = 1000

    @Test(.enabled(if: isEnabled), arguments: [NoDataEngine.json, .protobuf])
    func singleOperationCosts(_ engine: NoDataEngine) async throws {
        for (label, encryption, indexed) in try [
            ("plain", nil as NoDataEncryption?, false),
            ("indexed", nil, true),
            ("encrypted", NoDataEncryption(key: SymmetricKey(size: .bits256)), false),
        ] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let indexes: [NoDataIndex<BenchmarkDocument>] = indexed ? [NoDataIndex("category") { $0.category }] : []
            let store = try NoData<BenchmarkDocument>(engine, at: url, indexes: indexes, encryption: encryption)
            for start in stride(from: 0, to: Self.preload, by: 2000) {
                _ = try await store.insert((start ..< start + 2000).map { (id: "\($0)", value: document($0)) })
            }
            if indexed {
                _ = try await store.query(index: "category", equals: "segment-0")
                var matches = 0
                let query = try await measure {
                    for segment in 1 ... 10 {
                        matches = try await store.query(index: "category", equals: "segment-\(segment)").count
                    }
                }
                print("\(engine) indexed query (\(matches) matches): \(query / 10)")
            }
            let ids = (0 ..< Self.operations).map { "\(($0 * 97) % Self.preload)" }
            let put = try await measure {
                for (offset, id) in ids.enumerated() {
                    _ = try await store.put(document(Self.preload + offset), id: "new-\(id)")
                }
            }
            let get = try await measure {
                for id in ids {
                    _ = try await store.get(id: id)
                }
            }
            var generator = SystemRandomNumberGenerator()
            let scattered = (0 ..< Self.operations).map { _ in "\(Int.random(in: 0 ..< Self.preload, using: &generator))" }
            let randomGet = try await measure {
                for id in scattered {
                    _ = try await store.get(id: id)
                }
            }
            let update = try await measure {
                for id in ids {
                    _ = try await store.update(id: id) { $0.title = "changed" }
                }
            }
            let delete = try await measure {
                for id in ids {
                    _ = try await store.delete(id: id)
                }
            }
            print(
                "\(engine) \(label): put \(perCall(put)) µs, get \(perCall(get)) µs, "
                    + "random get \(perCall(randomGet)) µs, update \(perCall(update)) µs, delete \(perCall(delete)) µs"
            )
        }
    }

    @Test(.enabled(if: isEnabled), arguments: [NoDataEngine.json, .protobuf])
    func concurrentPutThroughput(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try NoData<BenchmarkDocument>(engine, at: url)
        let writers = 16
        let perWriter = 250
        let elapsed = try await measure {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for writer in 0 ..< writers {
                    group.addTask {
                        for index in 0 ..< perWriter {
                            let number = writer * perWriter + index
                            _ = try await store.put(document(number), id: "\(number)")
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        #expect(await store.count == writers * perWriter)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("\(engine): \(writers) concurrent writers, \(Int(Double(writers * perWriter) / seconds)) puts/s")
    }

    /// Live heap bytes held by one open store, from malloc statistics; engines run one after another.
    @Test(.enabled(if: isEnabled))
    func heapBytesPerLiveDocument() async throws {
        for engine in [NoDataEngine.json, .protobuf] {
            for indexed in [false, true] {
                let url = temporaryURL()
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                let indexes: [NoDataIndex<BenchmarkDocument>] = indexed ? [NoDataIndex(\BenchmarkDocument.category)] : []
                do {
                    let store = try NoData<BenchmarkDocument>(engine, at: url, indexes: indexes)
                    for start in stride(from: 0, to: 200_000, by: 2000) {
                        _ = try await store.insert((start ..< start + 2000).map { (id: "\($0)", value: document($0)) })
                    }
                    if indexed {
                        _ = try await store.query(#Predicate<BenchmarkDocument> { $0.category == "segment-0" })
                    }
                }
                let before = heapInUse()
                var store: NoData<BenchmarkDocument>? = try NoData<BenchmarkDocument>(engine, at: url, indexes: indexes)
                #expect(await store?.count == 200_000)
                if indexed {
                    _ = try await store?.query(#Predicate<BenchmarkDocument> { $0.category == "segment-0" })
                }
                let open = heapInUse()
                store = nil
                print("\(engine)\(indexed ? " indexed" : ""): ~\((open - before) / 200_000) heap bytes per live document")
            }
        }
    }

    private func heapInUse() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }

    private func measure(_ body: () async throws -> Void) async throws -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        try await body()
        return start.duration(to: clock.now)
    }

    private func perCall(_ duration: Duration) -> String {
        let microseconds = Double(duration.components.seconds) * 1e6 + Double(duration.components.attoseconds) / 1e12
        return String(format: "%.1f", microseconds / Double(Self.operations))
    }

    private func document(_ index: Int) -> BenchmarkDocument {
        BenchmarkDocument(
            number: index, title: "Item \(index)", category: "segment-\(index % 20)",
            payload: String(repeating: "x", count: 128),
            metadata: BenchmarkMetadata(
                source: "device-\(index % 5)", tags: ["tag-\(index % 10)", "batch"],
                details: BenchmarkDetails(
                    region: "region-\(index % 3)", score: Double(index % 100) / 10,
                    flags: ["active": index.isMultiple(of: 2)]
                )
            )
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("database")
    }
}

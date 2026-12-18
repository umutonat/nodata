import Foundation
@testable import NoData
import Testing

/// Reopen and index phases on an existing benchmark store (`.ndjson` or `.pbdb`), without rewriting it:
/// `NODATA_REOPEN_STORE=<path> swift test -c release --filter ReopenBenchmarks`. Rewrites the store's `.index`.
struct ReopenBenchmarks {
    private let index = NoDataIndex<BenchmarkDocument>("reopen-benchmark") { $0.number }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NODATA_REOPEN_STORE"] != nil))
    func reopenPhases() async throws {
        let url = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["NODATA_REOPEN_STORE"]))
        let engine: NoDataEngine = url.pathExtension == "ndjson" ? .json : .protobuf
        let clock = ContinuousClock()
        func timed(_ label: String, _ body: () async throws -> Void) async rethrows {
            let start = clock.now
            try await body()
            print("\(engine) \(label): \(start.duration(to: clock.now))")
        }
        try await timed("full replay") { _ = try open(url, engine, hints: false) }
        for _ in 0 ..< (Int(ProcessInfo.processInfo.environment["NODATA_REOPEN_REPEAT"] ?? "") ?? 3) {
            try await timed("hinted reopen") { _ = try open(url, engine, hints: true) }
        }
        do {
            let store = try open(url, engine, hints: true)
            for _ in 0 ..< (Int(ProcessInfo.processInfo.environment["NODATA_SCAN_REPEAT"] ?? "") ?? 1) {
                try await timed("full scan, no matches") {
                    let matches = try await store.scanCount()
                    #expect(matches.isEmpty)
                }
            }
        }
        try? FileManager.default.removeItem(at: IndexSnapshot.url(for: url))
        try await timed("index build") {
            let store = try open(url, engine, hints: true, indexed: true)
            #expect(try await store.query(index: "reopen-benchmark", equals: 500_007).count == 1)
        }
        for _ in 0 ..< 3 {
            try await timed("reopen with saved index + first query") {
                let store = try open(url, engine, hints: true, indexed: true)
                #expect(try await store.query(index: "reopen-benchmark", equals: 500_007).count == 1)
            }
        }
    }

    private func open(_ url: URL, _ engine: NoDataEngine, hints: Bool, indexed: Bool = false) throws -> NoDataBackend<BenchmarkDocument> {
        let indexes = indexed ? [index] : []
        let threshold: UInt64? = hints ? 1 << 20 : nil
        return switch engine {
        case .json: try .json(DocumentStore(at: url, hintThreshold: threshold, indexes: indexes))
        case .protobuf: try .protobuf(ProtobufDocumentStore(at: url, hintThreshold: threshold, indexes: indexes))
        }
    }
}

private extension NoDataBackend {
    func scanCount() async throws -> [(id: String, value: Value)] {
        switch self {
        case let .json(store): try await store.query { _ in false }
        case let .protobuf(store): try await store.query { _ in false }
        }
    }

    func query(index name: String, equals key: some Hashable & Sendable) async throws -> [(id: String, value: Value)] {
        switch self {
        case let .json(store): try await store.query(index: name, equals: IndexKey(key))
        case let .protobuf(store): try await store.query(index: name, equals: IndexKey(key))
        }
    }
}

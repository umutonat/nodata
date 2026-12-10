import Foundation
@testable import NoData
import Testing

/// Reopen phases on an existing protobuf store with a saved index:
/// `NODATA_REOPEN_STORE=<path to store.pbdb> swift test -c release --filter ReopenBenchmarks`.
struct ReopenBenchmarks {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NODATA_REOPEN_STORE"] != nil))
    func savedIndexReopenPhases() throws {
        let url = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["NODATA_REOPEN_STORE"]))
        let clock = ContinuousClock()
        do {
            var start = clock.now
            let plain = try ProtobufDocumentStore<BenchmarkDocument>(at: url)
            print("open without indexes: \(start.duration(to: clock.now))")
            withExtendedLifetime(plain) {}
            start = clock.now
            let hint = try JournalHint.load(
                for: url, from: FileHandle(forReadingFrom: url),
                collection: String(reflecting: BenchmarkDocument.self), cipher: JournalCipher(encryption: nil, collection: "")
            )
            print("hint load alone: \(start.duration(to: clock.now)), \(hint != nil)")
        }
        for _ in 0 ..< 3 {
            var start = clock.now
            let store = try ProtobufDocumentStore<BenchmarkDocument>(at: url, indexes: [NoDataIndex(\BenchmarkDocument.number)])
            let open = start.duration(to: clock.now)
            start = clock.now
            let contents = IndexSnapshot.load(
                for: url, signature: "\\BenchmarkDocument.number", revision: 0, length: 0, cipher: JournalCipher(encryption: nil, collection: "")
            )
            let parse = start.duration(to: clock.now)
            print("open with saved index: \(open); snapshot read alone (rejected): \(parse), \(contents == nil)")
            withExtendedLifetime(store) {}
        }
    }
}

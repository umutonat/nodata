import Foundation
@testable import NoData
import Testing

/// Decode cost per document, single-threaded: `NODATA_OPERATION_BENCHMARK=1 swift test -c release --filter CodecBenchmarks`.
struct CodecBenchmarks {
    private static let isEnabled = ProcessInfo.processInfo.environment["NODATA_OPERATION_BENCHMARK"] != nil

    @Test(.enabled(if: isEnabled))
    func protobufDecodePaths() throws {
        let documents = (0 ..< 20000).map { index in
            BenchmarkDocument(
                number: index, title: "Item \(index)", category: "segment-\(index % 20)",
                payload: String(repeating: "x", count: 128),
                metadata: BenchmarkMetadata(
                    source: "device-\(index % 5)", tags: ["tag-\(index % 10)", "batch"],
                    details: BenchmarkDetails(
                        region: "region-\(index % 3)", score: Double(index % 100) / 10, flags: ["active": index.isMultiple(of: 2)]
                    )
                )
            )
        }
        let encoded = try documents.map { try ProtobufValueCodec.encode(ProtobufValueEncoder.encode($0)) }
        let clock = ContinuousClock()
        for _ in 0 ..< (Int(ProcessInfo.processInfo.environment["NODATA_CODEC_ROUNDS"] ?? "") ?? 2) {
            var start = clock.now
            for data in encoded {
                _ = try ProtobufValueDecoder.decode(BenchmarkDocument.self, fields: ProtobufWireDecoder.object(data))
            }
            let tree = start.duration(to: clock.now)
            start = clock.now
            for data in encoded {
                _ = try ProtobufDirectDecoder.decode(BenchmarkDocument.self, from: data)
            }
            let direct = start.duration(to: clock.now)
            start = clock.now
            for document in documents {
                _ = try JSONDecoder().decode(BenchmarkDocument.self, from: JSONEncoder().encode(document))
            }
            let json = start.duration(to: clock.now)
            let jsonEncoded = try documents.map { try JSONEncoder().encode($0) }
            start = clock.now
            for data in jsonEncoded {
                _ = try JSONDecoder().decode(BenchmarkDocument.self, from: data)
            }
            let foundation = start.duration(to: clock.now)
            start = clock.now
            for data in jsonEncoded {
                _ = try JSONDirectDecoder.decode(BenchmarkDocument.self, from: data)
            }
            let jsonDirect = start.duration(to: clock.now)
            print("JSON decode per document: JSONDecoder \(foundation / encoded.count), direct \(jsonDirect / encoded.count)")
            start = clock.now
            for document in documents {
                _ = try ProtobufValueCodec.encode(ProtobufValueEncoder.encode(document))
            }
            let encode = start.duration(to: clock.now)
            print(
                "per document: tree \(tree / encoded.count), direct \(direct / encoded.count), "
                    + "JSON encode+decode \(json / encoded.count), protobuf encode \(encode / encoded.count)"
            )
        }
    }
}

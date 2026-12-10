import Foundation

/// A `Record` message read in place, so scans can decode payloads without copying them out of the batch.
struct ProtobufRecordView {
    var id = ""
    var revision: UInt64 = 0
    var payload = 0 ..< 0
    var deleted = false

    init(_ bytes: UnsafeRawBufferPointer, record range: Range<Int>) throws {
        var reader = ProtobufWireDecoder.Reader(bytes, range: range)
        payload = range.lowerBound ..< range.lowerBound
        while reader.index < reader.end {
            let (field, wireType) = try reader.tag()
            switch (field, wireType) {
            case (1, 2): id = try reader.string()
            case (2, 0): revision = try reader.varint()
            case (3, 2): payload = try reader.lengthDelimited()
            case (4, 0): deleted = try reader.varint() != 0
            default: try reader.skip(wireType)
            }
        }
    }

    /// Reads every record of a serialized `Batch`; `nil` when the bytes are not a well-formed batch.
    static func records(in data: Data) -> [ProtobufRecordView]? {
        data.withUnsafeBytes { bytes in
            guard let spans = ProtobufRecordSpans.of(bytes) else { return nil }
            return try? spans.map { try ProtobufRecordView(bytes, record: $0) }
        }
    }
}

import Foundation
@testable import NoData
import Testing

struct ProtobufValueCodecTests {
    @Test func nestedValuesAndLargeIntegersRoundTrip() throws {
        let fields: [String: JSONValue] = [
            "details": .object([
                "items": .array([.null, .bool(false), .number(3.5), .string("a\nb")]),
                "signed": .integer(Int64.min),
                "unsigned": .unsignedInteger(UInt64.max),
                "empty": .object([:]),
            ]),
        ]
        let data = try ProtobufValueCodec.encode(fields)
        #expect(try ProtobufValueCodec.decode(data) == fields)
    }

    @Test func wireDecoderMatchesGeneratedMessages() throws {
        var value = Nodata_Storage_Value()
        value.stringValue = "first"
        var unknown = Data([0xF8, 0x01, 0x07]) // field 31 varint, unknown to the schema
        unknown.append(contentsOf: [0x08, 0x01]) // is_null = true after string: oneof keeps the last
        var object = Nodata_Storage_Object()
        object.fields = try ["later": value.serializedData() + unknown, "text": value.serializedData()]
        let data = try object.serializedData()
        #expect(try ProtobufValueCodec.decode(data) == ["later": .null, "text": .string("first")])
        let generated = try Nodata_Storage_Object(serializedBytes: data)
        #expect(try Set(generated.fields.keys) == Set(ProtobufValueCodec.decode(data).keys))

        for corrupt in [Data([0x0A]), Data([0x0A, 0x05, 0x0A]), Data([0x0A, 0x02, 0x12, 0x00]), Data([0x07])] {
            #expect(throws: NoDataError.corruptLog) { try ProtobufValueCodec.decode(corrupt) }
        }
        var invalidUTF8 = Nodata_Storage_Value()
        invalidUTF8.arrayValue = Data([0x0A, 0x03, 0x32, 0x01, 0xFF])
        let invalid = try Nodata_Storage_Object.with { $0.fields = try ["bad": invalidUTF8.serializedData()] }
            .serializedData()
        #expect(throws: NoDataError.corruptLog) { try ProtobufValueCodec.decode(invalid) }
    }

    @Test func directDecoderMatchesTreeDecoderWithoutFallback() throws {
        let note = Note(title: "Saved", tags: ["ios", "é"], counters: ["a": -5], unsignedCounters: ["b": UInt64.max])
        let fixture = ProtobufCodecFixture(
            data: Data([0, 1, 254]), date: Date(timeIntervalSinceReferenceDate: 12345.5), note: note, absent: nil
        )
        let document = BenchmarkDocument(
            number: 7, title: "Nested", category: "c", payload: "p",
            metadata: BenchmarkMetadata(
                source: "s", tags: ["x"], details: BenchmarkDetails(region: "r", score: 1.5, flags: ["on": true])
            )
        )
        let large = Dictionary(uniqueKeysWithValues: (0 ..< 40).map { ("key\($0)", $0) })
        #expect(try ProtobufDirectDecoder.decode(Note.self, from: ProtobufValueCodec.encode(ProtobufValueEncoder.encode(note))) == note)
        #expect(try ProtobufDirectDecoder.decode(
            ProtobufCodecFixture.self, from: ProtobufValueCodec.encode(ProtobufValueEncoder.encode(fixture))
        ) == fixture)
        #expect(try ProtobufDirectDecoder.decode(
            BenchmarkDocument.self, from: ProtobufValueCodec.encode(ProtobufValueEncoder.encode(document))
        ) == document)
        #expect(try ProtobufDirectDecoder.decode(
            [String: Int].self, from: ProtobufValueCodec.encode(ProtobufValueEncoder.encode(large))
        ) == large)
        #expect(throws: DecodingError.self) {
            try ProtobufDirectDecoder.decode(BenchmarkDocument.self, from: ProtobufValueCodec.encode(ProtobufValueEncoder.encode(note)))
        }
    }

    @Test func wireEncodingMatchesFieldEncoding() throws {
        let note = Note(title: "Saved", tags: ["ios", "é"], counters: ["a": -5], unsignedCounters: ["b": UInt64.max])
        let fixture = ProtobufCodecFixture(
            data: Data([0, 1, 254]), date: Date(timeIntervalSinceReferenceDate: 12345.5), note: note, absent: nil
        )
        let nested: [String: [Int?]] = ["xs": [1, nil, 3], "empty": []]
        #expect(try ProtobufValueCodec.decode(ProtobufValueEncoder.encodeWire(note)) == ProtobufValueEncoder.encode(note))
        #expect(try ProtobufValueCodec.decode(ProtobufValueEncoder.encodeWire(fixture)) == ProtobufValueEncoder.encode(fixture))
        #expect(try ProtobufValueCodec.decode(ProtobufValueEncoder.encodeWire(nested)) == ProtobufValueEncoder.encode(nested))
        #expect(try ProtobufValueCodec.decode(ProtobufCodecFixture.self, from: ProtobufValueEncoder.encodeWire(fixture)) == fixture)
    }

    @Test func directlyEncodesNestedSwiftStructs() throws {
        let value = Note(
            title: "Direct", tags: ["swift", "local"],
            counters: ["views": Int64.max], unsignedCounters: ["likes": UInt64.max]
        )
        let fields = try ProtobufValueEncoder.encode(value)
        #expect(fields["title"] == .string("Direct"))
        #expect(fields["tags"] == .array([.string("swift"), .string("local")]))
        #expect(fields["counters"] == .object(["views": .integer(Int64.max)]))
        #expect(try ProtobufValueCodec.decode(ProtobufValueCodec.encode(fields)) == fields)
        #expect(try ProtobufValueDecoder.decode(Note.self, fields: fields) == value)
    }

    @Test func directlyDecodesNestedMetadataAndRawValues() throws {
        let value = BenchmarkDocument(
            number: 42, title: "Nested", category: "swift", payload: "data",
            metadata: BenchmarkMetadata(
                source: "device", tags: ["fast", "local"],
                details: BenchmarkDetails(region: "eu-west", score: 3.5, flags: ["active": false])
            )
        )
        let fields = try ProtobufValueEncoder.encode(value)
        #expect(try ProtobufValueDecoder.decode(BenchmarkDocument.self, fields: fields) == value)
        let raw: [String: JSONValue] = ["exact": .integer(Int64.max), "values": .array([.null, .bool(false)])]
        #expect(try ProtobufValueDecoder.decode([String: JSONValue].self, fields: raw) == raw)
    }

    @Test func bridgedAndDirectCodablePayloadsRemainReadable() throws {
        let note = Note(title: "Saved", tags: ["ios"], counters: [:], unsignedCounters: [:])
        let value = ProtobufCodecFixture(
            data: Data([0, 1, 254]), date: Date(timeIntervalSinceReferenceDate: 12345.5),
            note: note, absent: nil
        )
        let direct = try ProtobufValueCodec.encode(ProtobufValueEncoder.encode(value))
        #expect(try ProtobufValueCodec.decode(ProtobufCodecFixture.self, from: direct) == value)

        let bridgedFields = try JSONDecoder().decode(
            [String: JSONValue].self, from: JSONEncoder().encode(value)
        )
        let bridged = try ProtobufValueCodec.encode(bridgedFields)
        #expect(try ProtobufValueCodec.decode(ProtobufCodecFixture.self, from: bridged) == value)
    }
}

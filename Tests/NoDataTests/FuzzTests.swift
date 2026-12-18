import Foundation
@testable import NoData
import Testing

/// Seeded fuzzing of the hand-written parsers: valid inputs round-trip, and mutated inputs either parse or throw,
/// never crash or return out-of-bounds ranges. Set `NODATA_FUZZ_ITERATIONS` for longer runs.
struct FuzzTests {
    private static let iterations = Int(ProcessInfo.processInfo.environment["NODATA_FUZZ_ITERATIONS"] ?? "") ?? 300

    @Test func protobufWireDecoderRoundTripsAndSurvivesMutations() throws {
        var random = SplitMix(seed: 0xDA7A)
        for _ in 0 ..< Self.iterations {
            let fields = randomObject(depth: 3, using: &random)
            let encoded = try ProtobufValueCodec.encode(fields)
            #expect(try ProtobufValueCodec.decode(encoded) == fields)
            let mutated = mutate(encoded, using: &random)
            do {
                _ = try ProtobufValueCodec.decode(mutated)
            } catch let error as NoDataError {
                #expect(error == .corruptLog)
            }
        }
    }

    /// The wire encoder's bytes must parse with the generated messages to the same values.
    @Test func protobufWireEncoderMatchesGeneratedMessages() throws {
        var random = SplitMix(seed: 0xE4C0)
        func viaMessages(_ data: Data) throws -> [String: JSONValue] {
            try Nodata_Storage_Object(serializedBytes: data).fields.mapValues { try value(Nodata_Storage_Value(serializedBytes: $0)) }
        }
        func value(_ message: Nodata_Storage_Value) throws -> JSONValue {
            switch message.kind {
            case .isNull(true): .null
            case let .boolValue(item): .bool(item)
            case let .doubleValue(item): .number(item)
            case let .int64Value(item): .integer(item)
            case let .uint64Value(item): .unsignedInteger(item)
            case let .stringValue(item): .string(item)
            case let .arrayValue(data):
                try .array(Nodata_Storage_Array(serializedBytes: data).values.map { try value(Nodata_Storage_Value(serializedBytes: $0)) })
            case let .objectValue(data): try .object(viaMessages(data))
            default: throw NoDataError.corruptLog
            }
        }
        let long = String(repeating: "é", count: 300)
        let large: [String: JSONValue] = ["long": .string(long), "nested": .object(["array": .array(Array(repeating: .string(long), count: 3))])]
        #expect(try viaMessages(ProtobufValueCodec.encode(large)) == large)
        for _ in 0 ..< Self.iterations {
            let fields = randomObject(depth: 3, using: &random)
            let wire = try ProtobufValueCodec.encode(fields)
            #expect(try viaMessages(wire) == fields)
            #expect(try ProtobufValueCodec.decode(wire) == fields)
            #expect(try ProtobufValueCodec.decode(ProtobufValueCodec.encodeWithMessages(fields)) == fields)
        }
    }

    @Test func protobufRecordSpansStayInBoundsAndMatchRecords() throws {
        var random = SplitMix(seed: 0xBA7C)
        for _ in 0 ..< Self.iterations {
            var batch = Nodata_Storage_Batch()
            batch.records = (0 ..< Int.random(in: 1 ... 6, using: &random)).map { index in
                var record = Nodata_Storage_Record()
                record.id = "id\(index)-\(random.next() % 1000)"
                record.revision = random.next() % 10000 + 1
                record.payload = Data((0 ..< Int.random(in: 0 ... 40, using: &random)).map { _ in UInt8.random(in: 0 ... 255, using: &random) })
                return record
            }
            let data = try batch.serializedData()
            let spans = try #require(data.withUnsafeBytes { ProtobufRecordSpans.of($0) })
            #expect(spans.count == batch.records.count)
            for (span, record) in zip(spans, batch.records) {
                #expect(try Nodata_Storage_Record(serializedBytes: data[span]) == record)
            }
            let mutated = mutate(data, using: &random)
            if let ranges = mutated.withUnsafeBytes({ ProtobufRecordSpans.of($0) }) {
                #expect(ranges.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= mutated.count })
            }
        }
    }

    @Test func jsonElementSpansMatchElementsAndStayInBounds() throws {
        var random = SplitMix(seed: 0x150A)
        for _ in 0 ..< Self.iterations {
            let elements = (0 ..< Int.random(in: 1 ... 5, using: &random)).map { _ in
                JSONValue.object(randomObject(depth: 2, using: &random))
            }
            let data = try JSONEncoder().encode(elements)
            let spans = try #require(data.withUnsafeBytes { JSONElementSpans.of($0) })
            #expect(spans.count == elements.count)
            // Compare with a whole-array decode: JSONValue stores small integers as `.number` after a round trip.
            let whole = try JSONDecoder().decode([JSONValue].self, from: data)
            for (span, element) in zip(spans, whole) {
                #expect(try JSONDecoder().decode(JSONValue.self, from: data[span]) == element)
            }
            let mutated = mutate(data, using: &random)
            if let ranges = mutated.withUnsafeBytes({ JSONElementSpans.of($0) }) {
                #expect(ranges.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= mutated.count })
            }
        }
    }

    @Test func assembledJSONBatchesMatchEncoderOutput() throws {
        var random = SplitMix(seed: 0x501D)
        for _ in 0 ..< Self.iterations / 10 {
            let entries = (0 ..< Int.random(in: 1 ... 5, using: &random)).map { _ in
                (id: randomString(using: &random) + "/é", value: Note(
                    title: randomString(using: &random), tags: [randomString(using: &random)],
                    counters: ["n": Int64(bitPattern: random.next())], unsignedCounters: ["u": random.next()]
                ))
            }
            let expected = try JSONEncoder().encode(entries.enumerated().map { index, entry in
                StoredChange(revision: 41 + UInt64(index), collection: "Some.Type", id: entry.id, fields: entry.value)
            })
            let parts = try entries.map { try (id: JSONEncoder().encode($0.id), fields: JSONEncoder().encode($0.value)) }
            // JSONEncoder's key order is not stable, so compare parsed values rather than bytes.
            let assembled = try DocumentStore<Note>.storedChanges(parts, firstRevision: 41, collection: "Some.Type")
            let parsed = try JSONSerialization.jsonObject(with: assembled) as? NSArray
            #expect(try parsed == (JSONSerialization.jsonObject(with: expected) as? NSArray))
        }
    }

    @Test func compressedPayloadsRoundTripAndRejectDamage() throws {
        var random = SplitMix(seed: 0xC0DE)
        for _ in 0 ..< Self.iterations {
            let encoded = try ProtobufValueCodec.encode(randomObject(depth: 3, using: &random))
            for mode in [NoDataCompression.lzfse, .zlib] {
                let packed = PayloadCompression.compress(encoded, using: mode)
                #expect(try PayloadCompression.decompress(packed) == encoded)
                if packed != encoded {
                    _ = try? PayloadCompression.decompress(mutate(packed, using: &random))
                }
            }
        }
    }

    /// The direct JSON decoder may refuse input, but must never return a value `JSONDecoder` would not.
    @Test func directJSONDecoderAgreesWithJSONDecoder() throws {
        var random = SplitMix(seed: 0x150D)
        let fixture = ProtobufCodecFixture(
            data: Data([0, 1, 254]), date: Date(timeIntervalSinceReferenceDate: 12345.5),
            note: Note(title: "a\"\\\u{1F600}", tags: ["\n"], counters: ["x": Int64.min], unsignedCounters: ["y": UInt64.max]),
            absent: nil
        )
        let fixtureData = try JSONEncoder().encode(fixture)
        #expect(try JSONDirectDecoder.decode(ProtobufCodecFixture.self, from: fixtureData) == fixture)
        let escaped = Data(#"{"title":"\u00e9\ud83d\ude00\/","tags":[],"counters":{},"unsignedCounters":{}}"#.utf8)
        #expect(try JSONDirectDecoder.decode(Note.self, from: escaped).title == "é😀/")

        for _ in 0 ..< Self.iterations {
            let note = Note(
                title: randomString(using: &random), tags: (0 ..< 3).map { _ in randomString(using: &random) },
                counters: [randomString(using: &random): Int64(bitPattern: random.next())],
                unsignedCounters: [randomString(using: &random): random.next()]
            )
            let ticket = Ticket(
                title: randomString(using: &random), priority: Int(Int32(truncatingIfNeeded: random.next())),
                due: Date(timeIntervalSinceReferenceDate: Double(Int32(truncatingIfNeeded: random.next())) / 3),
                email: randomString(using: &random), project: randomString(using: &random)
            )
            for data in try [JSONEncoder().encode(note), mutate(JSONEncoder().encode(note), using: &random)] {
                let expected = try? JSONDecoder().decode(Note.self, from: data)
                if let direct = try? JSONDirectDecoder.decode(Note.self, from: data) {
                    #expect(direct == expected, "\(String(decoding: data, as: UTF8.self))")
                }
            }
            for data in try [JSONEncoder().encode(ticket), mutate(JSONEncoder().encode(ticket), using: &random)] {
                let expected = try? JSONDecoder().decode(Ticket.self, from: data)
                if let direct = try? JSONDirectDecoder.decode(Ticket.self, from: data) {
                    #expect(direct == expected, "\(String(decoding: data, as: UTF8.self))")
                }
            }
            let encodedTicket = try JSONEncoder().encode(ticket)
            #expect(try JSONDirectDecoder.decode(Ticket.self, from: encodedTicket) == ticket)
        }
    }

    /// The replay fast path may refuse a line, but any headers it returns must match `JSONDecoder`'s.
    @Test func replayHeadersAgreeWithJSONDecoder() throws {
        var random = SplitMix(seed: 0x4EAD)
        for _ in 0 ..< Self.iterations {
            let changes = (0 ..< Int.random(in: 1 ... 4, using: &random)).map { index in
                Change(
                    revision: UInt64(index) + random.next() % 1000, collection: randomString(using: &random),
                    id: randomString(using: &random),
                    fields: random.next() % 4 == 0 ? nil : randomObject(depth: 2, using: &random)
                )
            }
            let line = try changes.count == 1 && random.next() % 2 == 0
                ? JSONEncoder().encode(changes[0]) : JSONEncoder().encode(changes)
            for data in [line, mutate(line, using: &random)] {
                guard let fast = JSONLineHeaders.parse(data) else { continue }
                let slow = (try? JSONDecoder().decode([ChangeHeader].self, from: data))
                    ?? (try? JSONDecoder().decode(ChangeHeader.self, from: data)).map { [$0] }
                let expected = try #require(slow, "\(String(decoding: data, as: UTF8.self))")
                #expect(fast.map(\.change.id) == expected.map(\.id))
                #expect(fast.map(\.change.revision) == expected.map(\.revision))
                #expect(fast.map(\.change.collection) == expected.map(\.collection))
                #expect(fast.map(\.change.isDelete) == expected.map(\.isDelete))
                #expect(fast.allSatisfy { !$0.isSealed })
            }
            #expect(JSONLineHeaders.parse(line)?.count == changes.count)
        }
    }

    @Test func indexKeysRoundTripThroughSnapshotEncoding() throws {
        var random = SplitMix(seed: 0x1DE)
        for _ in 0 ..< Self.iterations {
            let key = randomKey(depth: 2, using: &random)
            #expect(try IndexKey(encoded: key.encoded()) == key)
            let mutated = try mutate(key.encoded(), using: &random)
            _ = try? IndexKey(encoded: mutated)
        }
    }

    private func randomKey(depth: Int, using random: inout SplitMix) -> IndexKey {
        switch Int.random(in: 0 ... (depth > 0 ? 8 : 7), using: &random) {
        case 0: IndexKey(randomString(using: &random))
        case 1: IndexKey(Int(bitPattern: UInt(random.next())))
        case 2: IndexKey(Int64(bitPattern: random.next()))
        case 3: IndexKey(random.next())
        case 4: IndexKey(random.next() % 2 == 0)
        case 5: IndexKey(Double(Int64(bitPattern: random.next() >> 11)) / 7)
        case 6: IndexKey(UUID())
        case 7: IndexKey(Date(timeIntervalSinceReferenceDate: Double(random.next() % 1_000_000)))
        default: IndexKey(NoDataCompoundKey(parts: (0 ..< 3).map { _ in randomKey(depth: depth - 1, using: &random) }))
        }
    }

    private func randomObject(depth: Int, using random: inout SplitMix) -> [String: JSONValue] {
        var fields: [String: JSONValue] = [:]
        for _ in 0 ..< Int.random(in: 0 ... 4, using: &random) {
            fields[randomString(using: &random)] = randomValue(depth: depth, using: &random)
        }
        return fields
    }

    private func randomValue(depth: Int, using random: inout SplitMix) -> JSONValue {
        switch Int.random(in: 0 ... (depth > 0 ? 7 : 5), using: &random) {
        case 0: .null
        case 1: .bool(random.next() % 2 == 0)
        case 2: .integer(Int64(bitPattern: random.next()))
        case 3: .unsignedInteger(random.next() | (1 << 63))
        case 4: .number(Double(Int32(truncatingIfNeeded: random.next())) + 0.5)
        case 5: .string(randomString(using: &random))
        case 6: .array((0 ..< Int.random(in: 0 ... 3, using: &random)).map { _ in randomValue(depth: depth - 1, using: &random) })
        default: .object(randomObject(depth: depth - 1, using: &random))
        }
    }

    private func randomString(using random: inout SplitMix) -> String {
        let alphabet = Array("abcXYZ019 \"\\{}[]:,\né😀\u{0}")
        return String((0 ..< Int.random(in: 0 ... 8, using: &random)).map { _ in alphabet.randomElement(using: &random)! })
    }

    private func mutate(_ data: Data, using random: inout SplitMix) -> Data {
        var bytes = [UInt8](data)
        for _ in 0 ..< Int.random(in: 1 ... 4, using: &random) {
            guard !bytes.isEmpty else { break }
            let index = Int.random(in: 0 ..< bytes.count, using: &random)
            switch random.next() % 4 {
            case 0: bytes[index] ^= UInt8(1 << (random.next() % 8))
            case 1: bytes.removeSubrange(index...)
            case 2: bytes.insert(UInt8.random(in: 0 ... 255, using: &random), at: index)
            default: bytes[index] = UInt8.random(in: 0 ... 255, using: &random)
            }
        }
        return Data(bytes)
    }
}

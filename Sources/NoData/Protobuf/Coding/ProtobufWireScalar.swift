import Foundation

/// One `Value` message read in place: scalars are decoded, while strings, arrays, and objects stay byte ranges
/// until a `Decodable` asks for them. Like `ProtobufWireDecoder`, the last oneof field wins.
enum ProtobufWireScalar {
    case null
    case bool(Bool)
    case integer(Int64)
    case unsignedInteger(UInt64)
    case number(Double)
    case string(Range<Int>)
    case array(Range<Int>)
    case object(Range<Int>)

    init(_ buffer: UnsafeRawBufferPointer, value range: Range<Int>) throws {
        var reader = ProtobufWireDecoder.Reader(buffer, range: range)
        var result: ProtobufWireScalar?
        while reader.index < reader.end {
            let (field, wireType) = try reader.tag()
            switch (field, wireType) {
            case (1, 0): result = try reader.varint() != 0 ? .null : nil
            case (2, 0): result = try .bool(reader.varint() != 0)
            case (3, 0):
                let raw = try reader.varint()
                result = .integer(Int64(bitPattern: raw >> 1) ^ -Int64(bitPattern: raw & 1))
            case (4, 0): result = try .unsignedInteger(reader.varint())
            case (5, 1): result = try .number(Double(bitPattern: reader.fixed64()))
            case (6, 2): result = try .string(reader.lengthDelimited())
            case (7, 2): result = try .array(reader.lengthDelimited())
            case (8, 2): result = try .object(reader.lengthDelimited())
            default: try reader.skip(wireType)
            }
        }
        guard let result else { throw NoDataError.corruptLog }
        self = result
    }

    static func string(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) throws -> String {
        let bytes = UnsafeRawBufferPointer(rebasing: buffer[range])
        var string = String(decoding: bytes, as: UTF8.self)
        // ASCII is always valid; otherwise decoding replaced any invalid bytes, so a lossless copy proves validity.
        if bytes.allSatisfy({ $0 < 0x80 }) {
            return string
        }
        let lossless = string.withUTF8 { utf8 in
            utf8.count == bytes.count && memcmp(utf8.baseAddress!, bytes.baseAddress!, bytes.count) == 0
        }
        guard lossless else { throw NoDataError.corruptLog }
        return string
    }

    /// `Object` map entries as key and value byte ranges, in wire order.
    static func entries(_ buffer: UnsafeRawBufferPointer, object range: Range<Int>) throws -> [(key: Range<Int>, value: Range<Int>)] {
        var reader = ProtobufWireDecoder.Reader(buffer, range: range)
        var entries: [(key: Range<Int>, value: Range<Int>)] = []
        while reader.index < reader.end {
            let (field, wireType) = try reader.tag()
            guard field == 1, wireType == 2 else {
                try reader.skip(wireType)
                continue
            }
            var entry = try ProtobufWireDecoder.Reader(buffer, range: reader.lengthDelimited())
            var key = range.lowerBound ..< range.lowerBound
            var value = range.lowerBound ..< range.lowerBound
            while entry.index < entry.end {
                let (entryField, entryType) = try entry.tag()
                switch (entryField, entryType) {
                case (1, 2): key = try entry.lengthDelimited()
                case (2, 2): value = try entry.lengthDelimited()
                default: try entry.skip(entryType)
                }
            }
            entries.append((key: key, value: value))
        }
        return entries
    }

    /// `Array` items as `Value` byte ranges.
    static func items(_ buffer: UnsafeRawBufferPointer, array range: Range<Int>) throws -> [Range<Int>] {
        var reader = ProtobufWireDecoder.Reader(buffer, range: range)
        var items: [Range<Int>] = []
        while reader.index < reader.end {
            let (field, wireType) = try reader.tag()
            guard field == 1, wireType == 2 else {
                try reader.skip(wireType)
                continue
            }
            try items.append(reader.lengthDelimited())
        }
        return items
    }

    func integer<Integer: FixedWidthInteger>(_: Integer.Type) -> Integer? {
        switch self {
        case let .integer(item): Integer(exactly: item)
        case let .unsignedInteger(item): Integer(exactly: item)
        case let .number(item): Integer(exactly: item)
        default: nil
        }
    }

    var double: Double? {
        switch self {
        case let .number(item): item
        case let .integer(item): Double(item)
        case let .unsignedInteger(item): Double(item)
        default: nil
        }
    }
}

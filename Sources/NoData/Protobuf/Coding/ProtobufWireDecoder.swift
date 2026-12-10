import Foundation

/// Decodes the `Object`/`Value`/`Array` schemas straight from wire bytes into `JSONValue`, skipping the
/// intermediate generated messages and their per-field `Data` copies. Matches SwiftProtobuf semantics:
/// unknown fields are skipped, a repeated map key or oneof field keeps the last value, and strings must be UTF-8.
enum ProtobufWireDecoder {
    static func object(_ data: Data) throws -> [String: JSONValue] {
        try data.withUnsafeBytes { buffer in
            var reader = Reader(buffer, range: 0 ..< buffer.count)
            return try reader.object()
        }
    }

    private struct Reader {
        let buffer: UnsafeRawBufferPointer
        var index: Int
        let end: Int

        init(_ buffer: UnsafeRawBufferPointer, range: Range<Int>) {
            self.buffer = buffer
            index = range.lowerBound
            end = range.upperBound
        }

        mutating func object() throws -> [String: JSONValue] {
            var fields: [String: JSONValue] = [:]
            while index < end {
                let (field, wireType) = try tag()
                guard field == 1, wireType == 2 else {
                    try skip(wireType)
                    continue
                }
                var entry = try Reader(buffer, range: lengthDelimited())
                var key = ""
                var valueRange = 0 ..< 0
                while entry.index < entry.end {
                    let (entryField, entryType) = try entry.tag()
                    switch (entryField, entryType) {
                    case (1, 2): key = try entry.string()
                    case (2, 2): valueRange = try entry.lengthDelimited()
                    default: try entry.skip(entryType)
                    }
                }
                var value = Reader(buffer, range: valueRange)
                fields[key] = try value.value()
            }
            return fields
        }

        mutating func value() throws -> JSONValue {
            var result: JSONValue?
            while index < end {
                let (field, wireType) = try tag()
                switch (field, wireType) {
                case (1, 0): result = try varint() != 0 ? .null : nil
                case (2, 0): result = try .bool(varint() != 0)
                case (3, 0):
                    let raw = try varint()
                    result = .integer(Int64(bitPattern: raw >> 1) ^ -Int64(bitPattern: raw & 1))
                case (4, 0): result = try .unsignedInteger(varint())
                case (5, 1): result = try .number(Double(bitPattern: fixed64()))
                case (6, 2): result = try .string(string())
                case (7, 2):
                    var array = try Reader(buffer, range: lengthDelimited())
                    result = try .array(array.array())
                case (8, 2):
                    var object = try Reader(buffer, range: lengthDelimited())
                    result = try .object(object.object())
                default: try skip(wireType)
                }
            }
            guard let result else { throw NoDataError.corruptLog }
            return result
        }

        mutating func array() throws -> [JSONValue] {
            var items: [JSONValue] = []
            while index < end {
                let (field, wireType) = try tag()
                guard field == 1, wireType == 2 else {
                    try skip(wireType)
                    continue
                }
                var item = try Reader(buffer, range: lengthDelimited())
                try items.append(item.value())
            }
            return items
        }

        mutating func tag() throws -> (field: UInt64, wireType: UInt64) {
            let raw = try varint()
            guard raw >> 3 != 0 else { throw NoDataError.corruptLog }
            return (raw >> 3, raw & 7)
        }

        mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < end, shift < 64 {
                let byte = buffer[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 {
                    return result
                }
                shift += 7
            }
            throw NoDataError.corruptLog
        }

        mutating func fixed64() throws -> UInt64 {
            guard end - index >= 8 else { throw NoDataError.corruptLog }
            let value = buffer.loadUnaligned(fromByteOffset: index, as: UInt64.self)
            index += 8
            return UInt64(littleEndian: value)
        }

        mutating func lengthDelimited() throws -> Range<Int> {
            let length = try varint()
            guard length <= UInt64(end - index) else { throw NoDataError.corruptLog }
            let range = index ..< index + Int(length)
            index = range.upperBound
            return range
        }

        mutating func string() throws -> String {
            let range = try lengthDelimited()
            let bytes = UnsafeRawBufferPointer(rebasing: buffer[range])
            let string = String(decoding: bytes, as: UTF8.self)
            // Decoding replaces invalid UTF-8, so a lossless round trip proves the bytes were valid.
            guard string.utf8.elementsEqual(bytes) else { throw NoDataError.corruptLog }
            return string
        }

        mutating func skip(_ wireType: UInt64) throws {
            switch wireType {
            case 0: _ = try varint()
            case 1:
                guard end - index >= 8 else { throw NoDataError.corruptLog }
                index += 8
            case 2: _ = try lengthDelimited()
            case 5:
                guard end - index >= 4 else { throw NoDataError.corruptLog }
                index += 4
            default: throw NoDataError.corruptLog
            }
        }
    }
}

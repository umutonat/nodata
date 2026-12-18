import Foundation

/// Writes `Object`/`Value`/`Array` wire bytes straight from `JSONValue`, the inverse of `ProtobufWireDecoder`,
/// without building generated messages or a `Data` per field. Output decodes identically with the generated
/// messages; map entries follow dictionary order, as SwiftProtobuf's do.
enum ProtobufWireEncoder {
    static func object(_ fields: [String: JSONValue]) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(256)
        writeObject(fields, into: &bytes)
        return Data(bytes)
    }

    /// Encodes a value straight from the encoder's box tree.
    static func object(_ box: ProtobufValueBox) throws -> Data {
        guard let object = box.object else { throw NoDataError.invalidDocument }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(256)
        try writeEntries(object, into: &bytes)
        return Data(bytes)
    }

    private static func writeEntries(_ fields: [String: ProtobufValueBox.Entry], into bytes: inout [UInt8]) throws {
        for (key, entry) in fields {
            bytes.append(0x0A)
            try nested(&bytes) { item in
                item.append(0x0A)
                appendVarint(UInt64(key.utf8.count), to: &item)
                item.append(contentsOf: key.utf8)
                item.append(0x12)
                try nested(&item) { try writeEntry(entry, into: &$0) }
            }
        }
    }

    private static func writeEntry(_ entry: ProtobufValueBox.Entry, into bytes: inout [UInt8]) throws {
        switch entry {
        case let .value(value):
            writeValue(value, into: &bytes)
        case let .box(box):
            if let scalar = box.scalar {
                writeValue(scalar, into: &bytes)
            } else if let object = box.object {
                bytes.append(0x42)
                try nested(&bytes) { try writeEntries(object, into: &$0) }
            } else if let array = box.array {
                bytes.append(0x3A)
                try nested(&bytes) { list in
                    for item in array {
                        list.append(0x0A)
                        try nested(&list) { try writeEntry(item, into: &$0) }
                    }
                }
            } else {
                throw NoDataError.invalidDocument
            }
        }
    }

    private static func writeObject(_ fields: [String: JSONValue], into bytes: inout [UInt8]) {
        for (key, value) in fields {
            bytes.append(0x0A)
            nested(&bytes) { entry in
                entry.append(0x0A)
                appendVarint(UInt64(key.utf8.count), to: &entry)
                entry.append(contentsOf: key.utf8)
                entry.append(0x12)
                nested(&entry) { writeValue(value, into: &$0) }
            }
        }
    }

    private static func writeValue(_ value: JSONValue, into bytes: inout [UInt8]) {
        switch value {
        case .null:
            bytes.append(contentsOf: [0x08, 0x01])
        case let .bool(item):
            bytes.append(contentsOf: [0x10, item ? 1 : 0])
        case let .integer(item):
            bytes.append(0x18)
            appendVarint(UInt64(bitPattern: (item << 1) ^ (item >> 63)), to: &bytes)
        case let .unsignedInteger(item):
            bytes.append(0x20)
            appendVarint(item, to: &bytes)
        case let .number(item):
            bytes.append(0x29)
            withUnsafeBytes(of: item.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
        case let .string(item):
            bytes.append(0x32)
            appendVarint(UInt64(item.utf8.count), to: &bytes)
            bytes.append(contentsOf: item.utf8)
        case let .array(items):
            bytes.append(0x3A)
            nested(&bytes) { array in
                for item in items {
                    array.append(0x0A)
                    nested(&array) { writeValue(item, into: &$0) }
                }
            }
        case let .object(fields):
            bytes.append(0x42)
            nested(&bytes) { writeObject(fields, into: &$0) }
        }
    }

    /// Writes a length-delimited body in place: reserves one length byte, which fits bodies under 128 bytes,
    /// and shifts the body only when the length needs more.
    private static func nested(_ bytes: inout [UInt8], _ body: (inout [UInt8]) throws -> Void) rethrows {
        let lengthAt = bytes.count
        bytes.append(0)
        try body(&bytes)
        let length = bytes.count - lengthAt - 1
        if length < 0x80 {
            bytes[lengthAt] = UInt8(length)
            return
        }
        var prefix: [UInt8] = []
        appendVarint(UInt64(length), to: &prefix)
        bytes.replaceSubrange(lengthAt ..< lengthAt + 1, with: prefix)
    }

    private static func appendVarint(_ value: UInt64, to bytes: inout [UInt8]) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }
}

import Foundation

/// An index key. Common types are stored directly, which hashes and compares much faster than `AnyHashable`.
/// Integers of any width are normalized, so `5`, `Int64(5)`, and `UInt8(5)` are the same key, as with `AnyHashable`.
struct IndexKey: Hashable, @unchecked Sendable {
    /// Only standard-library payloads, so the layout is known at compile time; Foundation types here would make
    /// every copy and hash go through runtime value witnesses.
    enum Storage: Hashable {
        case string(String)
        /// Any integer representable as `Int64`.
        case integer(Int64)
        /// Integers above `Int64.max`.
        case unsigned(UInt64)
        case bool(Bool)
        case double(Double)
        /// UUID bytes as two big-endian halves, so numeric order matches `uuidString` order.
        case uuid(UInt64, UInt64)
        /// `timeIntervalSinceReferenceDate`.
        case date(Double)
        case compound([IndexKey])
        case other(AnyHashable)
    }

    let storage: Storage

    init(_ value: some Hashable & Sendable) {
        self.init(base: value) { AnyHashable(value) }
    }

    init(erased value: AnyHashable) {
        self.init(base: value.base) { value }
    }

    init(storage: Storage) {
        self.storage = storage
    }

    private init(base: Any, erased: () -> AnyHashable) {
        storage = switch base {
        case let value as String: .string(value)
        case let value as Int: .integer(Int64(value))
        case let value as Bool: .bool(value)
        case let value as Double: .double(value)
        case let value as UUID: Self.uuid(value)
        case let value as Date: .date(value.timeIntervalSinceReferenceDate)
        case let value as NoDataCompoundKey: .compound(value.parts)
        case let value as IndexKey: value.storage
        case let value as any BinaryInteger:
            if let signed = Int64(exactly: value) {
                .integer(signed)
            } else if let unsigned = UInt64(exactly: value) {
                .unsigned(unsigned)
            } else {
                .other(erased())
            }
        default: .other(erased())
        }
    }

    private static func uuid(_ value: UUID) -> Storage {
        withUnsafeBytes(of: value.uuid) { bytes in
            .uuid(
                UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
                UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            )
        }
    }

    var string: String? {
        if case let .string(value) = storage {
            return value
        }
        return nil
    }

    /// Type-tagged bytes; throws for key types that cannot round-trip exactly.
    func encoded() throws -> Data {
        var bytes: [UInt8] = []
        try encode(into: &bytes)
        return Data(bytes)
    }

    func encode(into bytes: inout [UInt8]) throws {
        func tagged(_ tag: UInt8, _ bits: UInt64) {
            bytes.append(tag)
            withUnsafeBytes(of: bits.littleEndian) { bytes.append(contentsOf: $0) }
        }
        switch storage {
        case let .string(value):
            bytes.append(0)
            bytes.append(contentsOf: value.utf8)
        case let .integer(value): tagged(2, UInt64(bitPattern: value))
        case let .unsigned(value): tagged(3, value)
        case let .bool(value): bytes.append(contentsOf: [4, value ? 1 : 0])
        case let .double(value): tagged(5, value.bitPattern)
        case let .uuid(high, low):
            bytes.append(6)
            withUnsafeBytes(of: high.bigEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: low.bigEndian) { bytes.append(contentsOf: $0) }
        case let .date(value): tagged(7, value.bitPattern)
        case let .compound(parts):
            bytes.append(8)
            for part in parts {
                let lengthAt = bytes.count
                bytes.append(contentsOf: [0, 0, 0, 0])
                try part.encode(into: &bytes)
                let length = UInt32(bytes.count - lengthAt - 4).littleEndian
                withUnsafeBytes(of: length) { bytes.replaceSubrange(lengthAt ..< lengthAt + 4, with: $0) }
            }
        case .other: throw NoDataError.invalidIndex
        }
    }

    init(encoded data: Data) throws {
        self = try data.withUnsafeBytes { try IndexKey(encoded: $0) }
    }

    /// Decodes in place; the bytes need only live for the call.
    init(encoded raw: UnsafeRawBufferPointer) throws {
        guard let tag = raw.first else { throw NoDataError.invalidIndex }
        let body = UnsafeRawBufferPointer(rebasing: raw[1...])
        func bits() throws -> UInt64 {
            guard body.count == 8 else { throw NoDataError.invalidIndex }
            return UInt64(littleEndian: body.loadUnaligned(as: UInt64.self))
        }
        switch tag {
        case 0:
            guard let text = try? ProtobufWireScalar.string(body, 0 ..< body.count) else { throw NoDataError.invalidIndex }
            storage = .string(text)
        case 1, 2: storage = try .integer(Int64(bitPattern: bits()))
        case 3:
            let value = try bits()
            storage = Int64(exactly: value).map { .integer($0) } ?? .unsigned(value)
        case 4:
            guard body.count == 1 else { throw NoDataError.invalidIndex }
            storage = .bool(body[0] == 1)
        case 5: storage = try .double(Double(bitPattern: bits()))
        case 6:
            guard body.count == 16 else { throw NoDataError.invalidIndex }
            storage = .uuid(
                UInt64(bigEndian: body.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
                UInt64(bigEndian: body.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            )
        case 7: storage = try .date(Double(bitPattern: bits()))
        case 8:
            var parts: [IndexKey] = []
            var cursor = 0
            while cursor < body.count {
                guard body.count - cursor >= 4 else { throw NoDataError.invalidIndex }
                let count = Int(UInt32(littleEndian: body.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)))
                guard body.count - cursor - 4 >= count else { throw NoDataError.invalidIndex }
                try parts.append(IndexKey(encoded: UnsafeRawBufferPointer(rebasing: body[(cursor + 4) ..< (cursor + 4 + count)])))
                cursor += 4 + count
            }
            storage = .compound(parts)
        default: throw NoDataError.invalidIndex
        }
    }
}

extension IndexKey: Comparable {
    /// Orders by type first, so a range of one key type never matches keys of another type.
    static func < (lhs: IndexKey, rhs: IndexKey) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case let (.string(left), .string(right)): left < right
        case let (.integer(left), .integer(right)): left < right
        case let (.unsigned(left), .unsigned(right)): left < right
        case (.integer, .unsigned): true
        case (.unsigned, .integer): false
        case let (.bool(left), .bool(right)): !left && right
        case let (.double(left), .double(right)): left < right
        case let (.uuid(leftHigh, leftLow), .uuid(rightHigh, rightLow)): (leftHigh, leftLow) < (rightHigh, rightLow)
        case let (.date(left), .date(right)): left < right
        case let (.compound(left), .compound(right)): left.lexicographicallyPrecedes(right)
        case let (.other(left), .other(right)):
            String(describing: left.base) < String(describing: right.base)
        default: lhs.rank < rhs.rank
        }
    }

    /// Integers of every width share a rank, so ranges compare them numerically.
    var rank: Int {
        switch storage {
        case .string: 0
        case .integer, .unsigned: 1
        case .bool: 4
        case .double: 5
        case .uuid: 6
        case .date: 7
        case .compound: 8
        case .other: 255
        }
    }
}

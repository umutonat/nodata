import Foundation

struct IndexKey: Hashable, @unchecked Sendable {
    let value: AnyHashable

    init(_ value: some Hashable & Sendable) {
        self.value = AnyHashable(value)
    }

    init(erased value: AnyHashable) {
        self.value = value
    }

    /// Type-tagged bytes; throws for key types that cannot round-trip exactly.
    func encoded() throws -> Data {
        func tagged(_ tag: UInt8, _ bits: UInt64) -> Data {
            withUnsafeBytes(of: bits.littleEndian) { Data([tag]) + Data($0) }
        }
        switch value.base {
        case let value as String: return Data([0]) + Data(value.utf8)
        case let value as Int: return tagged(1, UInt64(bitPattern: Int64(value)))
        case let value as Int64: return tagged(2, UInt64(bitPattern: value))
        case let value as UInt64: return tagged(3, value)
        case let value as Bool: return Data([4, value ? 1 : 0])
        case let value as Double: return tagged(5, value.bitPattern)
        case let value as UUID: return withUnsafeBytes(of: value.uuid) { Data([6]) + Data($0) }
        case let value as Date: return tagged(7, value.timeIntervalSinceReferenceDate.bitPattern)
        case let value as NoDataCompoundKey:
            var data = Data([8])
            for part in value.parts {
                let encoded = try part.encoded()
                withUnsafeBytes(of: UInt32(encoded.count).littleEndian) { data.append(contentsOf: $0) }
                data.append(encoded)
            }
            return data
        default: throw NoDataError.invalidIndex
        }
    }

    init(encoded data: Data) throws {
        guard let tag = data.first else { throw NoDataError.invalidIndex }
        let body = data.dropFirst()
        func bits() throws -> UInt64 {
            guard body.count == 8 else { throw NoDataError.invalidIndex }
            return UInt64(littleEndian: body.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        }
        switch tag {
        case 0:
            guard let text = String(data: body, encoding: .utf8) else { throw NoDataError.invalidIndex }
            self.init(text)
        case 1: try self.init(Int(Int64(bitPattern: bits())))
        case 2: try self.init(Int64(bitPattern: bits()))
        case 3: try self.init(bits())
        case 4:
            guard body.count == 1 else { throw NoDataError.invalidIndex }
            self.init(body.first == 1)
        case 5: try self.init(Double(bitPattern: bits()))
        case 6:
            guard body.count == 16 else { throw NoDataError.invalidIndex }
            self.init(body.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) })
        case 7: try self.init(Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits())))
        case 8:
            var parts: [IndexKey] = []
            var rest = Data(body)
            while !rest.isEmpty {
                guard rest.count >= 4 else { throw NoDataError.invalidIndex }
                let count = Int(UInt32(littleEndian: rest.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
                guard rest.count - 4 >= count else { throw NoDataError.invalidIndex }
                try parts.append(IndexKey(encoded: Data(rest.dropFirst(4).prefix(count))))
                rest = Data(rest.dropFirst(4 + count))
            }
            self.init(NoDataCompoundKey(parts: parts))
        default: throw NoDataError.invalidIndex
        }
    }
}

extension IndexKey: Comparable {
    /// Orders by type first, so a range of one key type never matches keys of another type.
    static func < (lhs: IndexKey, rhs: IndexKey) -> Bool {
        let (left, right) = (lhs.value.base, rhs.value.base)
        let (leftRank, rightRank) = (lhs.rank, rhs.rank)
        guard leftRank == rightRank else { return leftRank < rightRank }
        switch (left, right) {
        case let (left as String, right as String): return left < right
        case let (left as Int, right as Int): return left < right
        case let (left as Int64, right as Int64): return left < right
        case let (left as UInt64, right as UInt64): return left < right
        case let (left as Bool, right as Bool): return !left && right
        case let (left as Double, right as Double): return left < right
        case let (left as UUID, right as UUID): return left.uuidString < right.uuidString
        case let (left as Date, right as Date): return left < right
        case let (left as NoDataCompoundKey, right as NoDataCompoundKey):
            return left.parts.lexicographicallyPrecedes(right.parts)
        default: return String(describing: left) < String(describing: right)
        }
    }

    var rank: Int {
        switch value.base {
        case is String: 0
        case is Int: 1
        case is Int64: 2
        case is UInt64: 3
        case is Bool: 4
        case is Double: 5
        case is UUID: 6
        case is Date: 7
        case is NoDataCompoundKey: 8
        default: 255
        }
    }
}

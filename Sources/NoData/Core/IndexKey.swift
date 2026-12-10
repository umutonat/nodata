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
        default: throw NoDataError.invalidIndex
        }
    }
}

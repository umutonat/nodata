import Foundation

struct ProtobufUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let box: ProtobufValueBox
    let codingPath: [CodingKey]
    var count: Int {
        box.array?.count ?? 0
    }

    private func append(_ value: JSONValue) {
        box.array?.append(.value(value))
    }

    mutating func encodeNil() throws { append(.null) }
    mutating func encode(_ value: Bool) throws { append(.bool(value)) }
    mutating func encode(_ value: String) throws { append(.string(value)) }
    mutating func encode(_ value: Double) throws { append(.number(value)) }
    mutating func encode(_ value: Float) throws { append(.number(Double(value))) }
    mutating func encode(_ value: Int) throws { append(.integer(Int64(value))) }
    mutating func encode(_ value: Int8) throws { append(.integer(Int64(value))) }
    mutating func encode(_ value: Int16) throws { append(.integer(Int64(value))) }
    mutating func encode(_ value: Int32) throws { append(.integer(Int64(value))) }
    mutating func encode(_ value: Int64) throws { append(.integer(value)) }
    mutating func encode(_ value: UInt) throws { append(.unsignedInteger(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { append(.unsignedInteger(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { append(.unsignedInteger(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { append(.unsignedInteger(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { append(.unsignedInteger(value)) }

    mutating func encode(_ value: some Encodable) throws {
        let child = ProtobufValueBox()
        try value.encode(to: ProtobufValueEncoder(box: child, codingPath: codingPath))
        box.array?.append(.box(child))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        let child = ProtobufValueBox()
        box.array?.append(.box(child))
        return ProtobufValueEncoder(box: child, codingPath: codingPath).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let child = ProtobufValueBox()
        box.array?.append(.box(child))
        return ProtobufValueEncoder(box: child, codingPath: codingPath).unkeyedContainer()
    }

    mutating func superEncoder() -> Encoder {
        let child = ProtobufValueBox()
        box.array?.append(.box(child))
        return ProtobufValueEncoder(box: child, codingPath: codingPath)
    }
}

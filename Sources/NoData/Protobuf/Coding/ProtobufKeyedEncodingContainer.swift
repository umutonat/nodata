import Foundation

/// The scalar overloads are protocol requirements that synthesized `Encodable` calls directly, so leaves are stored
/// without allocating a nested encoder.
struct ProtobufKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let box: ProtobufValueBox
    let codingPath: [CodingKey]

    private func set(_ value: JSONValue, _ key: Key) {
        box.object?[key.stringValue] = .value(value)
    }

    mutating func encodeNil(forKey key: Key) throws { set(.null, key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { set(.bool(value), key) }
    mutating func encode(_ value: String, forKey key: Key) throws { set(.string(value), key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { set(.number(value), key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { set(.number(Double(value)), key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { set(.integer(Int64(value)), key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { set(.integer(Int64(value)), key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { set(.integer(Int64(value)), key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { set(.integer(Int64(value)), key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { set(.integer(value), key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { set(.unsignedInteger(UInt64(value)), key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { set(.unsignedInteger(UInt64(value)), key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { set(.unsignedInteger(UInt64(value)), key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { set(.unsignedInteger(UInt64(value)), key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { set(.unsignedInteger(value), key) }

    mutating func encode(_ value: some Encodable, forKey key: Key) throws {
        let child = ProtobufValueBox()
        try value.encode(to: ProtobufValueEncoder(box: child, codingPath: codingPath + [key]))
        box.object?[key.stringValue] = .box(child)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type, forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = ProtobufValueBox()
        box.object?[key.stringValue] = .box(child)
        return ProtobufValueEncoder(box: child, codingPath: codingPath + [key]).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let child = ProtobufValueBox()
        box.object?[key.stringValue] = .box(child)
        return ProtobufValueEncoder(box: child, codingPath: codingPath + [key]).unkeyedContainer()
    }

    mutating func superEncoder() -> Encoder {
        let child = ProtobufValueBox()
        box.object?["super"] = .box(child)
        return ProtobufValueEncoder(box: child, codingPath: codingPath)
    }

    mutating func superEncoder(forKey key: Key) -> Encoder {
        let child = ProtobufValueBox()
        box.object?[key.stringValue] = .box(child)
        return ProtobufValueEncoder(box: child, codingPath: codingPath + [key])
    }
}

import Foundation

/// Decodes a `Decodable` straight from `Object`/`Value` wire bytes. Unlike `ProtobufValueDecoder`, it builds no
/// intermediate `JSONValue` tree, and leaf values never allocate a nested decoder. The buffer is only valid
/// during `decode`, which is synchronous.
final class ProtobufDirectDecoder: Decoder {
    enum Node {
        case object(Range<Int>)
        case value(Range<Int>)
    }

    let buffer: UnsafeRawBufferPointer
    let node: Node
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any] = [:]

    init(buffer: UnsafeRawBufferPointer, node: Node, codingPath: [CodingKey]) {
        self.buffer = buffer
        self.node = node
        self.codingPath = codingPath
    }

    static func decode<Value: Decodable>(_: Value.Type, from data: Data) throws -> Value {
        try data.withUnsafeBytes { buffer in
            try Value(from: ProtobufDirectDecoder(buffer: buffer, node: .object(0 ..< buffer.count), codingPath: []))
        }
    }

    /// Decodes one `Value` message, taking the leaf fast path when possible.
    static func decode<Value: Decodable>(
        _: Value.Type, buffer: UnsafeRawBufferPointer, value range: Range<Int>, codingPath: @autoclosure () -> [CodingKey]
    ) throws -> Value {
        // Type equality plus a bit cast is much cheaper than the protocol cast below for the most common leaves.
        if Value.self == String.self {
            return try unsafeBitCast(leaf(String.self, buffer, range, codingPath()), to: Value.self)
        }
        if Value.self == Int.self {
            return try unsafeBitCast(leaf(Int.self, buffer, range, codingPath()), to: Value.self)
        }
        if Value.self == Double.self {
            return try unsafeBitCast(leaf(Double.self, buffer, range, codingPath()), to: Value.self)
        }
        if Value.self == Bool.self {
            return try unsafeBitCast(leaf(Bool.self, buffer, range, codingPath()), to: Value.self)
        }
        if Value.self == JSONValue.self {
            var reader = ProtobufWireDecoder.Reader(buffer, range: range)
            return try reader.value() as! Value
        }
        // Metatype equality avoids a runtime conformance lookup for every nested struct, array, and dictionary.
        let type: Any.Type = Value.self
        let primitive: ProtobufDirectPrimitive.Type? = if type == Int64.self { Int64.self }
        else if type == UInt64.self { UInt64.self }
        else if type == Float.self { Float.self }
        else if type == Int32.self { Int32.self }
        else if type == UInt32.self { UInt32.self }
        else if type == Int16.self { Int16.self }
        else if type == UInt16.self { UInt16.self }
        else if type == Int8.self { Int8.self }
        else if type == UInt8.self { UInt8.self }
        else if type == UInt.self { UInt.self }
        else { nil }
        if let primitive {
            guard let decoded = try primitive.init(scalar: ProtobufWireScalar(buffer, value: range), buffer: buffer) else {
                throw mismatch(Value.self, codingPath())
            }
            return decoded as! Value
        }
        return try Value(from: ProtobufDirectDecoder(buffer: buffer, node: .value(range), codingPath: codingPath()))
    }

    private static func leaf<Leaf: ProtobufDirectPrimitive>(
        _: Leaf.Type, _ buffer: UnsafeRawBufferPointer, _ range: Range<Int>, _ codingPath: @autoclosure () -> [CodingKey]
    ) throws -> Leaf {
        guard let decoded = try Leaf(scalar: ProtobufWireScalar(buffer, value: range), buffer: buffer) else {
            throw mismatch(Leaf.self, codingPath())
        }
        return decoded
    }

    private static func mismatch(_ type: Any.Type, _ codingPath: [CodingKey]) -> DecodingError {
        .typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Unexpected protobuf value"))
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let range: Range<Int>
        switch node {
        case let .object(object):
            range = object
        case let .value(value):
            guard case let .object(object) = try ProtobufWireScalar(buffer, value: value) else {
                throw mismatch([String: JSONValue].self, "Expected an object")
            }
            range = object
        }
        return try KeyedDecodingContainer(ProtobufDirectKeyedContainer(
            buffer: buffer, entries: ProtobufWireScalar.entries(buffer, object: range), codingPath: codingPath
        ))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard case let .value(value) = node, case let .array(array) = try ProtobufWireScalar(buffer, value: value) else {
            throw mismatch([JSONValue].self, "Expected an array")
        }
        return try ProtobufDirectUnkeyedContainer(
            buffer: buffer, items: ProtobufWireScalar.items(buffer, array: array), codingPath: codingPath
        )
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        ProtobufDirectSingleValueContainer(decoder: self)
    }

    func mismatch(_ type: Any.Type, _ description: String) -> DecodingError {
        .typeMismatch(type, .init(codingPath: codingPath, debugDescription: description))
    }
}

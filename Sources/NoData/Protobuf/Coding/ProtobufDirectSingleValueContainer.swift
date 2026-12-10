struct ProtobufDirectSingleValueContainer: SingleValueDecodingContainer {
    let decoder: ProtobufDirectDecoder

    var codingPath: [CodingKey] {
        decoder.codingPath
    }

    func decodeNil() -> Bool {
        guard case let .value(range) = decoder.node, case .null = try? ProtobufWireScalar(decoder.buffer, value: range) else {
            return false
        }
        return true
    }

    func decode<Value: Decodable>(_: Value.Type) throws -> Value {
        guard case let .value(range) = decoder.node else {
            // A top-level object can only be decoded as a keyed type.
            if Value.self is ProtobufDirectPrimitive.Type {
                throw decoder.mismatch(Value.self, "Expected a scalar")
            }
            return try Value(from: decoder)
        }
        if Value.self is ProtobufDirectPrimitive.Type || Value.self == JSONValue.self {
            return try ProtobufDirectDecoder.decode(Value.self, buffer: decoder.buffer, value: range, codingPath: codingPath)
        }
        return try Value(from: decoder)
    }
}

struct ProtobufDirectUnkeyedContainer: UnkeyedDecodingContainer {
    let buffer: UnsafeRawBufferPointer
    let items: [Range<Int>]
    let codingPath: [CodingKey]
    var currentIndex = 0

    var count: Int? {
        items.count
    }

    var isAtEnd: Bool {
        currentIndex >= items.count
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else { throw endError() }
        if case .null = try ProtobufWireScalar(buffer, value: items[currentIndex]) {
            currentIndex += 1
            return true
        }
        return false
    }

    mutating func decode<Value: Decodable>(_: Value.Type) throws -> Value {
        let range = try next()
        return try ProtobufDirectDecoder.decode(Value.self, buffer: buffer, value: range, codingPath: codingPath)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        try ProtobufDirectDecoder(buffer: buffer, node: .value(next()), codingPath: codingPath).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        try ProtobufDirectDecoder(buffer: buffer, node: .value(next()), codingPath: codingPath).unkeyedContainer()
    }

    mutating func superDecoder() throws -> Decoder {
        try ProtobufDirectDecoder(buffer: buffer, node: .value(next()), codingPath: codingPath)
    }

    private mutating func next() throws -> Range<Int> {
        guard !isAtEnd else { throw endError() }
        defer { currentIndex += 1 }
        return items[currentIndex]
    }

    private func endError() -> DecodingError {
        .valueNotFound(JSONValue.self, .init(codingPath: codingPath, debugDescription: "End of array"))
    }
}

struct JSONDirectUnkeyedContainer: UnkeyedDecodingContainer {
    let document: JSONDocument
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
        if JSONScanner.isNull(document.buffer, items[currentIndex]) {
            currentIndex += 1
            return true
        }
        return false
    }

    mutating func decode<Value: Decodable>(_: Value.Type) throws -> Value {
        let range = try next()
        return try JSONDirectDecoder.decode(Value.self, document: document, range: range, codingPath: codingPath)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        try JSONDirectDecoder(document: document, range: next(), codingPath: codingPath).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        try JSONDirectDecoder(document: document, range: next(), codingPath: codingPath).unkeyedContainer()
    }

    mutating func superDecoder() throws -> Decoder {
        try JSONDirectDecoder(document: document, range: next(), codingPath: codingPath)
    }

    private mutating func next() throws -> Range<Int> {
        guard !isAtEnd else { throw endError() }
        defer { currentIndex += 1 }
        return items[currentIndex]
    }

    private func endError() -> DecodingError {
        .valueNotFound(Any.self, .init(codingPath: codingPath, debugDescription: "End of array"))
    }
}

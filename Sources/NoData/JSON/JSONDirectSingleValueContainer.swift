struct JSONDirectSingleValueContainer: SingleValueDecodingContainer {
    let decoder: JSONDirectDecoder

    var codingPath: [CodingKey] {
        decoder.codingPath
    }

    func decodeNil() -> Bool {
        JSONScanner.isNull(decoder.buffer, decoder.range)
    }

    func decode<Value: Decodable>(_: Value.Type) throws -> Value {
        try JSONDirectDecoder.decode(Value.self, document: decoder.document, range: decoder.range, codingPath: codingPath)
    }
}

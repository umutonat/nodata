/// Looks fields up by comparing key bytes in place; large objects get a dictionary so lookups stay constant time.
struct JSONDirectKeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let document: JSONDocument
    let entries: [(key: Range<Int>, value: Range<Int>)]
    let codingPath: [CodingKey]
    private let lookup: [String: Range<Int>]?

    init(document: JSONDocument, entries: [(key: Range<Int>, value: Range<Int>)], codingPath: [CodingKey]) throws {
        self.document = document
        let buffer = document.buffer
        self.entries = entries
        self.codingPath = codingPath
        if entries.count > 16 {
            var lookup: [String: Range<Int>] = [:]
            for entry in entries {
                // Encoder output never repeats keys; leave anything else to JSONDecoder.
                guard try lookup.updateValue(entry.value, forKey: JSONScanner.string(buffer, entry.key)) == nil else {
                    throw JSONScanner.failure()
                }
            }
            self.lookup = lookup
        } else {
            lookup = nil
        }
    }

    private var buffer: UnsafeRawBufferPointer {
        document.buffer
    }

    var allKeys: [Key] {
        if let lookup {
            return lookup.keys.compactMap { Key(stringValue: $0) }
        }
        return entries.compactMap { entry in (try? JSONScanner.string(buffer, entry.key)).flatMap { Key(stringValue: $0) } }
    }

    func contains(_ key: Key) -> Bool {
        range(named: key.stringValue) != nil
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        try JSONScanner.isNull(buffer, value(forKey: key))
    }

    func decode<Value: Decodable>(_: Value.Type, forKey key: Key) throws -> Value {
        try JSONDirectDecoder.decode(Value.self, document: document, range: value(forKey: key), codingPath: codingPath + [key])
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type, forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        try decoder(forKey: key).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try decoder(forKey: key).unkeyedContainer()
    }

    func superDecoder() throws -> Decoder {
        guard let range = range(named: "super") else { throw JSONScanner.failure() }
        return JSONDirectDecoder(document: document, range: range, codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> Decoder {
        try decoder(forKey: key)
    }

    private func decoder(forKey key: Key) throws -> JSONDirectDecoder {
        try JSONDirectDecoder(document: document, range: value(forKey: key), codingPath: codingPath + [key])
    }

    private func value(forKey key: Key) throws -> Range<Int> {
        guard let range = range(named: key.stringValue) else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Missing field \(key.stringValue)"))
        }
        return range
    }

    private func range(named name: String) -> Range<Int>? {
        if let lookup {
            return lookup[name]
        }
        var name = name
        return entries.first { JSONScanner.key(buffer, $0.key, equals: &name) }?.value
    }
}

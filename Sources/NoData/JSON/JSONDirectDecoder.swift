import Foundation

/// Decodes a `Decodable` straight from JSON bytes, matching `JSONDecoder`'s default strategies. Anything it cannot
/// read exactly as `JSONDecoder` would throws, and callers retry with `JSONDecoder`. The buffer is only valid
/// during a call, which is synchronous.
final class JSONDirectDecoder: Decoder {
    let document: JSONDocument
    let range: Range<Int>
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any] = [:]

    var buffer: UnsafeRawBufferPointer {
        document.buffer
    }

    init(document: JSONDocument, range: Range<Int>, codingPath: [CodingKey]) {
        self.document = document
        self.range = range
        self.codingPath = codingPath
    }

    static func decode<Value: Decodable>(_: Value.Type, from data: Data) throws -> Value {
        try data.withUnsafeBytes { buffer in
            let document = try JSONDocument(buffer)
            return try decode(Value.self, document: document, range: document.root(), codingPath: [])
        }
    }

    /// Decodes a stored record: one change object or an array of them.
    static func changes<Value: Decodable>(_: Value.Type, from data: Data) throws -> [TypedChange<Value>] {
        try data.withUnsafeBytes { buffer in
            let document = try JSONDocument(buffer)
            let range = try document.root()
            let objects = buffer[range.lowerBound] == UInt8(ascii: "[") ? try document.items(range) : [range]
            return try objects.map { object in
                let change = try change(Value.self, document: document, range: object)
                return TypedChange(revision: change.revision, collection: change.collection, id: change.id, fields: change.value)
            }
        }
    }

    /// Decodes a stored change element, returning its header and its `fields` decoded as `Value` (`nil` for a delete).
    static func change<Value: Decodable>(
        _: Value.Type, document: JSONDocument, range: Range<Int>
    ) throws -> (revision: UInt64, collection: String, id: String, value: Value?) {
        var revision: UInt64?
        var collection: String?
        var id: String?
        var fields: Range<Int>?
        let buffer = document.buffer
        for entry in try document.entries(range) {
            switch try JSONScanner.string(buffer, entry.key) {
            case "revision": revision = try JSONScanner.integer(buffer, entry.value)
            case "collection": collection = try JSONScanner.string(buffer, entry.value)
            case "id": id = try JSONScanner.string(buffer, entry.value)
            case "fields": fields = entry.value
            default: break
            }
        }
        guard let revision, let collection, let id else { throw JSONScanner.failure() }
        let value = try fields.flatMap { fields in
            JSONScanner.isNull(buffer, fields) ? nil : try decode(Value.self, document: document, range: fields, codingPath: [])
        }
        return (revision, collection, id, value)
    }

    /// Decodes one value, taking leaf fast paths without allocating a nested decoder.
    static func decode<Value: Decodable>(
        _: Value.Type, document: JSONDocument, range: Range<Int>, codingPath: @autoclosure () -> [CodingKey]
    ) throws -> Value {
        let buffer = document.buffer
        if Value.self == String.self {
            return try unsafeBitCast(JSONScanner.string(buffer, range), to: Value.self)
        }
        if Value.self == Int.self {
            return try unsafeBitCast(JSONScanner.integer(buffer, range) as Int, to: Value.self)
        }
        if Value.self == Double.self {
            return try unsafeBitCast(JSONScanner.double(buffer, range), to: Value.self)
        }
        if Value.self == Bool.self {
            return try unsafeBitCast(JSONScanner.bool(buffer, range), to: Value.self)
        }
        if let leaf = try leafValue(Value.self, buffer: buffer, range: range) {
            return leaf
        }
        return try Value(from: JSONDirectDecoder(document: document, range: range, codingPath: codingPath()))
    }

    /// Scalars and the types `JSONDecoder` special-cases by default; `nil` for types that decode through containers.
    /// Metatype equality is a pointer comparison; `is T.Type` casts would cost a runtime lookup per call.
    private static func leafValue<Value>(_: Value.Type, buffer: UnsafeRawBufferPointer, range: Range<Int>) throws -> Value? {
        let type: Any.Type = Value.self
        if type == Int64.self { return try JSONScanner.integer(buffer, range) as Int64 as? Value }
        if type == UInt64.self { return try JSONScanner.integer(buffer, range) as UInt64 as? Value }
        if type == Float.self { return try JSONScanner.float(buffer, range) as? Value }
        if type == Int32.self { return try JSONScanner.integer(buffer, range) as Int32 as? Value }
        if type == UInt32.self { return try JSONScanner.integer(buffer, range) as UInt32 as? Value }
        if type == Int16.self { return try JSONScanner.integer(buffer, range) as Int16 as? Value }
        if type == UInt16.self { return try JSONScanner.integer(buffer, range) as UInt16 as? Value }
        if type == Int8.self { return try JSONScanner.integer(buffer, range) as Int8 as? Value }
        if type == UInt8.self { return try JSONScanner.integer(buffer, range) as UInt8 as? Value }
        if type == UInt.self { return try JSONScanner.integer(buffer, range) as UInt as? Value }
        if type == Data.self {
            guard let data = try Data(base64Encoded: JSONScanner.string(buffer, range)) else { throw JSONScanner.failure() }
            return data as? Value
        }
        if type == URL.self {
            guard let url = try URL(string: JSONScanner.string(buffer, range)) else { throw JSONScanner.failure() }
            return url as? Value
        }
        if type == Decimal.self || type == JSONValue.self {
            // Decimal parsing and integer-versus-double classification are left to JSONDecoder.
            throw JSONScanner.failure()
        }
        return nil
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        try KeyedDecodingContainer(JSONDirectKeyedContainer<Key>(
            document: document, entries: document.entries(range), codingPath: codingPath
        ))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        try JSONDirectUnkeyedContainer(document: document, items: document.items(range), codingPath: codingPath)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        JSONDirectSingleValueContainer(decoder: self)
    }
}

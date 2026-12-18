import Foundation

/// Looks fields up by comparing key bytes in place; large maps get a dictionary so lookups stay constant time.
struct ProtobufDirectKeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let buffer: UnsafeRawBufferPointer
    let entries: [(key: Range<Int>, value: Range<Int>)]
    let codingPath: [CodingKey]
    private let lookup: [String: Range<Int>]?

    init(buffer: UnsafeRawBufferPointer, entries: [(key: Range<Int>, value: Range<Int>)], codingPath: [CodingKey]) throws {
        self.buffer = buffer
        self.entries = entries
        self.codingPath = codingPath
        if entries.count > 16 {
            var lookup: [String: Range<Int>] = [:]
            for entry in entries {
                try lookup[ProtobufWireScalar.string(buffer, entry.key)] = entry.value
            }
            self.lookup = lookup
        } else {
            lookup = nil
        }
    }

    var allKeys: [Key] {
        if let lookup {
            return lookup.keys.compactMap { Key(stringValue: $0) }
        }
        var names: [String] = []
        for entry in entries {
            guard let name = try? ProtobufWireScalar.string(buffer, entry.key), !names.contains(name) else { continue }
            names.append(name)
        }
        return names.compactMap { Key(stringValue: $0) }
    }

    func contains(_ key: Key) -> Bool {
        range(for: key) != nil
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let range = range(for: key) else { return true }
        if case .null = try ProtobufWireScalar(buffer, value: range) {
            return true
        }
        return false
    }

    // Scalar requirements read in place; the generic path below builds a coding path only for nested values.
    func decode(_: String.Type, forKey key: Key) throws -> String { try leaf(String.self, key) }
    func decode(_: Bool.Type, forKey key: Key) throws -> Bool { try leaf(Bool.self, key) }
    func decode(_: Double.Type, forKey key: Key) throws -> Double { try leaf(Double.self, key) }
    func decode(_: Float.Type, forKey key: Key) throws -> Float { try leaf(Float.self, key) }
    func decode(_: Int.Type, forKey key: Key) throws -> Int { try leaf(Int.self, key) }
    func decode(_: Int8.Type, forKey key: Key) throws -> Int8 { try leaf(Int8.self, key) }
    func decode(_: Int16.Type, forKey key: Key) throws -> Int16 { try leaf(Int16.self, key) }
    func decode(_: Int32.Type, forKey key: Key) throws -> Int32 { try leaf(Int32.self, key) }
    func decode(_: Int64.Type, forKey key: Key) throws -> Int64 { try leaf(Int64.self, key) }
    func decode(_: UInt.Type, forKey key: Key) throws -> UInt { try leaf(UInt.self, key) }
    func decode(_: UInt8.Type, forKey key: Key) throws -> UInt8 { try leaf(UInt8.self, key) }
    func decode(_: UInt16.Type, forKey key: Key) throws -> UInt16 { try leaf(UInt16.self, key) }
    func decode(_: UInt32.Type, forKey key: Key) throws -> UInt32 { try leaf(UInt32.self, key) }
    func decode(_: UInt64.Type, forKey key: Key) throws -> UInt64 { try leaf(UInt64.self, key) }

    private func leaf<Leaf: ProtobufDirectPrimitive>(_: Leaf.Type, _ key: Key) throws -> Leaf {
        guard let value = try Leaf(scalar: ProtobufWireScalar(buffer, value: value(forKey: key)), buffer: buffer) else {
            let path = codingPath
            throw DecodingError.typeMismatch(Leaf.self, .init(codingPath: path + [key], debugDescription: "Unexpected protobuf value"))
        }
        return value
    }

    func decode<Value: Decodable>(_: Value.Type, forKey key: Key) throws -> Value {
        let path = codingPath
        return try ProtobufDirectDecoder.decode(Value.self, buffer: buffer, value: value(forKey: key), codingPath: path + [key])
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
        guard let range = lookupRange(named: "super") else {
            throw DecodingError.valueNotFound(Decoder.self, .init(codingPath: codingPath, debugDescription: "Missing super"))
        }
        return ProtobufDirectDecoder(buffer: buffer, node: .value(range), codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> Decoder {
        try decoder(forKey: key)
    }

    private func decoder(forKey key: Key) throws -> ProtobufDirectDecoder {
        try ProtobufDirectDecoder(buffer: buffer, node: .value(value(forKey: key)), codingPath: codingPath + [key])
    }

    private func value(forKey key: Key) throws -> Range<Int> {
        guard let range = range(for: key) else {
            throw DecodingError.keyNotFound(
                key, .init(codingPath: codingPath, debugDescription: "Missing field \(key.stringValue)")
            )
        }
        return range
    }

    private func range(for key: Key) -> Range<Int>? {
        lookupRange(named: key.stringValue)
    }

    /// The last entry with a key wins, matching protobuf map semantics.
    private func lookupRange(named name: String) -> Range<Int>? {
        if let lookup {
            return lookup[name]
        }
        var name = name
        return name.withUTF8 { utf8 in
            for entry in entries.reversed() where entry.key.count == utf8.count {
                if utf8.isEmpty || memcmp(utf8.baseAddress!, buffer.baseAddress! + entry.key.lowerBound, utf8.count) == 0 {
                    return entry.value
                }
            }
            return nil
        }
    }
}

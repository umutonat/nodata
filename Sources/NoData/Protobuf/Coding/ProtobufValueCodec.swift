import Foundation
import SwiftProtobuf

enum ProtobufValueCodec {
    static func encode(_ fields: [String: JSONValue]) throws -> Data {
        ProtobufWireEncoder.object(fields)
    }

    /// The previous encoder through generated messages, kept so tests can check the wire encoder against it.
    static func encodeWithMessages(_ fields: [String: JSONValue]) throws -> Data {
        var object = Nodata_Storage_Object()
        object.fields = try fields.mapValues { try encodeValue($0).serializedData() }
        return try object.serializedData()
    }

    static func decode(_ data: Data) throws -> [String: JSONValue] {
        try ProtobufWireDecoder.object(PayloadCompression.decompress(data))
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from stored: Data) throws -> Value {
        let data = try PayloadCompression.decompress(stored)
        if let value = try? ProtobufDirectDecoder.decode(type, from: data) {
            return value
        }
        let fields = try decode(data)
        do {
            return try ProtobufValueDecoder.decode(type, fields: fields)
        } catch {
            return try JSONDecoder().decode(type, from: JSONEncoder().encode(fields))
        }
    }

    private static func encodeValue(_ value: JSONValue) throws -> Nodata_Storage_Value {
        var encoded = Nodata_Storage_Value()
        switch value {
        case .null:
            encoded.isNull = true
        case let .bool(item):
            encoded.boolValue = item
        case let .number(item):
            encoded.doubleValue = item
        case let .integer(item):
            encoded.int64Value = item
        case let .unsignedInteger(item):
            encoded.uint64Value = item
        case let .string(item):
            encoded.stringValue = item
        case let .array(items):
            var array = Nodata_Storage_Array()
            array.values = try items.map { try encodeValue($0).serializedData() }
            encoded.arrayValue = try array.serializedData()
        case let .object(fields):
            encoded.objectValue = try encode(fields)
        }
        return encoded
    }
}

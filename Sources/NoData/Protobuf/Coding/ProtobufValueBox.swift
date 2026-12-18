import Foundation

/// One value being encoded. Leaves are stored inline as `JSONValue`, so only containers allocate a box.
final class ProtobufValueBox {
    enum Entry {
        case value(JSONValue)
        case box(ProtobufValueBox)

        func materialize() throws -> JSONValue {
            switch self {
            case let .value(value): value
            case let .box(box): try box.materialize()
            }
        }
    }

    var scalar: JSONValue?
    var object: [String: Entry]?
    var array: [Entry]?

    func materialize() throws -> JSONValue {
        if let scalar {
            return scalar
        }
        if let object {
            return try .object(object.mapValues { try $0.materialize() })
        }
        if let array {
            return try .array(array.map { try $0.materialize() })
        }
        throw NoDataError.invalidDocument
    }
}

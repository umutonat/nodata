import Foundation

/// Fast replay path: validates one journal line and reads each change's header and element range without
/// `JSONDecoder`. Returns `nil` for anything unusual (checkpoints, duplicate keys, unexpected types), and callers
/// then use the `JSONDecoder` path, which decides between success and `corruptLog`.
enum JSONLineHeaders {
    struct Header {
        let change: ChangeHeader
        let range: Range<Int>
        /// The change has a `sealed` key, as every change in an encrypted store does.
        let isSealed: Bool
    }

    static func parse(_ payload: Data) -> [Header]? {
        payload.withUnsafeBytes { buffer -> [Header]? in
            // Ends of the line, its changes, and their `fields` objects, so nothing is scanned twice.
            guard let ends = try? JSONScanner.validate(buffer, recordingDepth: 2) else { return nil }
            let start = JSONScanner.skipWhitespace(buffer, 0, buffer.count)
            guard let root = try? JSONScanner.value(buffer, from: start, buffer.count, ends: ends) else { return nil }
            let elements: [Range<Int>]
            switch buffer[root.lowerBound] {
            case UInt8(ascii: "["):
                guard let items = try? JSONScanner.items(buffer, array: root, ends: ends) else { return nil }
                elements = items
            case UInt8(ascii: "{"):
                elements = [root]
            default:
                return nil
            }
            var headers: [Header] = []
            headers.reserveCapacity(elements.count)
            for element in elements {
                guard buffer[element.lowerBound] == UInt8(ascii: "{"), let header = header(buffer, element, ends) else {
                    return nil
                }
                headers.append(header)
            }
            return headers
        }
    }

    private static func header(_ buffer: UnsafeRawBufferPointer, _ element: Range<Int>, _ ends: [Int: Int]) -> Header? {
        guard let entries = try? JSONScanner.entries(buffer, object: element, ends: ends) else { return nil }
        var revision: UInt64?
        var collection: String?
        var id: String?
        var fields: Range<Int>?
        var sealed: Range<Int>?
        for entry in entries {
            let key = UnsafeRawBufferPointer(rebasing: buffer[(entry.key.lowerBound + 1) ..< (entry.key.upperBound - 1)])
            switch true {
            case key.elementsEqual("revision".utf8):
                guard revision == nil else { return nil }
                revision = try? JSONScanner.integer(buffer, entry.value)
                guard revision != nil else { return nil }
            case key.elementsEqual("collection".utf8):
                guard collection == nil else { return nil }
                collection = try? JSONScanner.string(buffer, entry.value)
                guard collection != nil else { return nil }
            case key.elementsEqual("id".utf8):
                guard id == nil else { return nil }
                id = try? JSONScanner.string(buffer, entry.value)
                guard id != nil else { return nil }
            case key.elementsEqual("fields".utf8):
                guard fields == nil else { return nil }
                fields = entry.value
            case key.elementsEqual("sealed".utf8):
                guard sealed == nil else { return nil }
                sealed = entry.value
            default:
                // `kind` marks a checkpoint; escaped or unknown keys are left to the slow path.
                return nil
            }
        }
        guard let revision, let collection, let id, fields == nil || sealed == nil else { return nil }
        let isDelete: Bool
        if let value = sealed ?? fields {
            let first = buffer[value.lowerBound]
            if JSONScanner.isNull(buffer, value) {
                isDelete = true
            } else if first == UInt8(ascii: sealed == nil ? "{" : "\"") {
                isDelete = false
            } else {
                return nil
            }
        } else {
            isDelete = true
        }
        return Header(
            change: ChangeHeader(revision: revision, collection: collection, id: id, isDelete: isDelete),
            range: element, isSealed: sealed != nil
        )
    }
}

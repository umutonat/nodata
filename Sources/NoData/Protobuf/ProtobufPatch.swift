import Foundation

/// A partial update payload: the top-level fields that changed, and the location of the record it builds on.
/// Appending `changed` to the base `Object` bytes gives the new document, because a repeated map key keeps its last
/// value. It starts with `0x01`, which no protobuf message or compressed payload starts with, so an unresolved
/// patch fails with `corruptLog` instead of being misread. Updates that remove a field are written whole.
struct ProtobufPatch {
    static let marker: UInt8 = 1
    /// Reads follow at most this many patches back before reaching a full record.
    static let maximumDepth = 8
    /// Smaller documents are always written whole; patching them saves too little.
    static let minimumDocumentSize = 1024

    let depth: UInt8
    let base: RecordLocation
    /// An `Object` message holding only the changed fields.
    let changed: Data

    init(depth: UInt8, base: RecordLocation, changed: Data) {
        self.depth = depth
        self.base = base
        self.changed = changed
    }

    static func depth(of payload: Data) -> Int {
        payload.first == marker && payload.count > 1 ? Int(payload[payload.startIndex + 1]) : 0
    }

    func encoded() -> Data {
        var data = Data([Self.marker, depth])
        func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(base.revision)
        append(base.offset)
        append(UInt32(base.length))
        append(UInt32(base.position))
        append(UInt32(base.element?.range.lowerBound ?? 0))
        append(UInt32(base.element?.range.count ?? 0))
        append(base.element?.checksum ?? 0)
        data.append(changed)
        return data
    }

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        var cursor = 2
        func integer<Integer: FixedWidthInteger>(_: Integer.Type) throws -> Integer {
            let size = MemoryLayout<Integer>.size
            guard bytes.count - cursor >= size else { throw NoDataError.corruptLog }
            defer { cursor += size }
            return bytes.withUnsafeBytes { Integer(littleEndian: $0.loadUnaligned(fromByteOffset: cursor, as: Integer.self)) }
        }
        guard bytes.count > 2, bytes[0] == Self.marker else { throw NoDataError.corruptLog }
        depth = bytes[1]
        let revision = try integer(UInt64.self)
        let offset = try integer(UInt64.self)
        let length = try Int(integer(UInt32.self))
        let position = try Int(integer(UInt32.self))
        let elementStart = try Int(integer(UInt32.self))
        let elementCount = try Int(integer(UInt32.self))
        let checksum = try integer(UInt32.self)
        let element = elementCount == 0
            ? nil : ElementSpan(range: elementStart ..< elementStart + elementCount, checksum: checksum)
        base = RecordLocation(offset: offset, length: length, position: position, revision: revision, element: element)
        changed = Data(bytes[cursor...])
    }
}

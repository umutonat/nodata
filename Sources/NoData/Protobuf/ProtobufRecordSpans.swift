/// Byte ranges of each `records` entry (field 1) in a serialized `Nodata_Storage_Batch`.
enum ProtobufRecordSpans {
    static func of(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>]? {
        var spans: [Range<Int>] = []
        var cursor = 0
        while cursor < bytes.count {
            guard let tag = varint(bytes, &cursor) else { return nil }
            switch (tag >> 3, tag & 7) {
            case (1, 2):
                guard let length = varint(bytes, &cursor), length <= UInt64(bytes.count - cursor) else { return nil }
                spans.append(cursor ..< cursor + Int(length))
                cursor += Int(length)
            case (_, 0):
                guard varint(bytes, &cursor) != nil else { return nil }
            case (_, 2):
                guard let length = varint(bytes, &cursor), length <= UInt64(bytes.count - cursor) else { return nil }
                cursor += Int(length)
            default:
                return nil
            }
        }
        return spans
    }

    private static func varint(_ bytes: UnsafeRawBufferPointer, _ cursor: inout Int) -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 7) {
            guard cursor < bytes.count else { return nil }
            let byte = bytes[cursor]
            cursor += 1
            value |= UInt64(byte & 0x7F) << UInt64(shift)
            if byte & 0x80 == 0 {
                return value
            }
        }
        return nil
    }
}

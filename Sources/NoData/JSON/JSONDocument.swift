/// One validated JSON document being decoded: its bytes and where each object and array ends.
final class JSONDocument {
    let buffer: UnsafeRawBufferPointer
    let ends: [Int: Int]

    init(_ buffer: UnsafeRawBufferPointer) throws {
        self.buffer = buffer
        ends = try JSONScanner.validate(buffer)
    }

    func entries(_ range: Range<Int>) throws -> [(key: Range<Int>, value: Range<Int>)] {
        try JSONScanner.entries(buffer, object: range, ends: ends)
    }

    func items(_ range: Range<Int>) throws -> [Range<Int>] {
        try JSONScanner.items(buffer, array: range, ends: ends)
    }

    /// The whole document's top-level value.
    func root() throws -> Range<Int> {
        let start = JSONScanner.skipWhitespace(buffer, 0, buffer.count)
        return try JSONScanner.value(buffer, from: start, buffer.count, ends: ends)
    }
}

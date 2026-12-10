/// Byte ranges of the top-level elements of one JSON payload, found by tracking strings and nesting depth.
enum JSONElementSpans {
    /// Returns the element ranges of a top-level array, or the whole payload for a single object.
    static func of(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>]? {
        guard let first = bytes.first else { return nil }
        if first == UInt8(ascii: "{") {
            return [0 ..< bytes.count]
        }
        guard first == UInt8(ascii: "[") else { return nil }
        var spans: [Range<Int>] = []
        var depth = 0
        var start = -1
        var inString = false
        var escaped = false
        for index in 1 ..< bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                if depth == 0 {
                    start = index
                }
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 {
                    return byte == UInt8(ascii: "]") ? spans : nil
                }
                depth -= 1
                if depth == 0 {
                    spans.append(start ..< index + 1)
                }
            default:
                break
            }
        }
        return nil
    }
}

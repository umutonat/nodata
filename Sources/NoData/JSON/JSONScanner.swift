import Foundation

/// Finds JSON value boundaries and reads scalars in place. Values the scanner cannot read exactly as `JSONDecoder`
/// would (exponent integers, invalid UTF-8, duplicate keys) throw, and callers fall back to `JSONDecoder`.
enum JSONScanner {
    static func failure(_ description: String = "Unsupported JSON for direct decoding") -> DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: description))
    }

    /// Checks the whole document against strict JSON (no trailing commas, leading zeros, raw control characters,
    /// bad escapes, lone surrogates, or invalid UTF-8), so fields the decoder skips cannot hide input that
    /// `JSONDecoder` would reject. Stricter is safe: rejected input falls back to `JSONDecoder`.
    /// Returns the end of every object and array, keyed by its start, so later scans can skip containers in one step.
    @discardableResult
    static func validate(_ buffer: UnsafeRawBufferPointer, recordingDepth: Int = .max) throws -> [Int: Int] {
        var ends: [Int: Int] = [:]
        var index = skipWhitespace(buffer, 0, buffer.count)
        try validateValue(buffer, &index, depth: 0, ends: &ends, recording: recordingDepth)
        guard skipWhitespace(buffer, index, buffer.count) == buffer.count else { throw failure() }
        return ends
    }

    private static func validateValue(
        _ buffer: UnsafeRawBufferPointer, _ index: inout Int, depth: Int, ends: inout [Int: Int], recording: Int
    ) throws {
        let end = buffer.count
        guard index < end, depth < 256 else { throw failure() }
        let start = index
        defer {
            if depth <= recording, index > start, buffer[start] == UInt8(ascii: "{") || buffer[start] == UInt8(ascii: "[") {
                ends[start] = index
            }
        }
        switch buffer[index] {
        case UInt8(ascii: "{"):
            index = skipWhitespace(buffer, index + 1, end)
            if index < end, buffer[index] == UInt8(ascii: "}") {
                index += 1
                return
            }
            while true {
                guard index < end, buffer[index] == UInt8(ascii: "\"") else { throw failure() }
                try validateString(buffer, &index)
                index = skipWhitespace(buffer, index, end)
                guard index < end, buffer[index] == UInt8(ascii: ":") else { throw failure() }
                index = skipWhitespace(buffer, index + 1, end)
                try validateValue(buffer, &index, depth: depth + 1, ends: &ends, recording: recording)
                index = skipWhitespace(buffer, index, end)
                guard index < end else { throw failure() }
                if buffer[index] == UInt8(ascii: "}") {
                    index += 1
                    return
                }
                guard buffer[index] == UInt8(ascii: ",") else { throw failure() }
                index = skipWhitespace(buffer, index + 1, end)
            }
        case UInt8(ascii: "["):
            index = skipWhitespace(buffer, index + 1, end)
            if index < end, buffer[index] == UInt8(ascii: "]") {
                index += 1
                return
            }
            while true {
                try validateValue(buffer, &index, depth: depth + 1, ends: &ends, recording: recording)
                index = skipWhitespace(buffer, index, end)
                guard index < end else { throw failure() }
                if buffer[index] == UInt8(ascii: "]") {
                    index += 1
                    return
                }
                guard buffer[index] == UInt8(ascii: ",") else { throw failure() }
                index = skipWhitespace(buffer, index + 1, end)
            }
        case UInt8(ascii: "\""):
            try validateString(buffer, &index)
        case UInt8(ascii: "t"):
            try literal(buffer, &index, "true")
        case UInt8(ascii: "f"):
            try literal(buffer, &index, "false")
        case UInt8(ascii: "n"):
            try literal(buffer, &index, "null")
        default:
            try validateNumber(buffer, &index)
        }
    }

    private static func literal(_ buffer: UnsafeRawBufferPointer, _ index: inout Int, _ word: StaticString) throws {
        let count = word.utf8CodeUnitCount
        guard buffer.count - index >= count,
              memcmp(buffer.baseAddress! + index, word.utf8Start, count) == 0
        else { throw failure() }
        index += count
    }

    private static func validateNumber(_ buffer: UnsafeRawBufferPointer, _ index: inout Int) throws {
        let end = buffer.count
        func digits() -> Int {
            let start = index
            while index < end, buffer[index] >= UInt8(ascii: "0"), buffer[index] <= UInt8(ascii: "9") {
                index += 1
            }
            return index - start
        }
        if index < end, buffer[index] == UInt8(ascii: "-") {
            index += 1
        }
        guard index < end else { throw failure() }
        if buffer[index] == UInt8(ascii: "0") {
            index += 1
        } else {
            guard digits() > 0 else { throw failure() }
        }
        if index < end, buffer[index] == UInt8(ascii: ".") {
            index += 1
            guard digits() > 0 else { throw failure() }
        }
        if index < end, buffer[index] == UInt8(ascii: "e") || buffer[index] == UInt8(ascii: "E") {
            index += 1
            if index < end, buffer[index] == UInt8(ascii: "+") || buffer[index] == UInt8(ascii: "-") {
                index += 1
            }
            guard digits() > 0 else { throw failure() }
        }
    }

    private static func validateString(_ buffer: UnsafeRawBufferPointer, _ index: inout Int) throws {
        let end = buffer.count
        index += 1
        while index < end {
            let byte = buffer[index]
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                return
            case UInt8(ascii: "\\"):
                guard index + 1 < end else { throw failure() }
                switch buffer[index + 1] {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"),
                     UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                    index += 2
                case UInt8(ascii: "u"):
                    let body = UnsafeRawBufferPointer(rebasing: buffer[(index + 2) ..< end])
                    let scalar = try hex(body, 0)
                    index += 6
                    if (0xD800 ..< 0xDC00).contains(scalar) {
                        guard end - index >= 6, buffer[index] == UInt8(ascii: "\\"), buffer[index + 1] == UInt8(ascii: "u"),
                              try (0xDC00 ..< 0xE000).contains(hex(UnsafeRawBufferPointer(rebasing: buffer[(index + 2) ..< end]), 0))
                        else { throw failure() }
                        index += 6
                    } else if (0xDC00 ..< 0xE000).contains(scalar) {
                        throw failure()
                    }
                default:
                    throw failure()
                }
            case 0 ..< 0x20:
                throw failure()
            case 0x80...:
                index += try utf8SequenceLength(buffer, index)
            default:
                index += 1
            }
        }
        throw failure()
    }

    /// Length of a well-formed UTF-8 sequence starting at `index` (rejecting overlong forms and surrogates).
    private static func utf8SequenceLength(_ buffer: UnsafeRawBufferPointer, _ index: Int) throws -> Int {
        let lead = buffer[index]
        let (length, low, high): (Int, UInt8, UInt8) = switch lead {
        case 0xC2 ... 0xDF: (2, 0x80, 0xBF)
        case 0xE0: (3, 0xA0, 0xBF)
        case 0xE1 ... 0xEC, 0xEE ... 0xEF: (3, 0x80, 0xBF)
        case 0xED: (3, 0x80, 0x9F)
        case 0xF0: (4, 0x90, 0xBF)
        case 0xF1 ... 0xF3: (4, 0x80, 0xBF)
        case 0xF4: (4, 0x80, 0x8F)
        default: throw failure()
        }
        guard buffer.count - index >= length, (low ... high).contains(buffer[index + 1]) else { throw failure() }
        for offset in 2 ..< max(2, length) where !(0x80 ... 0xBF).contains(buffer[index + offset]) {
            throw failure()
        }
        return length
    }

    static func skipWhitespace(_ buffer: UnsafeRawBufferPointer, _ index: Int, _ end: Int) -> Int {
        var index = index
        while index < end {
            switch buffer[index] {
            case 0x20, 0x0A, 0x0D, 0x09: index += 1
            default: return index
            }
        }
        return index
    }

    /// The range of the value starting at `start`, without surrounding whitespace.
    static func value(
        _ buffer: UnsafeRawBufferPointer, from start: Int, _ end: Int, ends: [Int: Int] = [:]
    ) throws -> Range<Int> {
        guard start < end else { throw failure() }
        switch buffer[start] {
        case UInt8(ascii: "\""):
            return try start ..< stringEnd(buffer, start, end)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            if let known = ends[start] {
                guard known <= end else { throw failure() }
                return start ..< known
            }
            var depth = 0
            var index = start
            while index < end {
                switch buffer[index] {
                case UInt8(ascii: "\""):
                    index = try stringEnd(buffer, index, end)
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 {
                        return start ..< index + 1
                    }
                default:
                    break
                }
                index += 1
            }
            throw failure()
        default:
            var index = start
            while index < end {
                switch buffer[index] {
                case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x0A, 0x0D, 0x09:
                    return start ..< index
                default:
                    index += 1
                }
            }
            return start ..< end
        }
    }

    /// The index just past the closing quote of the string starting at `start`.
    private static func stringEnd(_ buffer: UnsafeRawBufferPointer, _ start: Int, _ end: Int) throws -> Int {
        var index = start + 1
        while index < end {
            switch buffer[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "\""): return index + 1
            default: index += 1
            }
        }
        throw failure()
    }

    static func entries(
        _ buffer: UnsafeRawBufferPointer, object range: Range<Int>, ends: [Int: Int] = [:]
    ) throws -> [(key: Range<Int>, value: Range<Int>)] {
        guard range.count >= 2, buffer[range.lowerBound] == UInt8(ascii: "{") else { throw failure("Expected an object") }
        let end = range.upperBound - 1
        var entries: [(key: Range<Int>, value: Range<Int>)] = []
        var index = skipWhitespace(buffer, range.lowerBound + 1, end)
        while index < end {
            let key = try value(buffer, from: index, end)
            guard buffer[key.lowerBound] == UInt8(ascii: "\"") else { throw failure() }
            index = skipWhitespace(buffer, key.upperBound, end)
            guard index < end, buffer[index] == UInt8(ascii: ":") else { throw failure() }
            let item = try value(buffer, from: skipWhitespace(buffer, index + 1, end), end, ends: ends)
            entries.append((key: key, value: item))
            index = skipWhitespace(buffer, item.upperBound, end)
            if index < end {
                guard buffer[index] == UInt8(ascii: ",") else { throw failure() }
                index = skipWhitespace(buffer, index + 1, end)
            }
        }
        return entries
    }

    static func items(
        _ buffer: UnsafeRawBufferPointer, array range: Range<Int>, ends: [Int: Int] = [:]
    ) throws -> [Range<Int>] {
        guard range.count >= 2, buffer[range.lowerBound] == UInt8(ascii: "[") else { throw failure("Expected an array") }
        let end = range.upperBound - 1
        var items: [Range<Int>] = []
        var index = skipWhitespace(buffer, range.lowerBound + 1, end)
        while index < end {
            let item = try value(buffer, from: index, end, ends: ends)
            items.append(item)
            index = skipWhitespace(buffer, item.upperBound, end)
            if index < end {
                guard buffer[index] == UInt8(ascii: ",") else { throw failure() }
                index = skipWhitespace(buffer, index + 1, end)
            }
        }
        return items
    }

    static func isNull(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) -> Bool {
        range.count == 4 && buffer[range.lowerBound] == UInt8(ascii: "n")
    }

    static func bool(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) throws -> Bool {
        if range.count == 4, buffer[range.lowerBound] == UInt8(ascii: "t") {
            return true
        }
        if range.count == 5, buffer[range.lowerBound] == UInt8(ascii: "f") {
            return false
        }
        throw failure()
    }

    /// Integers written without a fraction or exponent; anything else falls back.
    static func integer<Integer: FixedWidthInteger>(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) throws -> Integer {
        var index = range.lowerBound
        let negative = index < range.upperBound && buffer[index] == UInt8(ascii: "-")
        if negative {
            index += 1
        }
        guard index < range.upperBound else { throw failure() }
        var value: Integer = 0
        while index < range.upperBound {
            let digit = buffer[index] &- UInt8(ascii: "0")
            guard digit < 10 else { throw failure() }
            let (multiplied, overflow) = value.multipliedReportingOverflow(by: 10)
            let (next, overflow2) = negative
                ? multiplied.subtractingReportingOverflow(Integer(digit))
                : multiplied.addingReportingOverflow(Integer(digit))
            guard !overflow, !overflow2 else { throw failure() }
            value = next
            index += 1
        }
        return value
    }

    static func double(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) throws -> Double {
        try parseFloating(buffer, range) { strtod($0, $1) }
    }

    static func float(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) throws -> Float {
        try parseFloating(buffer, range) { strtof($0, $1) }
    }

    private static func parseFloating<Floating: BinaryFloatingPoint>(
        _ buffer: UnsafeRawBufferPointer, _ range: Range<Int>,
        _ parse: (UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Floating
    ) throws -> Floating {
        guard !range.isEmpty, range.count < 64 else { throw failure() }
        let first = buffer[range.lowerBound]
        guard first == UInt8(ascii: "-") || (first >= UInt8(ascii: "0") && first <= UInt8(ascii: "9")) else {
            throw failure()
        }
        return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: 64) { text in
            for (offset, index) in range.enumerated() {
                let byte = buffer[index]
                // strtod also accepts hex, inf, and nan; JSON allows only these characters.
                switch byte {
                case UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "."),
                     UInt8(ascii: "e"), UInt8(ascii: "E"):
                    text[offset] = CChar(bitPattern: byte)
                default:
                    throw failure()
                }
            }
            text[range.count] = 0
            var stop: UnsafeMutablePointer<CChar>?
            let value = parse(text.baseAddress!, &stop)
            guard stop == text.baseAddress! + range.count, value.isFinite else { throw failure() }
            return value
        }
    }

    static func string(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) throws -> String {
        guard range.count >= 2, buffer[range.lowerBound] == UInt8(ascii: "\"") else { throw failure("Expected a string") }
        let body = UnsafeRawBufferPointer(rebasing: buffer[(range.lowerBound + 1) ..< (range.upperBound - 1)])
        if !body.contains(UInt8(ascii: "\\")) {
            return try ProtobufWireScalar.string(body, 0 ..< body.count)
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(body.count)
        var index = 0
        while index < body.count {
            let byte = body[index]
            guard byte == UInt8(ascii: "\\") else {
                bytes.append(byte)
                index += 1
                continue
            }
            guard index + 1 < body.count else { throw failure() }
            let escape = body[index + 1]
            index += 2
            switch escape {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): bytes.append(escape)
            case UInt8(ascii: "b"): bytes.append(0x08)
            case UInt8(ascii: "f"): bytes.append(0x0C)
            case UInt8(ascii: "n"): bytes.append(0x0A)
            case UInt8(ascii: "r"): bytes.append(0x0D)
            case UInt8(ascii: "t"): bytes.append(0x09)
            case UInt8(ascii: "u"):
                var scalar = try hex(body, index)
                index += 4
                if (0xD800 ..< 0xDC00).contains(scalar) {
                    guard index + 6 <= body.count, body[index] == UInt8(ascii: "\\"), body[index + 1] == UInt8(ascii: "u")
                    else { throw failure() }
                    let low = try hex(body, index + 2)
                    guard (0xDC00 ..< 0xE000).contains(low) else { throw failure() }
                    scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    index += 6
                }
                guard let unicode = Unicode.Scalar(scalar) else { throw failure() }
                bytes.append(contentsOf: String(Character(unicode)).utf8)
            default:
                throw failure()
            }
        }
        return try bytes.withUnsafeBytes { try ProtobufWireScalar.string($0, 0 ..< $0.count) }
    }

    private static func hex(_ body: UnsafeRawBufferPointer, _ index: Int) throws -> UInt32 {
        guard index + 4 <= body.count else { throw failure() }
        var value: UInt32 = 0
        for offset in 0 ..< 4 {
            let byte = body[index + offset]
            let digit: UInt8 = switch byte {
            case UInt8(ascii: "0") ... UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "a") ... UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A") ... UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            default: throw failure()
            }
            value = value << 4 | UInt32(digit)
        }
        return value
    }

    /// Whether a key's raw bytes (with quotes) equal `name`; escaped keys are decoded first.
    static func key(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>, equals name: inout String) -> Bool {
        let body = (range.lowerBound + 1) ..< (range.upperBound - 1)
        if UnsafeRawBufferPointer(rebasing: buffer[body]).contains(UInt8(ascii: "\\")) {
            return (try? string(buffer, range)) == name
        }
        return name.withUTF8 { utf8 in
            utf8.count == body.count
                && (utf8.isEmpty || memcmp(utf8.baseAddress!, buffer.baseAddress! + body.lowerBound, utf8.count) == 0)
        }
    }
}

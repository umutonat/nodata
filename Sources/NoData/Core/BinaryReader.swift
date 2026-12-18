/// Bounds-checked little-endian reads for cache files. A struct with mutating methods, unlike closures over a
/// captured cursor, needs no dynamic exclusivity checks in hot loops.
struct BinaryReader {
    let raw: UnsafeRawBufferPointer
    private(set) var cursor = 0

    init(_ raw: UnsafeRawBufferPointer) {
        self.raw = raw
    }

    var isAtEnd: Bool {
        cursor == raw.count
    }

    var remaining: Int {
        raw.count - cursor
    }

    mutating func uint64() -> UInt64? {
        guard raw.count - cursor >= 8 else { return nil }
        defer { cursor += 8 }
        return UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: cursor, as: UInt64.self))
    }

    mutating func uint32() -> UInt32? {
        guard raw.count - cursor >= 4 else { return nil }
        defer { cursor += 4 }
        return UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
    }

    mutating func bytes(count: Int) -> UnsafeRawBufferPointer? {
        guard count >= 0, count <= raw.count - cursor else { return nil }
        defer { cursor += count }
        return UnsafeRawBufferPointer(rebasing: raw[cursor ..< cursor + count])
    }

    /// A string stored as a 64-bit length and UTF-8 bytes.
    mutating func string64() -> String? {
        guard let count = uint64(), count <= UInt64(remaining), let bytes = bytes(count: Int(count)) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

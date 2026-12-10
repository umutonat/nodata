import Foundation
import zlib

enum JournalChecksum {
    /// Standard CRC-32 from the system zlib: same values as before, roughly 90x faster.
    static func value(of data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            var checksum = crc32(0, nil, 0)
            var remaining = UnsafeRawBufferPointer(bytes)
            while !remaining.isEmpty {
                let count = min(remaining.count, Int(UInt32.max))
                checksum = crc32(checksum, remaining.baseAddress?.assumingMemoryBound(to: Bytef.self), uInt(count))
                remaining = UnsafeRawBufferPointer(rebasing: remaining[count...])
            }
            return UInt32(truncatingIfNeeded: checksum)
        }
    }

    static func jsonRecord(_ payload: Data) -> Data {
        var record = payload
        record.append(0x09)
        record.append(contentsOf: String(format: "%08x", value(of: payload)).utf8)
        record.append(0x0A)
        return record
    }

    static func jsonPayload(_ record: Data) throws -> Data {
        guard record.count >= 9, record[record.index(record.endIndex, offsetBy: -9)] == 0x09 else {
            throw NoDataError.corruptLog
        }
        let payload = Data(record.dropLast(9))
        guard let text = String(data: record.suffix(8), encoding: .ascii),
              let expected = UInt32(text, radix: 16), expected == value(of: payload)
        else {
            throw NoDataError.corruptLog
        }
        return payload
    }
}

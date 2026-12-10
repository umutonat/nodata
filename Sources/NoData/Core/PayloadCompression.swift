import Compression
import Foundation

/// Compressed payloads start with `0x00`, which no protobuf message can start with (field 0 is invalid), followed
/// by the algorithm, the original size as a little-endian `UInt32`, and the compressed bytes. Payloads that do not
/// shrink are stored as-is, so reading never depends on the store's current setting.
enum PayloadCompression {
    private static let marker: UInt8 = 0
    private static let headerSize = 6
    /// Small payloads rarely shrink enough to pay for the header.
    private static let minimumSize = 96

    static func compress(_ data: Data, using mode: NoDataCompression) -> Data {
        guard let (tag, algorithm) = algorithm(for: mode), data.count >= minimumSize,
              data.count <= RecordLocation.maximumRecordLength
        else { return data }
        var output = Data(count: headerSize + data.count)
        let written = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                compression_encode_buffer(
                    out.baseAddress!.assumingMemoryBound(to: UInt8.self) + headerSize, data.count,
                    input.baseAddress!.assumingMemoryBound(to: UInt8.self), data.count, nil, algorithm
                )
            }
        }
        guard written > 0, headerSize + written < data.count else { return data }
        output[0] = marker
        output[1] = tag
        withUnsafeBytes(of: UInt32(data.count).littleEndian) { output.replaceSubrange(2 ..< 6, with: $0) }
        output.count = headerSize + written
        return output
    }

    /// Returns `data` unchanged unless it carries the compression marker.
    static func decompress(_ data: Data) throws -> Data {
        guard data.first == marker else { return data }
        guard data.count > headerSize, let algorithm = algorithm(tag: data[data.startIndex + 1]) else {
            throw NoDataError.corruptLog
        }
        let size = Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt32.self)) })
        guard size > 0, size <= RecordLocation.maximumRecordLength else { throw NoDataError.corruptLog }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                compression_decode_buffer(
                    out.baseAddress!.assumingMemoryBound(to: UInt8.self), size,
                    input.baseAddress!.assumingMemoryBound(to: UInt8.self) + headerSize, data.count - headerSize,
                    nil, algorithm
                )
            }
        }
        guard written == size else { throw NoDataError.corruptLog }
        return output
    }

    private static func algorithm(for mode: NoDataCompression) -> (UInt8, compression_algorithm)? {
        switch mode {
        case .none: nil
        case .lzfse: (1, COMPRESSION_LZFSE)
        case .zlib: (2, COMPRESSION_ZLIB)
        }
    }

    private static func algorithm(tag: UInt8) -> compression_algorithm? {
        switch tag {
        case 1: COMPRESSION_LZFSE
        case 2: COMPRESSION_ZLIB
        default: nil
        }
    }
}

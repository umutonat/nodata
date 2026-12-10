import Foundation

/// One document's bytes inside a multi-document record, with a CRC-32 so they can be read and verified alone.
struct ElementSpan: Sendable {
    let range: Range<Int>
    let checksum: UInt32

    /// Pairs each range with its checksum; ranges are trusted only when their count matches the record count.
    static func list(in payload: Data, ranges: [Range<Int>]?, count: Int) -> [ElementSpan]? {
        guard count > 1, let ranges, ranges.count == count else { return nil }
        return ranges.map { range in
            let bytes = payload[payload.startIndex + range.lowerBound ..< payload.startIndex + range.upperBound]
            return ElementSpan(range: range, checksum: JournalChecksum.value(of: bytes))
        }
    }
}

/// One live document's place in the journal, packed to 40 bytes because one is held per live document.
struct RecordLocation: Sendable {
    let offset: UInt64
    let revision: UInt64
    private let storedLength: UInt32
    private let storedPosition: UInt32
    private let elementStart: UInt32
    /// Element byte count; `0` means the document has no element span.
    private let elementCount: UInt32
    private let elementChecksum: UInt32

    /// Writes larger than this are rejected, so record lengths and element ranges always fit in 32 bits.
    static var maximumRecordLength: Int {
        1 << 30
    }

    init(offset: UInt64, length: Int, position: Int, revision: UInt64, element: ElementSpan? = nil) {
        self.offset = offset
        self.revision = revision
        storedLength = UInt32(clamping: length)
        storedPosition = UInt32(clamping: position)
        if let element, element.range.count > 0, element.range.upperBound <= Int(UInt32.max) {
            elementStart = UInt32(element.range.lowerBound)
            elementCount = UInt32(element.range.count)
            elementChecksum = element.checksum
        } else {
            elementStart = 0
            elementCount = 0
            elementChecksum = 0
        }
    }

    var length: Int {
        Int(storedLength)
    }

    var position: Int {
        Int(storedPosition)
    }

    /// This document's bytes inside the record payload; `nil` means decode the whole record.
    var element: ElementSpan? {
        guard elementCount > 0 else { return nil }
        let start = Int(elementStart)
        return ElementSpan(range: start ..< start + Int(elementCount), checksum: elementChecksum)
    }
}

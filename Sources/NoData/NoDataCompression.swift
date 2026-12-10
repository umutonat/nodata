/// Per-document payload compression for the protobuf engine, using Apple's Compression framework.
public enum NoDataCompression: Sendable, Equatable {
    case none
    /// Fast, with a good ratio on Apple hardware; the usual choice.
    case lzfse
    /// Slower but smaller; useful for text-heavy documents.
    case zlib
}

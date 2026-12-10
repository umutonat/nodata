import Foundation

/// A key made of several values, compared part by part; used by compound indexes.
public struct NoDataCompoundKey: Hashable, Comparable, Sendable {
    let parts: [IndexKey]

    public init(_ first: some Hashable & Sendable, _ rest: any Hashable & Sendable...) {
        parts = [IndexKey(first)] + rest.map { IndexKey(erased: AnyHashable($0)) }
    }

    init(parts: [IndexKey]) {
        self.parts = parts
    }

    public static func < (lhs: NoDataCompoundKey, rhs: NoDataCompoundKey) -> Bool {
        lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }
}

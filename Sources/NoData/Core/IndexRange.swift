/// Bounds for an ordered index scan; `nil` bounds are open. Keys of a different type than the bounds never match.
struct IndexRange: Sendable {
    var lower: IndexKey?
    var lowerInclusive = true
    var upper: IndexKey?
    var upperInclusive = true

    static var all: IndexRange {
        IndexRange()
    }

    init() {}

    init(lower: IndexKey) {
        self.lower = lower
    }

    /// Strings starting with `prefix`, bounded above by the prefix with its last character incremented. That bound
    /// may include a few strings without the prefix, which the full predicate filters out; it never excludes one.
    init?(prefix: String) {
        guard let last = prefix.unicodeScalars.last, let next = Unicode.Scalar(last.value + 1) else { return nil }
        var upperText = String(prefix.unicodeScalars.dropLast())
        upperText.unicodeScalars.append(next)
        lower = IndexKey(prefix)
        upper = IndexKey(upperText)
        upperInclusive = false
    }

    init<Key: Comparable & Hashable & Sendable>(_ range: some RangeExpression<Key>) throws {
        switch range {
        case let range as Range<Key>:
            lower = IndexKey(range.lowerBound)
            upper = IndexKey(range.upperBound)
            upperInclusive = false
        case let range as ClosedRange<Key>:
            lower = IndexKey(range.lowerBound)
            upper = IndexKey(range.upperBound)
        case let range as PartialRangeFrom<Key>:
            lower = IndexKey(range.lowerBound)
        case let range as PartialRangeThrough<Key>:
            upper = IndexKey(range.upperBound)
        case let range as PartialRangeUpTo<Key>:
            upper = IndexKey(range.upperBound)
            upperInclusive = false
        default:
            throw NoDataError.invalidQuery
        }
    }

    /// Keeps the tighter bound on each side, so `x > 5 && x < 10` scans one range.
    func intersection(_ other: IndexRange) -> IndexRange {
        var result = self
        if let lower = other.lower, lower.rank == rank ?? lower.rank {
            if result.lower == nil || result.lower! < lower {
                (result.lower, result.lowerInclusive) = (lower, other.lowerInclusive)
            } else if result.lower == lower {
                result.lowerInclusive = result.lowerInclusive && other.lowerInclusive
            }
        }
        if let upper = other.upper, upper.rank == rank ?? upper.rank {
            if result.upper == nil || upper < result.upper! {
                (result.upper, result.upperInclusive) = (upper, other.upperInclusive)
            } else if result.upper == upper {
                result.upperInclusive = result.upperInclusive && other.upperInclusive
            }
        }
        return result
    }

    private var rank: Int? {
        (lower ?? upper).map(\.rank)
    }

    func isBelow(_ key: IndexKey) -> Bool {
        if let rank, key.rank != rank {
            return key.rank < rank
        }
        guard let lower else { return false }
        return lowerInclusive ? key < lower : key <= lower
    }

    func isAbove(_ key: IndexKey) -> Bool {
        if let rank, key.rank != rank {
            return key.rank > rank
        }
        guard let upper else { return false }
        return upperInclusive ? upper < key : upper <= key
    }
}

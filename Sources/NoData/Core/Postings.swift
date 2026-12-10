/// The document numbers holding each key code in one index. A key held by one document is stored inline in an
/// array indexed by code, so unique and high-cardinality indexes allocate no set per key.
struct Postings {
    private static let none: UInt32 = .max
    private static let many: UInt32 = .max - 1
    private var single: [UInt32] = []
    private var multi: [UInt32: Set<UInt32>] = [:]
    private(set) var keyCount = 0

    /// Codes that currently have at least one document.
    var codes: [UInt32] {
        single.indices.compactMap { single[$0] == Self.none ? nil : UInt32($0) }
    }

    func count(_ code: UInt32) -> Int {
        guard Int(code) < single.count else { return 0 }
        switch single[Int(code)] {
        case Self.none: return 0
        case Self.many: return multi[code]?.count ?? 0
        default: return 1
        }
    }

    func members(_ code: UInt32) -> [UInt32] {
        guard Int(code) < single.count else { return [] }
        switch single[Int(code)] {
        case Self.none: return []
        case Self.many: return Array(multi[code] ?? [])
        case let number: return [number]
        }
    }

    func union(_ code: UInt32, into set: inout Set<UInt32>) {
        guard Int(code) < single.count else { return }
        switch single[Int(code)] {
        case Self.none: break
        case Self.many: set.formUnion(multi[code] ?? [])
        case let number: set.insert(number)
        }
    }

    /// Returns `true` when `code` had no documents before.
    @discardableResult
    mutating func insert(_ number: UInt32, at code: UInt32) -> Bool {
        if Int(code) >= single.count {
            single.append(contentsOf: repeatElement(Self.none, count: Int(code) + 1 - single.count))
        }
        switch single[Int(code)] {
        case Self.none:
            single[Int(code)] = number
            keyCount += 1
            return true
        case Self.many:
            multi[code, default: []].insert(number)
        case let existing where existing != number:
            single[Int(code)] = Self.many
            multi[code] = [existing, number]
        default:
            break
        }
        return false
    }

    /// Returns `true` when `code` has no documents left.
    @discardableResult
    mutating func remove(_ number: UInt32, at code: UInt32) -> Bool {
        guard Int(code) < single.count else { return false }
        switch single[Int(code)] {
        case Self.none:
            return false
        case Self.many:
            multi[code]?.remove(number)
            if let left = multi[code], left.count <= 1 {
                multi[code] = nil
                single[Int(code)] = left.first ?? Self.none
                if left.isEmpty {
                    keyCount -= 1
                    return true
                }
            }
            return false
        case number:
            single[Int(code)] = Self.none
            keyCount -= 1
            return true
        default:
            return false
        }
    }
}

/// Index keys are interned to integer codes, and documents are the `DocumentTable` numbers of the store, so IDs are
/// stored once and each live document costs a few integers. Each document's codes are kept so writes can remove
/// old postings without rereading the document. Callers must remove a document's entry before its number is freed.
struct SecondaryIndexes<Value> {
    typealias Keys = [[IndexKey]]
    typealias Update = (id: String, old: Keys, new: Keys)

    private let definitions: [NoDataIndex<Value>]
    private let positions: [String: Int]
    private var codes: [IndexKey: UInt32] = [:]
    private var keys: [IndexKey] = []
    private var postings: [Postings]
    /// Per document number and index: its single key code, `noKey`, or `manyKeys` when stored in `multiCodes`.
    private var singleCodes: [UInt32] = []
    /// Flattened codes (`-1` separates indexes) for documents with any index holding zero or several keys.
    private var multiCodes: [UInt32: [Int32]] = [:]
    /// Per index, codes in key order; built on the first ordered query and kept current by writes after that.
    private var sortedCodes: [[UInt32]?]
    private static var noKey: UInt32 {
        .max
    }

    private static var manyKeys: UInt32 {
        .max - 1
    }

    private(set) var isBuilt = false

    init(_ definitions: [NoDataIndex<Value>]) throws {
        var positions: [String: Int] = [:]
        for (position, index) in definitions.enumerated() {
            guard !index.name.isEmpty, positions[index.name] == nil else { throw NoDataError.invalidIndex }
            positions[index.name] = position
        }
        self.definitions = definitions
        self.positions = positions
        postings = Array(repeating: Postings(), count: definitions.count)
        sortedCodes = Array(repeating: nil, count: definitions.count)
    }

    func contains(_ name: String) -> Bool {
        positions[name] != nil
    }

    var isEmpty: Bool {
        definitions.isEmpty
    }

    /// Unique indexes must be built before any write so every write can be checked.
    var needsBuildBeforeWrites: Bool {
        !isBuilt && definitions.contains(where: \.unique)
    }

    /// Identifies the declared index set, so a saved snapshot is reused only for the same names in the same order.
    var signature: String {
        definitions.map(\.name).joined(separator: "\u{1F}")
    }

    var extractor: @Sendable (Value) -> Keys {
        let definitions = definitions
        return { value in definitions.map { $0.keys(value) } }
    }

    /// Every live document's codes into a key table that holds only keys still in use, for saving.
    func snapshot(_ table: DocumentTable) -> (keys: [IndexKey], documents: [(id: String, codes: [Int32])]) {
        var remapped: [UInt32: Int32] = [:]
        var used: [IndexKey] = []
        var documents: [(id: String, codes: [Int32])] = []
        documents.reserveCapacity(table.count)
        for entry in table {
            guard let number = table.number(of: entry.key), hasEntry(number) else { continue }
            let codes = flattenedCodes(of: number).map { code -> Int32 in
                guard code >= 0 else { return code }
                if let existing = remapped[UInt32(code)] {
                    return existing
                }
                let next = Int32(used.count)
                remapped[UInt32(code)] = next
                used.append(keys[Int(code)])
                return next
            }
            documents.append((id: entry.key, codes: codes))
        }
        return (keys: used, documents: documents)
    }

    /// Installs a saved snapshot; returns `false`, leaving the indexes unbuilt, unless it covers exactly the live
    /// documents with valid codes.
    mutating func install(
        keys savedKeys: [IndexKey], documents: [(id: String, codes: [Int32])], table: DocumentTable
    ) -> Bool {
        guard documents.count == table.count else { return false }
        codes = Dictionary(savedKeys.enumerated().map { ($1, UInt32($0)) }, uniquingKeysWith: { first, _ in first })
        guard codes.count == savedKeys.count else { return false }
        keys = savedKeys
        postings = Array(repeating: Postings(), count: definitions.count)
        singleCodes = Array(repeating: Self.noKey, count: table.numberLimit * definitions.count)
        multiCodes = [:]
        sortedCodes = Array(repeating: nil, count: definitions.count)
        for document in documents {
            guard let number = table.number(of: document.id), !hasEntry(number),
                  document.codes.count(where: { $0 < 0 }) == definitions.count - 1,
                  document.codes.allSatisfy({ $0 == -1 || (0 ..< Int32(savedKeys.count)).contains($0) })
            else {
                isBuilt = false
                return false
            }
            var grouped: Keys = [[]]
            for code in document.codes {
                if code < 0 {
                    grouped.append([])
                } else {
                    grouped[grouped.count - 1].append(savedKeys[Int(code)])
                }
            }
            addDocument(number, keys: grouped)
        }
        isBuilt = true
        return true
    }

    mutating func install(_ entries: [(id: String, keys: Keys)], table: DocumentTable) {
        codes = [:]
        keys = []
        postings = Array(repeating: Postings(), count: definitions.count)
        singleCodes = Array(repeating: Self.noKey, count: table.numberLimit * definitions.count)
        multiCodes = [:]
        sortedCodes = Array(repeating: nil, count: definitions.count)
        for entry in entries where !entry.keys.isEmpty {
            if let number = table.number(of: entry.id) {
                addDocument(number, keys: entry.keys)
            }
        }
        isBuilt = true
    }

    func ids(in name: String, matching key: IndexKey, table: DocumentTable) throws -> [String] {
        guard let position = positions[name] else { throw NoDataError.unknownIndex }
        guard let code = codes[key] else { return [] }
        return postings[position].members(code).map { table.id(of: $0) }.sorted()
    }

    func count(in name: String, matching key: IndexKey) throws -> Int {
        guard let position = positions[name] else { throw NoDataError.unknownIndex }
        return codes[key].map { postings[position].count($0) } ?? 0
    }

    /// IDs holding every key, in ID order; with `lastIsPrefix`, the last key matches any string key it prefixes.
    mutating func ids(
        in name: String, allOf keys: [IndexKey], lastIsPrefix: Bool, table: DocumentTable
    ) throws -> [String] {
        guard let position = positions[name] else { throw NoDataError.unknownIndex }
        guard !keys.isEmpty else { return [] }
        var sets: [Set<UInt32>] = []
        for (index, key) in keys.enumerated() {
            if lastIsPrefix, index == keys.count - 1, let prefix = key.value.base as? String {
                var matches = Set<UInt32>()
                let sorted = orderedCodes(at: position)
                var cursor = lowerBound(in: sorted, range: IndexRange(lower: key))
                while cursor < sorted.count, let text = self.keys[Int(sorted[cursor])].value.base as? String,
                      text.hasPrefix(prefix)
                {
                    postings[position].union(sorted[cursor], into: &matches)
                    cursor += 1
                }
                sets.append(matches)
            } else {
                sets.append(codes[key].map { Set(postings[position].members($0)) } ?? [])
            }
        }
        sets.sort { $0.count < $1.count }
        var result = sets[0]
        for set in sets.dropFirst() {
            result.formIntersection(set)
        }
        return result.map { table.id(of: $0) }.sorted()
    }

    /// IDs whose key falls in `range`, ordered by key and then by ID, stopping after `limit` IDs.
    mutating func ids(
        in name: String, range: IndexRange, descending: Bool, limit: Int?, table: DocumentTable
    ) throws -> [String] {
        guard let position = positions[name] else { throw NoDataError.unknownIndex }
        let sorted = orderedCodes(at: position)
        let start = lowerBound(in: sorted, range: range)
        let end = upperBound(in: sorted, range: range, from: start)
        var result: [String] = []
        let codes = descending ? Array(sorted[start ..< end].reversed()) : Array(sorted[start ..< end])
        for code in codes {
            var matches = postings[position].members(code).map { table.id(of: $0) }.sorted()
            if descending {
                matches.reverse()
            }
            result.append(contentsOf: matches)
            if let limit, result.count >= limit {
                return Array(result.prefix(limit))
            }
        }
        return result
    }

    mutating func count(in name: String, range: IndexRange) throws -> Int {
        guard let position = positions[name] else { throw NoDataError.unknownIndex }
        let sorted = orderedCodes(at: position)
        let start = lowerBound(in: sorted, range: range)
        let end = upperBound(in: sorted, range: range, from: start)
        return sorted[start ..< end].reduce(0) { $0 + postings[position].count($1) }
    }

    func covers(_ terms: [IndexTerm]) -> Bool {
        terms.contains { term in definitions.contains { $0.path == term.path } }
    }

    /// Returns the smallest candidate set among indexed terms, or `nil` when no term has an index.
    mutating func candidates(for terms: [IndexTerm], table: DocumentTable) -> Set<String>? {
        var best: Set<UInt32>?
        for term in terms {
            for (position, definition) in definitions.enumerated() where definition.path == term.path {
                let matches: Set<UInt32>
                if let key = term.key {
                    matches = codes[key].map { Set(postings[position].members($0)) } ?? []
                } else {
                    let sorted = orderedCodes(at: position)
                    let start = lowerBound(in: sorted, range: term.range)
                    let end = upperBound(in: sorted, range: term.range, from: start)
                    // Counting first avoids building a set larger than the best one found so far.
                    let count = sorted[start ..< end].reduce(0) { $0 + postings[position].count($1) }
                    guard best == nil || count < best!.count else { continue }
                    matches = sorted[start ..< end].reduce(into: Set<UInt32>()) {
                        postings[position].union($1, into: &$0)
                    }
                }
                if best == nil || matches.count < best!.count {
                    best = matches
                }
            }
        }
        return best.map { Set($0.map { table.id(of: $0) }) }
    }

    /// Captures old and new keys before a write so postings change only after the write commits.
    /// Throws `uniqueConstraintViolated` when the write would give two documents the same key in a unique index.
    func updates(ids: [String], values: [Value?], table: DocumentTable) throws -> [Update] {
        guard isBuilt else { return [] }
        let extract = extractor
        let updates = zip(ids, values).map { id, value in
            (
                id: id,
                old: table.number(of: id).flatMap { hasEntry($0) ? decode(flattenedCodes(of: $0)) : nil } ?? [],
                new: value.map(extract) ?? []
            )
        }
        let changing = Set(ids)
        for (position, definition) in definitions.enumerated() where definition.unique {
            var claimed: Set<IndexKey> = []
            for update in updates where update.new.indices.contains(position) {
                for key in update.new[position] {
                    guard claimed.insert(key).inserted else { throw NoDataError.uniqueConstraintViolated }
                    let holders = codes[key].map { postings[position].members($0) } ?? []
                    if holders.contains(where: { !changing.contains(table.id(of: $0)) }) {
                        throw NoDataError.uniqueConstraintViolated
                    }
                }
            }
        }
        return updates
    }

    /// Applies location changes and the index updates captured for them together, because removing a document
    /// frees its number in `table` and a later insert may reuse it.
    mutating func apply(
        _ updates: [Update], locations changes: [(id: String, location: RecordLocation?)], to table: inout DocumentTable
    ) {
        let newKeys = Dictionary(updates.map { ($0.id, $0.new) }, uniquingKeysWith: { _, last in last })
        for change in changes {
            if isBuilt, let number = table.number(of: change.id) {
                removeDocument(number)
            }
            table[change.id] = change.location
            if isBuilt, change.location != nil, let keys = newKeys[change.id], !keys.isEmpty,
               let number = table.number(of: change.id)
            {
                addDocument(number, keys: keys)
            }
        }
    }

    /// Undoes `apply`: `previous` holds each changed ID's location before the write, in write order.
    mutating func revert(
        _ updates: [Update], previous: [(id: String, location: RecordLocation?)], to table: inout DocumentTable
    ) {
        apply(
            updates.reversed().map { (id: $0.id, old: $0.new, new: $0.old) }, locations: previous.reversed(), to: &table
        )
    }

    private mutating func addDocument(_ number: UInt32, keys documentKeys: Keys) {
        var flattened: [Int32] = []
        for (position, indexKeys) in documentKeys.enumerated() {
            if position > 0 {
                flattened.append(-1)
            }
            for key in indexKeys {
                flattened.append(Int32(bitPattern: code(for: key)))
            }
        }
        let base = Int(number) * definitions.count
        if base + definitions.count > singleCodes.count {
            singleCodes.append(contentsOf: repeatElement(Self.noKey, count: base + definitions.count - singleCodes.count))
        }
        if documentKeys.count == definitions.count, documentKeys.allSatisfy({ $0.count == 1 }) {
            var position = 0
            Self.forEachCode(flattened) { _, code in
                singleCodes[base + position] = code
                position += 1
            }
        } else {
            for position in 0 ..< definitions.count {
                singleCodes[base + position] = Self.manyKeys
            }
            multiCodes[number] = flattened
        }
        Self.forEachCode(flattened) { position, code in
            if postings[position].insert(number, at: code), let sorted = sortedCodes[position] {
                let index = sortedPosition(of: code, in: sorted)
                sortedCodes[position]!.insert(code, at: index)
            }
        }
    }

    private mutating func removeDocument(_ number: UInt32) {
        guard isBuilt, hasEntry(number) else { return }
        Self.forEachCode(flattenedCodes(of: number)) { position, code in
            if postings[position].remove(number, at: code), let sorted = sortedCodes[position] {
                var index = sortedPosition(of: code, in: sorted)
                while index < sorted.count, sorted[index] != code {
                    index += 1
                }
                if index < sorted.count {
                    sortedCodes[position]!.remove(at: index)
                }
            }
        }
        let base = Int(number) * definitions.count
        for position in 0 ..< definitions.count {
            singleCodes[base + position] = Self.noKey
        }
        multiCodes[number] = nil
    }

    private func hasEntry(_ number: UInt32) -> Bool {
        let base = Int(number) * definitions.count
        guard !definitions.isEmpty, base < singleCodes.count else { return false }
        return singleCodes[base] != Self.noKey
    }

    private mutating func orderedCodes(at position: Int) -> [UInt32] {
        if let sorted = sortedCodes[position] {
            return sorted
        }
        let sorted = postings[position].codes.sorted { keys[Int($0)] < keys[Int($1)] }
        sortedCodes[position] = sorted
        return sorted
    }

    private func lowerBound(in sorted: [UInt32], range: IndexRange) -> Int {
        var (low, high) = (0, sorted.count)
        while low < high {
            let middle = (low + high) / 2
            if range.isBelow(keys[Int(sorted[middle])]) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    private func upperBound(in sorted: [UInt32], range: IndexRange, from start: Int) -> Int {
        var (low, high) = (start, sorted.count)
        while low < high {
            let middle = (low + high) / 2
            if range.isAbove(keys[Int(sorted[middle])]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }

    private func sortedPosition(of code: UInt32, in sorted: [UInt32]) -> Int {
        let key = keys[Int(code)]
        var (low, high) = (0, sorted.count)
        while low < high {
            let middle = (low + high) / 2
            if keys[Int(sorted[middle])] < key {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    private mutating func code(for key: IndexKey) -> UInt32 {
        if let existing = codes[key] {
            return existing
        }
        let code = UInt32(keys.count)
        codes[key] = code
        keys.append(key)
        return code
    }

    private func decode(_ flattened: [Int32]) -> Keys {
        var result: Keys = [[]]
        for code in flattened {
            if code < 0 {
                result.append([])
            } else {
                result[result.count - 1].append(keys[Int(code)])
            }
        }
        return result
    }

    private func flattenedCodes(of number: UInt32) -> [Int32] {
        let base = Int(number) * definitions.count
        guard definitions.count > 0, singleCodes[base] != Self.manyKeys else { return multiCodes[number] ?? [] }
        var flattened: [Int32] = []
        for position in 0 ..< definitions.count {
            if position > 0 {
                flattened.append(-1)
            }
            let code = singleCodes[base + position]
            if code != Self.noKey {
                flattened.append(Int32(bitPattern: code))
            }
        }
        return flattened
    }

    /// Static so callers' closures can mutate `self` without the call holding a copy that forces copy-on-write.
    private static func forEachCode(_ flattened: [Int32], _ body: (Int, UInt32) -> Void) {
        var position = 0
        for code in flattened {
            if code < 0 {
                position += 1
            } else {
                body(position, UInt32(bitPattern: code))
            }
        }
    }
}

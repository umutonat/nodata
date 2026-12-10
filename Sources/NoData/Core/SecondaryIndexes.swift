/// Index keys are interned to integer codes and documents to integer numbers, so each live document costs a few
/// integers instead of nested arrays of boxed keys. Each document's codes are kept so writes can remove old postings
/// without rereading the document.
struct SecondaryIndexes<Value> {
    typealias Keys = [[IndexKey]]
    typealias Update = (id: String, old: Keys, new: Keys)

    private let definitions: [NoDataIndex<Value>]
    private let positions: [String: Int]
    private var codes: [IndexKey: UInt32] = [:]
    private var keys: [IndexKey] = []
    private var postings: [[UInt32: Set<UInt32>]]
    private var numbers: [String: UInt32] = [:]
    private var ids: [String] = []
    /// Per document number and index: its single key code, `noKey`, or `manyKeys` when stored in `multiCodes`.
    private var singleCodes: [UInt32] = []
    /// Flattened codes (`-1` separates indexes) for documents with any index holding zero or several keys.
    private var multiCodes: [UInt32: [Int32]] = [:]
    private var freeNumbers: [UInt32] = []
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
        postings = Array(repeating: [:], count: definitions.count)
    }

    func contains(_ name: String) -> Bool {
        positions[name] != nil
    }

    var isEmpty: Bool {
        definitions.isEmpty
    }

    /// Identifies the declared index set, so a saved snapshot is reused only for the same names in the same order.
    var signature: String {
        definitions.map(\.name).joined(separator: "\u{1F}")
    }

    var currentKeys: [String: Keys] {
        var result: [String: Keys] = [:]
        result.reserveCapacity(numbers.count)
        for (id, number) in numbers {
            result[id] = decode(flattenedCodes(of: number))
        }
        return result
    }

    mutating func install(keysByID: [String: Keys]) {
        install(keysByID.map { (id: $0.key, keys: $0.value) })
    }

    var extractor: @Sendable (Value) -> Keys {
        let definitions = definitions
        return { value in definitions.map { $0.keys(value) } }
    }

    mutating func install(_ entries: [(id: String, keys: Keys)]) {
        codes = [:]
        keys = []
        postings = Array(repeating: [:], count: definitions.count)
        numbers = [:]
        numbers.reserveCapacity(entries.count)
        ids = []
        ids.reserveCapacity(entries.count)
        singleCodes = []
        singleCodes.reserveCapacity(entries.count * definitions.count)
        multiCodes = [:]
        freeNumbers = []
        for entry in entries where !entry.keys.isEmpty {
            add(entry.id, keys: entry.keys)
        }
        isBuilt = true
    }

    func ids(in name: String, matching key: IndexKey) throws -> [String] {
        guard let position = positions[name] else { throw NoDataError.unknownIndex }
        guard let code = codes[key] else { return [] }
        return (postings[position][code] ?? []).map { ids[Int($0)] }.sorted()
    }

    func covers(_ terms: [(path: IndexPath, key: IndexKey)]) -> Bool {
        terms.contains { term in definitions.contains { $0.path == term.path } }
    }

    /// Returns the smallest candidate set among indexed terms, or `nil` when no term has an index.
    func candidates(for terms: [(path: IndexPath, key: IndexKey)]) -> Set<String>? {
        var best: Set<UInt32>?
        for term in terms {
            for (position, definition) in definitions.enumerated() where definition.path == term.path {
                let matches = codes[term.key].flatMap { postings[position][$0] } ?? []
                if best == nil || matches.count < best!.count {
                    best = matches
                }
            }
        }
        return best.map { Set($0.map { ids[Int($0)] }) }
    }

    /// Captures old and new keys before a write so postings change only after the write commits.
    func updates(ids: [String], values: [Value?]) -> [Update] {
        guard isBuilt else { return [] }
        let extract = extractor
        return zip(ids, values).map { id, value in
            (id: id, old: numbers[id].map { decode(flattenedCodes(of: $0)) } ?? [], new: value.map(extract) ?? [])
        }
    }

    /// Undoes `apply` for updates whose write was rolled back.
    mutating func revert(_ updates: [Update]) {
        apply(updates.reversed().map { (id: $0.id, old: $0.new, new: $0.old) })
    }

    mutating func apply(_ updates: [Update]) {
        for update in updates {
            remove(update.id)
            if !update.new.isEmpty {
                add(update.id, keys: update.new)
            }
        }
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

    private mutating func add(_ id: String, keys documentKeys: Keys) {
        var flattened: [Int32] = []
        for (position, indexKeys) in documentKeys.enumerated() {
            if position > 0 {
                flattened.append(-1)
            }
            for key in indexKeys {
                flattened.append(Int32(bitPattern: code(for: key)))
            }
        }
        let number: UInt32
        if let reused = freeNumbers.popLast() {
            number = reused
            ids[Int(number)] = id
        } else {
            number = UInt32(ids.count)
            ids.append(id)
            singleCodes.append(contentsOf: repeatElement(Self.noKey, count: definitions.count))
        }
        let base = Int(number) * definitions.count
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
        numbers[id] = number
        Self.forEachCode(flattened) { position, code in
            postings[position][code, default: []].insert(number)
        }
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

    private mutating func remove(_ id: String) {
        guard let number = numbers.removeValue(forKey: id) else { return }
        Self.forEachCode(flattenedCodes(of: number)) { position, code in
            postings[position][code]?.remove(number)
            if postings[position][code]?.isEmpty == true {
                postings[position][code] = nil
            }
        }
        let base = Int(number) * definitions.count
        for position in 0 ..< definitions.count {
            singleCodes[base + position] = Self.noKey
        }
        multiCodes[number] = nil
        ids[Int(number)] = ""
        freeNumbers.append(number)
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

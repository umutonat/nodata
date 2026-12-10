public struct NoDataIndex<Value>: Sendable {
    public let name: String
    /// Rejects writes that would give two documents the same key with `NoDataError.uniqueConstraintViolated`.
    public let unique: Bool
    let keys: @Sendable (Value) -> [IndexKey]
    /// Lets `query(_: Predicate)` match `==` or `contains` on this property to the index.
    let path: IndexPath?

    /// Return a `NoDataCompoundKey` to index several properties together.
    public init(_ name: String, unique: Bool = false, key: @escaping @Sendable (Value) -> some Hashable & Sendable) {
        self.init(name: name, unique: unique, path: nil) { [IndexKey(key($0))] }
    }

    public static func elements(
        _ name: String, unique: Bool = false, of keys: @escaping @Sendable (Value) -> [some Hashable & Sendable]
    ) -> NoDataIndex {
        NoDataIndex(name: name, unique: unique, path: nil) { value in Array(Set(keys(value).map { IndexKey($0) })) }
    }

    /// Indexes a property by key path; the name defaults to the key path's description.
    public init(_ keyPath: KeyPath<Value, some Hashable & Sendable> & Sendable, name: String? = nil, unique: Bool = false) {
        self.init(name: name ?? "\(keyPath)", unique: unique, path: IndexPath(keyPath, elements: false)) {
            [IndexKey($0[keyPath: keyPath])]
        }
    }

    /// Indexes each element of an array property, matching `contains` in predicates.
    public static func elements(
        _ keyPath: KeyPath<Value, [some Hashable & Sendable]> & Sendable, name: String? = nil, unique: Bool = false
    ) -> NoDataIndex {
        NoDataIndex(name: name ?? "\(keyPath)", unique: unique, path: IndexPath(keyPath, elements: true)) { value in
            Array(Set(value[keyPath: keyPath].map { IndexKey($0) }))
        }
    }

    /// Indexes the case- and diacritic-insensitive words of a text, for `search(index:matching:)`.
    public static func words(_ name: String, of text: @escaping @Sendable (Value) -> String) -> NoDataIndex {
        NoDataIndex(name: name, unique: false, path: nil) { value in
            Array(Set(WordTokenizer.words(in: text(value)))).map { IndexKey($0) }
        }
    }

    private init(name: String, unique: Bool, path: IndexPath?, keys: @escaping @Sendable (Value) -> [IndexKey]) {
        self.name = name
        self.unique = unique
        self.path = path
        self.keys = keys
    }
}

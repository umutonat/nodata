public struct NoDataIndex<Value>: Sendable {
    public let name: String
    let keys: @Sendable (Value) -> [IndexKey]
    /// Lets `query(_: Predicate)` match `==` or `contains` on this property to the index.
    let path: IndexPath?

    public init(_ name: String, key: @escaping @Sendable (Value) -> some Hashable & Sendable) {
        self.init(name: name, path: nil) { [IndexKey(key($0))] }
    }

    public static func elements(
        _ name: String, of keys: @escaping @Sendable (Value) -> [some Hashable & Sendable]
    ) -> NoDataIndex {
        NoDataIndex(name: name, path: nil) { value in Array(Set(keys(value).map { IndexKey($0) })) }
    }

    /// Indexes a property by key path; the name defaults to the key path's description.
    public init(_ keyPath: KeyPath<Value, some Hashable & Sendable> & Sendable, name: String? = nil) {
        self.init(name: name ?? "\(keyPath)", path: IndexPath(keyPath, elements: false)) { [IndexKey($0[keyPath: keyPath])] }
    }

    /// Indexes each element of an array property, matching `contains` in predicates.
    public static func elements(
        _ keyPath: KeyPath<Value, [some Hashable & Sendable]> & Sendable, name: String? = nil
    ) -> NoDataIndex {
        NoDataIndex(name: name ?? "\(keyPath)", path: IndexPath(keyPath, elements: true)) { value in
            Array(Set(value[keyPath: keyPath].map { IndexKey($0) }))
        }
    }

    private init(name: String, path: IndexPath?, keys: @escaping @Sendable (Value) -> [IndexKey]) {
        self.name = name
        self.path = path
        self.keys = keys
    }
}

/// One indexable condition from a predicate: an exact key, or a range when `key` is `nil`.
struct IndexTerm {
    let path: IndexPath
    let key: IndexKey?
    let range: IndexRange

    init(path: IndexPath, key: IndexKey) {
        self.path = path
        self.key = key
        range = .all
    }

    init(path: IndexPath, range: IndexRange) {
        self.path = path
        key = nil
        self.range = range
    }
}

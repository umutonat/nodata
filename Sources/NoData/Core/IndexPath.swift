/// The property an index covers; `elements` means each array element is a key.
struct IndexPath: Hashable, @unchecked Sendable {
    let keyPath: AnyKeyPath
    let elements: Bool

    init(_ keyPath: AnyKeyPath, elements: Bool) {
        self.keyPath = keyPath
        self.elements = elements
    }
}

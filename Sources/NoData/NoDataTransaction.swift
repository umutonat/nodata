public struct NoDataTransaction<Value: Codable & Sendable> {
    private let readCommitted: (String) throws -> Value?
    private let committedRevision: (String) -> UInt64?
    private var order: [String] = []
    private var pending: [String: Value?] = [:]
    /// The store's revision when the transaction began; its writes commit at the following revisions, in order.
    public let currentRevision: UInt64

    init(
        currentRevision: UInt64, read: @escaping (String) throws -> Value?,
        revision: @escaping (String) -> UInt64?
    ) {
        self.currentRevision = currentRevision
        readCommitted = read
        committedRevision = revision
    }

    /// Returns this transaction's pending value when present, otherwise the committed value.
    public func get(id: String) throws -> Value? {
        if let write = pending[id] {
            return write
        }
        return try readCommitted(id)
    }

    /// Returns the committed revision; pending writes receive revisions only when the transaction commits.
    public func revision(of id: String) -> UInt64? {
        committedRevision(id)
    }

    /// Aborts the transaction unless the committed revision matches; `0` requires the document to be absent.
    public func expect(id: String, revision expected: UInt64) throws {
        guard (committedRevision(id) ?? 0) == expected else { throw NoDataError.revisionConflict }
    }

    public mutating func put(_ value: Value, id: String) throws {
        try record(value, id: id)
    }

    public mutating func delete(id: String) throws {
        try record(nil, id: id)
    }

    var writes: [(id: String, value: Value?)] {
        order.map { (id: $0, value: pending[$0] ?? nil) }
    }

    private mutating func record(_ value: Value?, id: String) throws {
        guard !id.isEmpty else { throw NoDataError.invalidIdentifier }
        if pending.updateValue(value, forKey: id) == nil {
            order.append(id)
        }
    }
}

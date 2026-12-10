import Foundation

public actor NoData<Value: Codable & Sendable> {
    private let backend: NoDataBackend<Value>

    /// `fileProtection` applies on iOS and watchOS; it is ignored on macOS.
    public init(
        _ engine: NoDataEngine = .json, at url: URL? = nil, maximumLiveDocuments: Int? = nil,
        indexes: [NoDataIndex<Value>] = [], encryption: NoDataEncryption? = nil,
        fileProtection: FileProtectionType? = nil
    ) throws {
        if let maximumLiveDocuments, maximumLiveDocuments < 1 {
            throw NoDataError.invalidCapacity
        }
        switch engine {
        case .json:
            backend = try .json(DocumentStore(
                at: url ?? DocumentStore<Value>.defaultURL, maximumLiveDocuments: maximumLiveDocuments,
                indexes: indexes, encryption: encryption, protection: fileProtection
            ))
        case .protobuf:
            backend = try .protobuf(ProtobufDocumentStore(
                at: url ?? ProtobufDocumentStore<Value>.defaultURL, maximumLiveDocuments: maximumLiveDocuments,
                indexes: indexes, encryption: encryption, protection: fileProtection
            ))
        }
    }

    @discardableResult
    public func put(_ value: Value, id: String) async throws -> WriteReceipt {
        switch backend {
        case let .json(store): try await store.put(value, id: id)
        case let .protobuf(store): try await store.put(value, id: id)
        }
    }

    @discardableResult
    public func insert(_ entries: [(id: String, value: Value)]) async throws -> [WriteReceipt] {
        switch backend {
        case let .json(store): try await store.insert(entries)
        case let .protobuf(store): try await store.insert(entries)
        }
    }

    public func get(id: String) async throws -> Value? {
        switch backend {
        case let .json(store): try await store.get(id: id)
        case let .protobuf(store): try await store.get(id: id)
        }
    }

    public var count: Int {
        get async {
            switch backend {
            case let .json(store): await store.count
            case let .protobuf(store): await store.count
            }
        }
    }

    public var currentRevision: UInt64 {
        get async {
            switch backend {
            case let .json(store): await store.currentRevision
            case let .protobuf(store): await store.currentRevision
            }
        }
    }

    public var oldestAvailableRevision: UInt64 {
        get async {
            switch backend {
            case let .json(store): await store.oldestAvailableRevision
            case let .protobuf(store): await store.oldestAvailableRevision
            }
        }
    }

    public func compact(through acknowledgedRevision: UInt64) async throws {
        switch backend {
        case let .json(store): try await store.compact(through: acknowledgedRevision)
        case let .protobuf(store): try await store.compact(through: acknowledgedRevision)
        }
    }

    public func backup(to destination: URL) async throws {
        switch backend {
        case let .json(store): try await store.backup(to: destination)
        case let .protobuf(store): try await store.backup(to: destination)
        }
    }

    public static func restore(
        from backup: URL, engine: NoDataEngine = .json, at destination: URL? = nil,
        encryption: NoDataEncryption? = nil, fileProtection: FileProtectionType? = nil
    ) throws {
        let path: URL = switch engine {
        case .json: destination ?? DocumentStore<Value>.defaultURL
        case .protobuf: destination ?? ProtobufDocumentStore<Value>.defaultURL
        }
        try JournalBackup.restore(from: backup, to: path, protection: fileProtection) { temporary in
            switch engine {
            case .json: _ = try DocumentStore<Value>(at: temporary, hintThreshold: nil, encryption: encryption)
            case .protobuf: _ = try ProtobufDocumentStore<Value>(at: temporary, hintThreshold: nil, encryption: encryption)
            }
        }
    }

    public func all() async throws -> [Value] {
        switch backend {
        case let .json(store): try await store.all()
        case let .protobuf(store): try await store.all()
        }
    }

    /// Returns documents whose declared index key equals `key`, in ID order.
    /// The first call builds the index with one full scan; later writes keep it current.
    public func query(
        index name: String, equals key: some Hashable & Sendable
    ) async throws -> [(id: String, value: Value)] {
        let matches = switch backend {
        case let .json(store): try await store.query(index: name, equals: IndexKey(key))
        case let .protobuf(store): try await store.query(index: name, equals: IndexKey(key))
        }
        return matches.sorted { $0.id < $1.id }
    }

    public func query(where predicate: @escaping @Sendable (Value) -> Bool) async throws -> [(id: String, value: Value)] {
        switch backend {
        case let .json(store): try await store.query(where: predicate)
        case let .protobuf(store): try await store.query(where: predicate)
        }
    }

    /// Uses a key-path index when the predicate's top-level `&&` chain has `property == constant`
    /// or `array.contains(constant)` on an indexed property; otherwise scans every document.
    public func query(_ predicate: Predicate<Value>) async throws -> [(id: String, value: Value)] {
        switch backend {
        case let .json(store): try await store.query(predicate)
        case let .protobuf(store): try await store.query(predicate)
        }
    }

    @discardableResult
    public func forEach(
        where predicate: @Sendable (Value) -> Bool,
        visit: @Sendable (String, Value) throws -> Void
    ) async throws -> Int {
        switch backend {
        case let .json(store): try await store.forEach(where: predicate, visit: visit)
        case let .protobuf(store): try await store.forEach(where: predicate, visit: visit)
        }
    }

    @discardableResult
    public func update(id: String, mutate: @Sendable (inout Value) -> Void) async throws -> Value {
        switch backend {
        case let .json(store): try await store.update(id: id, mutate: mutate)
        case let .protobuf(store): try await store.update(id: id, mutate: mutate)
        }
    }

    @discardableResult
    public func update(ids: [String], mutate: @Sendable (inout Value) -> Void) async throws -> [Value] {
        switch backend {
        case let .json(store): try await store.update(ids: ids, mutate: mutate)
        case let .protobuf(store): try await store.update(ids: ids, mutate: mutate)
        }
    }

    @discardableResult
    public func delete(id: String) async throws -> Bool {
        switch backend {
        case let .json(store): try await store.delete(id: id)
        case let .protobuf(store): try await store.delete(id: id)
        }
    }

    @discardableResult
    public func delete(ids: [String]) async throws -> Int {
        switch backend {
        case let .json(store): try await store.delete(ids: ids)
        case let .protobuf(store): try await store.delete(ids: ids)
        }
    }

    @discardableResult
    public func deleteAll() async throws -> Int {
        switch backend {
        case let .json(store): try await store.deleteAll()
        case let .protobuf(store): try await store.deleteAll()
        }
    }

    /// Commits every put and delete in `body` as one journal record, or none if `body` throws.
    @discardableResult
    public func transaction(
        _ body: @Sendable (inout NoDataTransaction<Value>) throws -> Void
    ) async throws -> [WriteReceipt] {
        switch backend {
        case let .json(store): try await store.transaction(body)
        case let .protobuf(store): try await store.transaction(body)
        }
    }

    public func revision(of id: String) async -> UInt64? {
        switch backend {
        case let .json(store): await store.revision(of: id)
        case let .protobuf(store): await store.revision(of: id)
        }
    }

    /// Writes only if the document is still at `expected`; `0` requires the document to be absent.
    @discardableResult
    public func put(_ value: Value, id: String, ifRevision expected: UInt64) async throws -> WriteReceipt {
        let receipts = try await transaction { transaction in
            try transaction.expect(id: id, revision: expected)
            try transaction.put(value, id: id)
        }
        return receipts[0]
    }

    @discardableResult
    public func delete(id: String, ifRevision expected: UInt64) async throws -> Bool {
        let receipts = try await transaction { transaction in
            try transaction.expect(id: id, revision: expected)
            try transaction.delete(id: id)
        }
        return !receipts.isEmpty
    }

    public func changes(after revision: UInt64, limit: Int = 256) async throws -> [NoDataChange<Value>] {
        guard limit > 0 else { throw NoDataError.invalidPageSize }
        switch backend {
        case let .json(store):
            return try await store.changes(after: revision, limit: limit).map { try Self.decode($0) }
        case let .protobuf(store):
            return try await store.changes(after: revision, limit: limit).map { try Self.decode($0) }
        }
    }

    public func observe() async -> AsyncThrowingStream<NoDataChange<Value>, Error> {
        switch backend {
        case let .json(store):
            await store.observe()
        case let .protobuf(store):
            await store.observe()
        }
    }

    public func observe(after revision: UInt64) async throws -> AsyncThrowingStream<NoDataChange<Value>, Error> {
        switch backend {
        case let .json(store): try await store.observe(after: revision)
        case let .protobuf(store): try await store.observe(after: revision)
        }
    }

    @discardableResult
    public func forEachChange(
        after revision: UInt64,
        visit: @Sendable (NoDataChange<Value>) throws -> Void
    ) async throws -> Int {
        switch backend {
        case let .json(store):
            try await store.forEachChange(after: revision) { change in
                try visit(Self.decode(change))
            }
        case let .protobuf(store):
            try await store.forEachChange(after: revision) { change in
                try visit(Self.decode(change))
            }
        }
    }

    private static func decode(_ change: Change) throws -> NoDataChange<Value> {
        let value: Value? = if let fields = change.fields {
            try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(fields))
        } else {
            nil
        }
        return NoDataChange(id: change.id, revision: change.revision, value: value)
    }

    private static func decode(_ change: ProtobufChange) throws -> NoDataChange<Value> {
        try NoDataChange(id: change.id, revision: change.revision, value: change.decode(as: Value.self))
    }
}

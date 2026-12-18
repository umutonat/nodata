import Foundation

public actor NoData<Value: Codable & Sendable> {
    let backend: NoDataBackend<Value>
    /// False until unique indexes are built, which every write needs to check them.
    private var writesPrepared: Bool
    private let compaction: NoDataCompaction
    private var writesSinceCompactionCheck = 0

    /// `fileProtection` applies on iOS and watchOS; it is ignored on macOS. `compression` applies to protobuf
    /// stores, which can read compressed and uncompressed documents regardless of the current setting.
    public init(
        _ engine: NoDataEngine = .json, at url: URL? = nil, maximumLiveDocuments: Int? = nil,
        indexes: [NoDataIndex<Value>] = [], encryption: NoDataEncryption? = nil,
        fileProtection: FileProtectionType? = nil, durability: NoDataDurability = .standard,
        compaction: NoDataCompaction = .manual, compression: NoDataCompression = .none
    ) throws {
        if let maximumLiveDocuments, maximumLiveDocuments < 1 {
            throw NoDataError.invalidCapacity
        }
        if case let .automatic(ratio, _) = compaction, !(ratio > 0 && ratio < 1) {
            throw NoDataError.invalidCapacity
        }
        self.compaction = compaction
        writesPrepared = !indexes.contains(where: \.unique)
        switch engine {
        case .json:
            backend = try .json(DocumentStore(
                at: url ?? DocumentStore<Value>.defaultURL, maximumLiveDocuments: maximumLiveDocuments,
                indexes: indexes, encryption: encryption, protection: fileProtection, durability: durability
            ))
        case .protobuf:
            backend = try .protobuf(ProtobufDocumentStore(
                at: url ?? ProtobufDocumentStore<Value>.defaultURL, maximumLiveDocuments: maximumLiveDocuments,
                indexes: indexes, encryption: encryption, protection: fileProtection, durability: durability,
                compression: compression
            ))
        }
    }

    private func prepareWrites() async throws {
        if compaction != .manual {
            writesSinceCompactionCheck += 1
            if writesSinceCompactionCheck >= 256 {
                writesSinceCompactionCheck = 0
                switch backend {
                case let .json(store): try await store.compactIfWasteful(compaction)
                case let .protobuf(store): try await store.compactIfWasteful(compaction)
                }
            }
        }
        guard !writesPrepared else { return }
        switch backend {
        case let .json(store): try await store.prepareForWrites()
        case let .protobuf(store): try await store.prepareForWrites()
        }
        writesPrepared = true
    }

    @discardableResult
    public func put(_ value: Value, id: String) async throws -> WriteReceipt {
        try await prepareWrites()
        return switch backend {
        case let .json(store): try await store.put(value, id: id)
        case let .protobuf(store): try await store.put(value, id: id)
        }
    }

    @discardableResult
    public func insert(_ entries: [(id: String, value: Value)]) async throws -> [WriteReceipt] {
        try await prepareWrites()
        return switch backend {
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

    /// Returns documents whose index key falls in `range`, ordered by key and then by ID.
    /// `offset` skips that many results before `limit` applies; keys of another type never match.
    public func query(
        index name: String, in range: some RangeExpression<some Comparable & Hashable & Sendable>, order: SortOrder = .forward,
        limit: Int? = nil, offset: Int = 0
    ) async throws -> [(id: String, value: Value)] {
        try await query(index: name, range: IndexRange(range), order: order, limit: limit, offset: offset)
    }

    /// Returns every document that has a key in the index, ordered by key and then by ID.
    public func query(
        index name: String, order: SortOrder = .forward, limit: Int? = nil, offset: Int = 0
    ) async throws -> [(id: String, value: Value)] {
        try await query(index: name, range: .all, order: order, limit: limit, offset: offset)
    }

    private func query(
        index name: String, range: IndexRange, order: SortOrder, limit: Int?, offset: Int
    ) async throws -> [(id: String, value: Value)] {
        guard offset >= 0, (limit ?? 0) >= 0 else { throw NoDataError.invalidQuery }
        let descending = order == .reverse
        return switch backend {
        case let .json(store):
            try await store.query(index: name, range: range, descending: descending, limit: limit, offset: offset)
        case let .protobuf(store):
            try await store.query(index: name, range: range, descending: descending, limit: limit, offset: offset)
        }
    }

    /// Counts documents with `key` without reading them.
    public func count(index name: String, equals key: some Hashable & Sendable) async throws -> Int {
        switch backend {
        case let .json(store): try await store.count(index: name, equals: IndexKey(key), range: .all)
        case let .protobuf(store): try await store.count(index: name, equals: IndexKey(key), range: .all)
        }
    }

    /// Counts documents whose key falls in `range` without reading them.
    public func count(
        index name: String, in range: some RangeExpression<some Comparable & Hashable & Sendable>
    ) async throws -> Int {
        let range = try IndexRange(range)
        return switch backend {
        case let .json(store): try await store.count(index: name, equals: nil, range: range)
        case let .protobuf(store): try await store.count(index: name, equals: nil, range: range)
        }
    }

    /// Returns documents containing every word of `text` in a `words` index, in ID order.
    /// With `prefix`, the last word also matches longer words it begins, for search-as-you-type.
    public func search(
        index name: String, matching text: String, prefix: Bool = false
    ) async throws -> [(id: String, value: Value)] {
        let words = WordTokenizer.words(in: text).map { IndexKey($0) }
        guard !words.isEmpty else { return [] }
        return switch backend {
        case let .json(store): try await store.search(index: name, words: words, prefix: prefix)
        case let .protobuf(store): try await store.search(index: name, words: words, prefix: prefix)
        }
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
        try await prepareWrites()
        return switch backend {
        case let .json(store): try await store.update(id: id, mutate: mutate)
        case let .protobuf(store): try await store.update(id: id, mutate: mutate)
        }
    }

    @discardableResult
    public func update(ids: [String], mutate: @Sendable (inout Value) -> Void) async throws -> [Value] {
        try await prepareWrites()
        return switch backend {
        case let .json(store): try await store.update(ids: ids, mutate: mutate)
        case let .protobuf(store): try await store.update(ids: ids, mutate: mutate)
        }
    }

    @discardableResult
    public func delete(id: String) async throws -> Bool {
        try await prepareWrites()
        return switch backend {
        case let .json(store): try await store.delete(id: id)
        case let .protobuf(store): try await store.delete(id: id)
        }
    }

    @discardableResult
    public func delete(ids: [String]) async throws -> Int {
        try await prepareWrites()
        return switch backend {
        case let .json(store): try await store.delete(ids: ids)
        case let .protobuf(store): try await store.delete(ids: ids)
        }
    }

    @discardableResult
    public func deleteAll() async throws -> Int {
        try await prepareWrites()
        return switch backend {
        case let .json(store): try await store.deleteAll()
        case let .protobuf(store): try await store.deleteAll()
        }
    }

    /// Commits every put and delete in `body` as one journal record, or none if `body` throws.
    @discardableResult
    public func transaction(
        _ body: @Sendable (inout NoDataTransaction<Value>) throws -> Void
    ) async throws -> [WriteReceipt] {
        try await prepareWrites()
        return switch backend {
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

    /// Live results: yields the matching documents in ID order now, then again after each commit that changes them.
    /// Recovers from observer overflow by re-reading. Like `observe()`, an active stream blocks compaction.
    public nonisolated func results(
        where predicate: @escaping @Sendable (Value) -> Bool
    ) -> AsyncThrowingStream<[NoDataDocument<Value>], Error> {
        liveResults(initial: { try await $0.query(where: predicate) }, matches: predicate)
    }

    /// Live results for a `#Predicate`; the initial read uses a matching index when one exists.
    public nonisolated func results(_ predicate: Predicate<Value>) -> AsyncThrowingStream<[NoDataDocument<Value>], Error> {
        liveResults(initial: { try await $0.query(predicate) }, matches: { (try? predicate.evaluate($0)) ?? false })
    }

    private nonisolated func liveResults(
        initial: @escaping @Sendable (NoData) async throws -> [(id: String, value: Value)],
        matches: @escaping @Sendable (Value) -> Bool
    ) -> AsyncThrowingStream<[NoDataDocument<Value>], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.feed(continuation, initial: initial, matches: matches)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func feed(
        _ continuation: AsyncThrowingStream<[NoDataDocument<Value>], Error>.Continuation,
        initial: @Sendable (NoData) async throws -> [(id: String, value: Value)],
        matches: @Sendable (Value) -> Bool
    ) async throws {
        // Kept sorted by ID, so a change costs a binary search and one insert or removal, not a full re-sort.
        var sorted: [NoDataDocument<Value>] = []
        func place(_ id: String, _ value: Value?) -> Bool {
            var (low, high) = (0, sorted.count)
            while low < high {
                let middle = (low + high) / 2
                if sorted[middle].id < id { low = middle + 1 } else { high = middle }
            }
            let present = low < sorted.count && sorted[low].id == id
            switch (present, value) {
            case (false, nil): return false
            case let (false, value?): sorted.insert(NoDataDocument(id: id, value: value), at: low)
            case (true, nil): sorted.remove(at: low)
            case let (true, value?): sorted[low] = NoDataDocument(id: id, value: value)
            }
            return true
        }
        while !Task.isCancelled {
            let start = await currentRevision
            sorted = try await initial(self).map { NoDataDocument(id: $0.id, value: $0.value) }
            // Changes after `start` are replayed; publishing waits until they reach the state the read saw.
            var target = await currentRevision
            let changes = try await observe(after: start)
            var changed = true
            if target == start {
                continuation.yield(sorted)
                changed = false
            }
            do {
                for try await change in changes {
                    // Writes to documents that neither matched before nor match now leave the results unchanged.
                    changed = place(change.id, change.value.flatMap { matches($0) ? $0 : nil }) || changed
                    guard change.revision >= target else { continue }
                    // Publish once per commit burst rather than once per document in a large batch.
                    target = await max(target, currentRevision)
                    if change.revision >= target, changed {
                        continuation.yield(sorted)
                        changed = false
                    }
                }
                return
            } catch NoDataError.observerOverflow {
                continue
            }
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

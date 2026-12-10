import Foundation

public extension NoData {
    /// Every live document ID, sorted.
    func ids() async throws -> [String] {
        switch backend {
        case let .json(store): try await store.ids()
        case let .protobuf(store): try await store.ids()
        }
    }

    /// Reads several documents, in the order of `ids`; missing IDs are skipped.
    func get(ids: [String]) async throws -> [(id: String, value: Value)] {
        switch backend {
        case let .json(store): try await store.documents(ids: ids)
        case let .protobuf(store): try await store.documents(ids: ids)
        }
    }

    /// Inserts or replaces several documents as one journal record.
    @discardableResult
    func put(_ entries: [(id: String, value: Value)]) async throws -> [WriteReceipt] {
        try await transaction { transaction in
            for entry in entries {
                try transaction.put(entry.value, id: entry.id)
            }
        }
    }

    /// Copies every document of another store into this one in bounded batches, converting each with `transform`;
    /// returning `nil` skips a document. Use it to change a stored type, engine, or encryption, or to rename a type
    /// while the old type still exists. History is not copied: documents get new revisions here. Close other
    /// stores on `source` first; the source is left unchanged, so delete it after checking the result.
    @discardableResult
    func migrate<Old: Codable & Sendable>(
        from source: NoData<Old>, batchSize: Int = 1000,
        transform: @Sendable (_ id: String, _ old: Old) throws -> Value?
    ) async throws -> Int {
        guard batchSize > 0 else { throw NoDataError.invalidPageSize }
        let ids = try await source.ids()
        var copied = 0
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            let batch = try await source.get(ids: Array(ids[start ..< min(start + batchSize, ids.count)]))
            let converted = try batch.compactMap { entry in try transform(entry.id, entry.value).map { (id: entry.id, value: $0) } }
            try await put(converted)
            copied += converted.count
        }
        return copied
    }
}

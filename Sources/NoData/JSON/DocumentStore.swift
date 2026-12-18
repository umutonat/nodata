import Foundation

actor DocumentStore<Value: Codable & Sendable> {
    private let url: URL
    private var handle: FileHandle
    private let fileLock: ExclusiveFileLock
    private let collection: String
    private let maximumLiveDocuments: Int?
    private let failure: (@Sendable (JournalFaultPoint) throws -> Void)?
    private let hintThreshold: UInt64?
    private let cipher: JournalCipher
    private let encryption: NoDataEncryption?
    private let protection: FileProtectionType?
    private let durability: NoDataDurability
    private var indexes: SecondaryIndexes<Value>
    /// The journal state a saved `.index` must match; loaded on first index use, then cleared.
    private var savedIndexState: (revision: UInt64, length: UInt64)?
    /// The journal state the `.index` file already describes, so closing without changes skips rewriting it.
    private var indexFileState: (revision: UInt64, length: UInt64)?
    /// For tests: whether the indexes came from the `.index` file rather than a scan.
    private(set) var usedSavedIndex = false
    private var hintedLength: UInt64 = 0
    /// Set last in `init`; a throwing init still runs `deinit`, which must not persist a partial index.
    private var isOpen = false
    private var locations: DocumentTable = [:]
    private var revision: UInt64 = 0
    private var historyFloor: UInt64 = 0
    private var rollbackPending = false
    private var cachedBatch: (offset: UInt64, changes: [Change])?
    /// Last verified (and decrypted) line, so repeated point reads from one batch check and decrypt it once.
    private var cachedPlaintext: (offset: UInt64, payload: Data)?
    private let observers = ChangeObservers<NoDataChange<Value>>()
    private let commits = CommitQueue<PendingCommit<Value>>()

    static var defaultURL: URL {
        StorePaths.defaultURL(for: Value.self, fileName: "store.ndjson")
    }

    init() throws {
        try self.init(at: Self.defaultURL)
    }

    init(
        at url: URL, maximumLiveDocuments: Int? = nil, hintThreshold: UInt64? = 1 << 20,
        indexes: [NoDataIndex<Value>] = [], encryption: NoDataEncryption? = nil,
        protection: FileProtectionType? = nil, durability: NoDataDurability = .standard,
        failure: (@Sendable (JournalFaultPoint) throws -> Void)? = nil
    ) throws {
        self.url = url
        self.maximumLiveDocuments = maximumLiveDocuments
        self.hintThreshold = hintThreshold
        self.indexes = try SecondaryIndexes(indexes)
        self.encryption = encryption
        self.protection = protection
        self.durability = durability
        self.failure = failure
        let collectionName = String(reflecting: Value.self)
        collection = collectionName
        let cipher = JournalCipher(encryption: encryption, collection: collectionName)
        self.cipher = cipher
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let (handle, lock) = try ExclusiveFileLock.open(at: url)
        self.handle = handle
        fileLock = lock
        JournalReplacement.removeAbandoned(for: url)
        try FileProtection.apply(protection, to: url)
        let hint = hintThreshold == nil ? nil : JournalHint.load(
            for: url, from: handle, collection: collectionName, cipher: cipher
        )
        if let hint, let maximumLiveDocuments, hint.state.locations.count > maximumLiveDocuments {
            throw NoDataError.capacityExceeded
        }
        var loadedLocations = hint?.state.locations ?? [:]
        var loadedRevision = hint?.state.revision ?? 0
        var loadedFloor = hint?.state.historyFloor ?? 0
        var snapshotPhase = false
        let validLength = try Self.scan(handle, from: hint?.coveredLength ?? 0) { line, offset in
            let payload = try JournalChecksum.jsonPayload(line)
            let changes: [ChangeHeader]
            let spans: [ElementSpan]?
            if let fast = JSONLineHeaders.parse(payload) {
                try Self.checkEncryption(fast, payload: payload, cipher: cipher)
                changes = fast.map(\.change)
                spans = ElementSpan.list(in: payload, ranges: fast.map(\.range), count: fast.count)
            } else {
                try Self.checkEncryption(payload, cipher: cipher)
                if offset == 0, let checkpoint = try? JSONDecoder().decode(JSONCheckpoint.self, from: payload) {
                    guard checkpoint.kind == "checkpoint" else { throw NoDataError.corruptLog }
                    if let storedCollection = checkpoint.collection, storedCollection != collectionName {
                        throw NoDataError.incompatibleType
                    }
                    loadedRevision = checkpoint.revision
                    loadedFloor = checkpoint.revision
                    snapshotPhase = true
                    return true
                }
                do {
                    changes = try Self.decodeHeaders(payload, cipher: cipher)
                } catch let error as NoDataError where error == .decryptionFailed {
                    throw error
                } catch {
                    throw NoDataError.corruptLog
                }
                spans = ElementSpan.list(in: payload, ranges: Self.elementRanges(payload), count: changes.count)
            }
            guard !changes.isEmpty else { throw NoDataError.corruptLog }
            for (position, change) in changes.enumerated() {
                guard change.collection == collectionName else { throw NoDataError.incompatibleType }
                if snapshotPhase, change.revision <= loadedFloor {
                    guard !change.id.isEmpty, !change.isDelete, loadedLocations[change.id] == nil else {
                        throw NoDataError.corruptLog
                    }
                    if let maximumLiveDocuments, loadedLocations.count >= maximumLiveDocuments {
                        throw NoDataError.capacityExceeded
                    }
                    loadedLocations[change.id] = RecordLocation(
                        offset: offset, length: line.count, position: position, revision: change.revision,
                        element: spans?[position]
                    )
                    continue
                }
                snapshotPhase = false
                guard !change.id.isEmpty, loadedRevision < UInt64.max, change.revision == loadedRevision + 1 else {
                    throw NoDataError.corruptLog
                }
                loadedRevision = change.revision
                if !change.isDelete {
                    if let maximumLiveDocuments, loadedLocations[change.id] == nil,
                       loadedLocations.count >= maximumLiveDocuments
                    {
                        throw NoDataError.capacityExceeded
                    }
                    loadedLocations[change.id] = RecordLocation(
                        offset: offset, length: line.count, position: position, revision: change.revision,
                        element: spans?[position]
                    )
                } else {
                    loadedLocations[change.id] = nil
                }
            }
            return true
        }
        if try validLength != (handle.seekToEnd()) {
            try handle.truncate(atOffset: UInt64(validLength))
        }
        locations = loadedLocations
        revision = loadedRevision
        historyFloor = loadedFloor
        var covered = hint?.coveredLength ?? 0
        if hintThreshold != nil, validLength > covered {
            let state = JournalState(locations: loadedLocations, revision: loadedRevision, historyFloor: loadedFloor)
            covered = Self.storeHint(state, url: url, handle: handle, cipher: cipher, protection: protection) ?? covered
        }
        hintedLength = covered
        commits.reset(durableLength: UInt64(validLength))
        _ = try handle.seekToEnd()
        if hintThreshold != nil, !indexes.isEmpty {
            savedIndexState = (revision: loadedRevision, length: UInt64(validLength))
        }
        isOpen = true
    }

    deinit {
        guard isOpen, hintThreshold != nil, !rollbackPending, !commits.hasPending,
              let length = try? handle.seekToEnd()
        else { return }
        if length > hintedLength {
            let state = JournalState(locations: locations, revision: revision, historyFloor: historyFloor)
            guard Self.storeHint(state, url: url, handle: handle, cipher: cipher, protection: protection) != nil else {
                return
            }
        }
        let fileState = indexFileState
        let currentRevision = revision
        let indexFileCurrent = fileState?.revision == currentRevision && fileState?.length == length
        if indexes.isBuilt, !indexFileCurrent {
            try? IndexSnapshot.write(
                indexes.snapshot(locations), signature: indexes.signature, revision: revision, length: length,
                for: url, cipher: cipher, protection: protection
            )
        }
    }

    /// Returns the covered journal length, or `nil` when the hint could not be written.
    private static func storeHint(
        _ state: JournalState, url: URL, handle: FileHandle, cipher: JournalCipher, protection: FileProtectionType?
    ) -> UInt64? {
        guard let length = try? handle.seekToEnd() else { return nil }
        let hint = JournalHint(collection: String(reflecting: Value.self), coveredLength: length, state: state)
        defer { _ = try? handle.seekToEnd() }
        return (try? hint.write(for: url, from: handle, cipher: cipher, protection: protection)) == nil ? nil : length
    }

    private func refreshHint(force: Bool = false) {
        guard let hintThreshold, !commits.hasPending, let length = try? handle.seekToEnd(),
              force || length - hintedLength >= max(hintThreshold, hintedLength)
        else { return }
        let state = JournalState(locations: locations, revision: revision, historyFloor: historyFloor)
        hintedLength = Self.storeHint(state, url: url, handle: handle, cipher: cipher, protection: protection)
            ?? hintedLength
    }

    /// Waits until every appended record is durable, so reads never observe an unsynced write.
    private func settle() async throws {
        guard let end = commits.lastPendingEnd else { return }
        try await awaitDurable(end)
    }

    private func awaitDurable(_ end: UInt64) async throws {
        let handle = handle
        let failure = failure
        let durability = durability
        try await commits.waitUntilDurable(
            end,
            appendedLength: { try handle.offset() },
            synchronize: { await JournalSync.synchronize(handle, durability: durability, failure: failure) },
            completed: { done in
                for commit in done where self.observers.hasSubscribers {
                    self.observers.publish(commit.changes)
                }
                self.refreshHint()
            },
            failed: { undone, error in self.undo(undone, error: error) }
        )
    }

    /// Restores pre-write state for every unsynced commit, newest first, then truncates their records.
    private func undo(_ commits: [PendingCommit<Value>], error: any Error) -> any Error {
        guard let oldest = commits.first else { return error }
        for commit in commits.reversed() {
            indexes.revert(commit.indexUpdates, previous: commit.previousLocations, to: &locations)
            revision = commit.previousRevision
        }
        do {
            try rollBack(to: oldest.offset)
        } catch {
            return error
        }
        return error
    }

    private func stage(
        offset: UInt64, end: UInt64, applying changes: [(id: String, location: RecordLocation?)],
        revision next: UInt64, indexUpdates: [SecondaryIndexes<Value>.Update], published: [NoDataChange<Value>]
    ) {
        let previous = changes.map { (id: $0.id, location: locations[$0.id]) }
        let commit = PendingCommit(
            offset: offset, previousRevision: revision, previousLocations: previous,
            indexUpdates: indexUpdates, changes: published
        )
        indexes.apply(indexUpdates, locations: changes, to: &locations)
        revision = next
        commits.add(commit, end: end)
    }

    @discardableResult
    func put(_ value: Value, id: String) async throws -> WriteReceipt {
        try await putValue(value, id: id)
    }

    /// Encodes the typed value straight into the journal record, avoiding the generic-fields round trip.
    private func putValue(_ value: Value, id: String) async throws -> WriteReceipt {
        guard !id.isEmpty else { throw NoDataError.invalidIdentifier }
        guard !rollbackPending else { throw NoDataError.rollbackFailed }
        if let maximumLiveDocuments, locations[id] == nil, locations.count >= maximumLiveDocuments {
            throw NoDataError.capacityExceeded
        }
        guard revision < UInt64.max else { throw NoDataError.revisionExhausted }
        let next = revision + 1
        let encoded = try JSONEncoder().encode(StoredChange(revision: next, collection: collection, id: id, fields: value))
        guard try JSONDecoder().decode(ChangeHeader.self, from: encoded).isDelete == false else {
            throw NoDataError.invalidDocument
        }
        let pendingIndex = try indexes.updates(ids: [id], values: [value], table: locations)
        let (offset, length, end) = try append(Self.sealPayload(encoded, cipher: cipher))
        stage(
            offset: offset, end: end,
            applying: [(id: id, location: RecordLocation(offset: offset, length: length, position: 0, revision: next))],
            revision: next, indexUpdates: pendingIndex,
            published: observers.hasSubscribers ? [NoDataChange(id: id, revision: next, value: value)] : []
        )
        try await awaitDurable(end)
        return WriteReceipt(id: id, revision: next)
    }

    @discardableResult
    func put(fields: [String: JSONValue], id: String) async throws -> Document {
        try await putFields(fields, id: id)
    }

    @discardableResult
    func insert(_ entries: [(id: String, value: Value)]) async throws -> [WriteReceipt] {
        guard !entries.isEmpty else { return [] }
        let ids = entries.map(\.id)
        try validateIDs(ids)
        guard ids.allSatisfy({ locations[$0] == nil }) else { throw NoDataError.documentAlreadyExists }
        // Values encode on worker tasks; revisions are assigned after, since encoding may suspend.
        let parts = try await ParallelMap.map(entries) { entry in
            let encoder = JSONEncoder()
            return try (id: encoder.encode(entry.id), fields: encoder.encode(entry.value))
        }
        guard ids.allSatisfy({ locations[$0] == nil }) else { throw NoDataError.documentAlreadyExists }
        if let maximumLiveDocuments, entries.count > maximumLiveDocuments - locations.count {
            throw NoDataError.capacityExceeded
        }
        guard UInt64(entries.count) <= UInt64.max - revision else { throw NoDataError.revisionExhausted }
        let encoded = try Self.storedChanges(parts, firstRevision: revision + 1, collection: collection)
        let fast = JSONLineHeaders.parse(encoded)
        let headers = try fast?.map(\.change) ?? JSONDecoder().decode([ChangeHeader].self, from: encoded)
        guard headers.count == entries.count, headers.allSatisfy({ !$0.isDelete }) else {
            throw NoDataError.invalidDocument
        }
        var observedChanges: [NoDataChange<Value>] = []
        if observers.hasSubscribers {
            observedChanges = try JSONDecoder().decode([Change].self, from: encoded).map { change in
                try NoDataChange(id: change.id, revision: change.revision, value: change.fields.map { try decode($0) })
            }
        }
        let pendingIndex = try indexes.updates(ids: ids, values: entries.map(\.value), table: locations)
        let onDisk = try Self.sealPayload(encoded, cipher: cipher)
        let (offset, length, end) = try append(onDisk)
        let ranges = cipher.isEncrypted ? Self.elementRanges(onDisk) : fast?.map(\.range) ?? Self.elementRanges(onDisk)
        let spans = ElementSpan.list(in: onDisk, ranges: ranges, count: headers.count)
        stage(
            offset: offset, end: end,
            applying: headers.enumerated().map { position, header in
                (id: header.id, location: RecordLocation(
                    offset: offset, length: length, position: position, revision: header.revision,
                    element: spans?[position]
                ))
            },
            revision: headers[headers.count - 1].revision, indexUpdates: pendingIndex, published: observedChanges
        )
        try await awaitDurable(end)
        return headers.map { WriteReceipt(id: $0.id, revision: $0.revision) }
    }

    /// Builds the JSON `JSONEncoder` writes for `[StoredChange]` (up to key order), from separately encoded IDs and values.
    static func storedChanges(
        _ parts: [(id: Data, fields: Data)], firstRevision: UInt64, collection: String
    ) throws -> Data {
        let collectionJSON = try JSONEncoder().encode(collection)
        var encoded = Data("[".utf8)
        encoded.reserveCapacity(parts.reduce(2) { $0 + $1.id.count + $1.fields.count + collectionJSON.count + 64 })
        for (index, part) in parts.enumerated() {
            if index > 0 {
                encoded.append(UInt8(ascii: ","))
            }
            encoded.append(contentsOf: "{\"revision\":\(firstRevision + UInt64(index)),\"collection\":".utf8)
            encoded.append(collectionJSON)
            encoded.append(contentsOf: ",\"id\":".utf8)
            encoded.append(part.id)
            encoded.append(contentsOf: ",\"fields\":".utf8)
            encoded.append(part.fields)
            encoded.append(UInt8(ascii: "}"))
        }
        encoded.append(UInt8(ascii: "]"))
        return encoded
    }

    private func putFields(_ fields: [String: JSONValue], id: String) async throws -> Document {
        let change = try await appendSingle(fields: fields, id: id)
        return Document(collection: collection, id: id, revision: change.revision, fields: fields)
    }

    func get(id: String) async throws -> Value? {
        try await settle()
        return try committedValue(id: id)
    }

    /// Reads the current in-memory view; callers must have settled pending commits first.
    private func committedValue(id: String) throws -> Value? {
        guard let location = locations[id] else { return nil }
        if let span = location.element, cachedBatch?.offset != location.offset {
            return try Self.elementValue(
                readElement(span, at: location), id: id, revision: location.revision, collection: collection, cipher: cipher
            )
        }
        guard let document = try committedDocument(id: id) else { return nil }
        return try decode(document.fields)
    }

    /// Decodes one verified element (sealed for encrypted stores) into a value, checking it is the expected change.
    private static func elementValue(
        _ element: Data, id: String, revision: UInt64, collection: String, cipher: JournalCipher
    ) throws -> Value {
        if cipher.isEncrypted {
            let sealed = try JSONDecoder().decode(SealedChange.self, from: element)
            guard sealed.id == id, sealed.revision == revision, sealed.collection == collection,
                  let base64 = sealed.sealed, let box = Data(base64Encoded: base64)
            else { throw NoDataError.corruptLog }
            let document = try cipher.openElement(box, id: id, revision: revision)
            if let direct = try? JSONDirectDecoder.decode(Value.self, from: document) {
                return direct
            }
            do {
                return try JSONDecoder().decode(Value.self, from: document)
            } catch {
                return try JSONDecoder().decode(
                    Value.self, from: JSONEncoder().encode(JSONDecoder().decode([String: JSONValue].self, from: document))
                )
            }
        }
        let change: TypedChange<Value>
        do {
            if let direct = try? JSONDirectDecoder.changes(Value.self, from: element), direct.count == 1 {
                change = direct[0]
            } else {
                change = try JSONDecoder().decode(TypedChange<Value>.self, from: element)
            }
        } catch {
            // Fallback when stored fields no longer decode directly as `Value`, matching the generic-fields path.
            let change = try JSONDecoder().decode(Change.self, from: element)
            guard change.id == id, change.revision == revision, change.collection == collection,
                  let fields = change.fields
            else { throw NoDataError.corruptLog }
            return try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(fields))
        }
        guard change.id == id, change.revision == revision, change.collection == collection, let value = change.fields
        else { throw NoDataError.corruptLog }
        return value
    }

    /// Reads candidate documents in file order, filtering them on worker tasks; few candidates use point reads.
    private func values(
        of ids: [String], matching filter: @escaping @Sendable (Value) throws -> Bool
    ) async throws -> [(id: String, value: Value)] {
        guard ids.count > CandidateReads.serialLimit else {
            return try ids.sorted().compactMap { id in
                guard let value = try committedValue(id: id), try filter(value) else { return nil }
                return (id: id, value: value)
            }
        }
        let collection = collection
        let cipher = cipher
        return try await CandidateReads.collect(
            ids.compactMap { id in locations[id].map { (id: id, location: $0) } }, from: url,
            readRecord: { try Self.readStored(at: $0, from: $1) }
        ) { entries, bytes, whole, _ in
            if whole {
                return try Self.matchBatch(
                    Self.openPayload(bytes[0], cipher: cipher), entries: entries, collection: collection
                ) { try filter($1) ? $1 : nil }.map { (id: $0.id, value: $0.result) }
            }
            return try zip(entries, bytes).compactMap { entry, element in
                let value = try Self.elementValue(
                    element, id: entry.id, revision: entry.location.revision, collection: collection, cipher: cipher
                )
                return try filter(value) ? (id: entry.id, value: value) : nil
            }
        }
    }

    private static func elementRanges(_ payload: Data) -> [Range<Int>]? {
        payload.withUnsafeBytes { JSONElementSpans.of($0) }
    }

    /// Returns one element's verified on-disk bytes, from the cached line or straight from disk.
    private func readElement(_ element: ElementSpan, at location: RecordLocation) throws -> Data {
        let bytes: Data
        if let cachedPlaintext, cachedPlaintext.offset == location.offset {
            let payload = cachedPlaintext.payload
            guard element.range.upperBound <= payload.count else { throw NoDataError.corruptLog }
            bytes = payload[payload.startIndex + element.range.lowerBound ..< payload.startIndex + element.range.upperBound]
        } else {
            guard element.range.upperBound <= location.length else { throw NoDataError.corruptLog }
            _ = try handle.seek(toOffset: location.offset + UInt64(element.range.lowerBound))
            bytes = try handle.read(upToCount: element.range.count) ?? Data()
        }
        guard bytes.count == element.range.count, JournalChecksum.value(of: bytes) == element.checksum else {
            throw NoDataError.corruptLog
        }
        return bytes
    }

    func document(id: String) async throws -> Document? {
        try await settle()
        return try committedDocument(id: id)
    }

    private func committedDocument(id: String) throws -> Document? {
        guard let location = locations[id] else { return nil }
        if let span = location.element, cachedBatch?.offset != location.offset {
            let change = try JSONDecoder().decode(
                Change.self, from: Self.openElement(readElement(span, at: location), cipher: cipher)
            )
            guard change.id == id, change.revision == location.revision, let fields = change.fields else {
                throw NoDataError.corruptLog
            }
            return Document(collection: collection, id: id, revision: location.revision, fields: fields)
        }
        let changes = try readChanges(at: location)
        guard changes.indices.contains(location.position) else { throw NoDataError.corruptLog }
        let change = changes[location.position]
        guard change.id == id, change.revision == location.revision, let fields = change.fields else {
            throw NoDataError.corruptLog
        }
        return Document(collection: collection, id: id, revision: location.revision, fields: fields)
    }

    var count: Int {
        get async {
            try? await settle()
            return locations.count
        }
    }

    var currentRevision: UInt64 {
        get async {
            try? await settle()
            return revision
        }
    }

    var oldestAvailableRevision: UInt64 {
        historyFloor
    }

    func revision(of id: String) async -> UInt64? {
        try? await settle()
        return locations[id]?.revision
    }

    func backup(to destination: URL) async throws {
        try await settle()
        guard !rollbackPending else { throw NoDataError.rollbackFailed }
        try handle.synchronize()
        try JournalBackup.create(from: url, to: destination, protection: protection) { temporary in
            _ = try DocumentStore<Value>(
                at: temporary, maximumLiveDocuments: maximumLiveDocuments, hintThreshold: nil, encryption: encryption
            )
        }
    }

    func all() async throws -> [Value] {
        try await query { _ in true }.map(\.value)
    }

    func query(index name: String, equals key: IndexKey) async throws -> [(id: String, value: Value)] {
        guard indexes.contains(name) else { throw NoDataError.unknownIndex }
        try await buildIndexesIfNeeded()
        try await settle()
        return try await values(of: indexes.ids(in: name, matching: key, table: locations)) { _ in true }
    }

    func query(_ predicate: Predicate<Value>) async throws -> [(id: String, value: Value)] {
        if let plan = PredicatePlanner.plan(for: predicate), indexes.covers(plan) {
            try await buildIndexesIfNeeded()
            try await settle()
            if let candidates = indexes.candidates(for: plan, table: locations) {
                return try await values(of: Array(candidates)) { try predicate.evaluate($0) }
            }
        }
        return try await query { (try? predicate.evaluate($0)) ?? false }
    }

    /// Builds from a full scan, retrying if a write lands during the scan so no write is missed.
    private func buildIndexesIfNeeded() async throws {
        if let saved = savedIndexState {
            savedIndexState = nil
            if saved.revision == revision, !commits.hasPending, let contents = IndexSnapshot.load(
                for: url, signature: indexes.signature, revision: saved.revision, length: saved.length, cipher: cipher
            ), indexes.install(keys: contents.keys, documents: contents.documents, table: locations) {
                indexFileState = saved
                usedSavedIndex = true
            }
        }
        while !indexes.isBuilt {
            try await settle()
            let start = revision
            let extract = indexes.extractor
            let entries = try await Signposts.interval("Index build") {
                try await scan { _, value in extract(value) }.map { (id: $0.id, keys: $0.result) }
            }
            if !indexes.isBuilt, !commits.hasPending, revision == start {
                indexes.install(entries, table: locations)
            }
        }
    }

    /// Unique indexes must exist before writes so each write can be checked.
    func prepareForWrites() async throws {
        if indexes.needsBuildBeforeWrites {
            try await buildIndexesIfNeeded()
        }
    }

    func query(
        index name: String, range: IndexRange, descending: Bool, limit: Int?, offset: Int
    ) async throws -> [(id: String, value: Value)] {
        guard indexes.contains(name) else { throw NoDataError.unknownIndex }
        try await buildIndexesIfNeeded()
        try await settle()
        let ids = try indexes.ids(
            in: name, range: range, descending: descending, limit: limit.map { $0 + offset }, table: locations
        )
        .dropFirst(offset)
        return try await CandidateReads.ordered(values(of: Array(ids)) { _ in true }, as: ids)
    }

    func count(index name: String, equals key: IndexKey?, range: IndexRange) async throws -> Int {
        guard indexes.contains(name) else { throw NoDataError.unknownIndex }
        try await buildIndexesIfNeeded()
        try await settle()
        if let key {
            return try indexes.count(in: name, matching: key)
        }
        return try indexes.count(in: name, range: range)
    }

    func ids() async throws -> [String] {
        try await settle()
        return locations.keys.sorted()
    }

    func documents(ids: [String]) async throws -> [(id: String, value: Value)] {
        try await settle()
        return try await CandidateReads.ordered(values(of: ids) { _ in true }, as: ids)
    }

    func search(index name: String, words: [IndexKey], prefix: Bool) async throws -> [(id: String, value: Value)] {
        guard indexes.contains(name) else { throw NoDataError.unknownIndex }
        try await buildIndexesIfNeeded()
        try await settle()
        return try await values(
            of: indexes.ids(in: name, allOf: words, lastIsPrefix: prefix, table: locations)
        ) { _ in true }
    }

    func allDocuments() async throws -> [Document] {
        try await settle()
        var documents: [Document] = []
        try visitDocuments { documents.append($0) }
        return documents.sorted { $0.id < $1.id }
    }

    func query(where predicate: @escaping @Sendable (Value) -> Bool) async throws -> [(id: String, value: Value)] {
        try await scan { predicate($1) ? $1 : nil }.sorted { $0.id < $1.id }.map { (id: $0.id, value: $0.result) }
    }

    /// Decodes every live document on worker tasks and keeps the non-`nil` results, in no particular order.
    private func scan<Result: Sendable>(
        _ transform: @escaping @Sendable (String, Value) throws -> Result?
    ) async throws -> [(id: String, result: Result)] {
        try await settle()
        let ordered = orderedLocations()
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let collectionName = collection
        let cipher = cipher
        let workerCount = CandidateReads.workerCount
        return try await withThrowingTaskGroup(of: [(id: String, result: Result)].self) { group in
            var matches: [(id: String, result: Result)] = []
            var outstanding = 0
            var index = 0
            while index < ordered.count {
                let location = ordered[index].location
                var entries: [(id: String, location: RecordLocation)] = []
                repeat {
                    entries.append(ordered[index])
                    index += 1
                } while index < ordered.count && ordered[index].location.offset == location.offset
                let stored = try Self.readStored(at: location, from: reader)
                group.addTask {
                    try Self.matchBatch(
                        Self.openPayload(stored, cipher: cipher), entries: entries, collection: collectionName,
                        transform: transform
                    )
                }
                outstanding += 1
                if outstanding >= workerCount, let partial = try await group.next() {
                    matches.append(contentsOf: partial)
                    outstanding -= 1
                }
            }
            for try await partial in group {
                matches.append(contentsOf: partial)
            }
            return matches
        }
    }

    @discardableResult
    func forEach(
        where predicate: @Sendable (Value) -> Bool,
        visit: @Sendable (String, Value) throws -> Void
    ) async throws -> Int {
        try await settle()
        var count = 0
        try visitValues { id, value in
            if predicate(value) {
                try visit(id, value)
                count += 1
            }
        }
        return count
    }

    @discardableResult
    func update(id: String, fields: [String: JSONValue]) async throws -> Value {
        try await settle()
        guard let document = try committedDocument(id: id) else { throw NoDataError.documentNotFound }
        guard !fields.isEmpty else { return try decode(document.fields) }
        let merged = document.fields.merging(fields) { _, replacement in replacement }
        guard merged != document.fields else { return try decode(document.fields) }
        let value = try decode(merged)
        _ = try await putFields(merged, id: id)
        return value
    }

    @discardableResult
    func update(id: String, mutate: @Sendable (inout Value) -> Void) async throws -> Value {
        try await settle()
        guard let original = try committedValue(id: id) else { throw NoDataError.documentNotFound }
        var value = original
        mutate(&value)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard try encoder.encode(value) != encoder.encode(original) else { return value }
        _ = try await putValue(value, id: id)
        return value
    }

    @discardableResult
    func update(ids: [String], mutate: @Sendable (inout Value) -> Void) async throws -> [Value] {
        try validateIDs(ids)
        try await settle()
        let prepared = try ids.map { id -> (id: String, value: Value, fields: [String: JSONValue], original: [String: JSONValue]) in
            guard let original = try committedValue(id: id) else { throw NoDataError.documentNotFound }
            var value = original
            mutate(&value)
            let fields = try encodeFields(value)
            return try (id: id, value: decode(fields), fields: fields, original: encodeFields(original))
        }
        let changed = prepared.filter { $0.fields != $0.original }
        _ = try await appendBatch(changed.map { (id: $0.id, fields: $0.fields) })
        return prepared.map(\.value)
    }

    @discardableResult
    func update(ids: [String], fields: [String: JSONValue]) async throws -> [Value] {
        try await update(ids.map { (id: $0, fields: fields) })
    }

    @discardableResult
    func update(_ entries: [(id: String, fields: [String: JSONValue])]) async throws -> [Value] {
        guard !entries.isEmpty else { return [] }
        try validateIDs(entries.map(\.id))
        try await settle()
        let prepared = try entries.map { entry -> (id: String, value: Value, fields: [String: JSONValue], changed: Bool) in
            guard let document = try committedDocument(id: entry.id) else { throw NoDataError.documentNotFound }
            let fields = document.fields.merging(entry.fields) { _, replacement in replacement }
            return try (id: entry.id, value: decode(fields), fields: fields, changed: fields != document.fields)
        }
        let changed = prepared.filter(\.changed)
        _ = try await appendBatch(changed.map { (id: $0.id, fields: $0.fields) })
        return prepared.map(\.value)
    }

    @discardableResult
    func delete(id: String) async throws -> Bool {
        guard locations[id] != nil else { return false }
        _ = try await appendSingle(fields: nil, id: id)
        return true
    }

    @discardableResult
    func delete(ids: [String]) async throws -> Int {
        try validateIDs(ids)
        let existing = ids.filter { locations[$0] != nil }
        _ = try await appendBatch(existing.map { (id: $0, fields: nil) })
        return existing.count
    }

    @discardableResult
    func deleteAll() async throws -> Int {
        try await delete(ids: locations.keys.sorted())
    }

    @discardableResult
    func transaction(
        _ body: @Sendable (inout NoDataTransaction<Value>) throws -> Void
    ) async throws -> [WriteReceipt] {
        try await settle()
        var transaction = NoDataTransaction<Value>(
            currentRevision: revision, read: { try self.committedValue(id: $0) },
            revision: { self.locations[$0]?.revision }
        )
        try body(&transaction)
        var entries: [(id: String, fields: [String: JSONValue]?)] = []
        var liveCount = locations.count
        for write in transaction.writes {
            if let value = write.value {
                if locations[write.id] == nil {
                    liveCount += 1
                }
                try entries.append((id: write.id, fields: encodeFields(value)))
            } else if locations[write.id] != nil {
                liveCount -= 1
                entries.append((id: write.id, fields: nil))
            }
        }
        if let maximumLiveDocuments, liveCount > maximumLiveDocuments {
            throw NoDataError.capacityExceeded
        }
        return try await appendBatch(entries).map { WriteReceipt(id: $0.id, revision: $0.revision) }
    }

    func compact(through acknowledgedRevision: UInt64) async throws {
        try await Signposts.interval("Compact") { try await compactJournal(through: acknowledgedRevision) }
    }

    /// Compacts when the journal is large and mostly overwritten or deleted documents.
    func compactIfWasteful(_ policy: NoDataCompaction) async throws {
        guard case let .automatic(ratio, minimum) = policy, !observers.hasSubscribers, !commits.hasPending,
              let length = try? handle.seekToEnd(), length >= minimum,
              Double(length - min(length, locations.liveBytes)) > Double(length) * ratio
        else { return }
        try await compact(through: revision)
    }

    private func compactJournal(through acknowledgedRevision: UInt64) async throws {
        try await settle()
        guard acknowledgedRevision == revision else { throw NoDataError.unacknowledgedChanges }
        guard !observers.hasSubscribers else { throw NoDataError.compactionBlocked }
        guard revision > historyFloor else {
            do { try JournalReplacement.syncDirectory(at: url) }
            catch { throw NoDataError.durabilityUncertain }
            return
        }

        let pending = try JournalReplacement.prepare(for: url, protection: protection)
        var compactedLocations: DocumentTable = [:]
        var offset: UInt64 = 0
        var directorySynced = true
        do {
            let marker = try JournalChecksum.jsonRecord(Self.sealPayload(JSONEncoder().encode(JSONCheckpoint(
                revision: revision, collection: collection
            )), cipher: cipher))
            try pending.handle.write(contentsOf: marker)
            offset += UInt64(marker.count)

            let ids = locations.keys.sorted()
            for start in stride(from: 0, to: ids.count, by: 1000) {
                var snapshot: [Change] = []
                for id in ids[start ..< min(start + 1000, ids.count)] {
                    guard let document = try committedDocument(id: id) else { throw NoDataError.corruptLog }
                    snapshot.append(Change(
                        revision: document.revision, collection: collection, id: id, fields: document.fields
                    ))
                }
                let encoded = try Self.sealPayload(JSONEncoder().encode(snapshot), cipher: cipher)
                let record = JournalChecksum.jsonRecord(encoded)
                try pending.handle.write(contentsOf: record)
                let spans = ElementSpan.list(in: encoded, ranges: Self.elementRanges(encoded), count: snapshot.count)
                for (position, change) in snapshot.enumerated() {
                    compactedLocations[change.id] = RecordLocation(
                        offset: offset, length: record.count - 1, position: position, revision: change.revision,
                        element: spans?[position]
                    )
                }
                offset += UInt64(record.count)
            }

            let replacement = try JournalReplacement.commit(pending, replacing: url, failure: failure)
            try? handle.close()
            handle = replacement.handle
            locations.relocate(to: compactedLocations)
            cachedBatch = nil
            cachedPlaintext = nil
            historyFloor = revision
            rollbackPending = false
            directorySynced = replacement.directorySynced
            commits.reset(durableLength: offset)
            hintedLength = 0
            refreshHint(force: true)
        } catch {
            JournalReplacement.discard(pending)
            throw error
        }
        if !directorySynced {
            throw NoDataError.durabilityUncertain
        }
    }

    func changes(after revision: UInt64, limit: Int? = nil) async throws -> [Change] {
        try await settle()
        var result: [Change] = []
        _ = try scanChanges(after: revision, limit: limit) { result.append($0) }
        return result
    }

    func observe() async -> AsyncThrowingStream<NoDataChange<Value>, Error> {
        try? await settle()
        return observers.stream()
    }

    func observe(after revision: UInt64) async throws -> AsyncThrowingStream<NoDataChange<Value>, Error> {
        try await settle()
        var history: [NoDataChange<Value>] = []
        _ = try scanChanges(after: revision) { change in
            guard history.count < ChangeObservers<NoDataChange<Value>>.capacity else {
                throw NoDataError.observerOverflow
            }
            try history.append(NoDataChange(
                id: change.id, revision: change.revision,
                value: change.fields.map { try decode($0) }
            ))
        }
        return observers.stream(replaying: history)
    }

    @discardableResult
    func forEachChange(after revision: UInt64, visit: @Sendable (Change) throws -> Void) async throws -> Int {
        try await settle()
        return try scanChanges(after: revision, visit: visit)
    }

    private func scanChanges(after revision: UInt64, limit: Int? = nil, visit: (Change) throws -> Void) throws -> Int {
        guard revision >= historyFloor else { throw NoDataError.historyPruned }
        if let limit, limit < 1 {
            throw NoDataError.invalidPageSize
        }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var count = 0
        _ = try Self.scan(reader) { line, _ in
            let payload = try Self.openPayload(JournalChecksum.jsonPayload(line), cipher: cipher)
            if let checkpoint = try? JSONDecoder().decode(JSONCheckpoint.self, from: payload) {
                guard checkpoint.kind == "checkpoint" else { throw NoDataError.corruptLog }
                if let storedCollection = checkpoint.collection, storedCollection != collection {
                    throw NoDataError.incompatibleType
                }
                return true
            }
            for change in try Self.decodeChanges(payload) where change.revision > revision {
                try visit(change)
                count += 1
                if let limit, count >= limit {
                    return false
                }
            }
            return true
        }
        return count
    }

    private static func scan(
        _ handle: FileHandle, from start: UInt64 = 0, visit: (Data, UInt64) throws -> Bool
    ) throws -> UInt64 {
        _ = try handle.seek(toOffset: start)
        var pending = Data()
        var offset = start
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            var searchFrom = pending.count
            pending.append(chunk)
            var lineStart = 0
            while true {
                let found = pending.withUnsafeBytes { raw -> Int? in
                    guard searchFrom < raw.count,
                          let hit = memchr(raw.baseAddress! + searchFrom, 0x0A, raw.count - searchFrom)
                    else { return nil }
                    return raw.baseAddress!.distance(to: UnsafeRawPointer(hit))
                }
                guard let newline = found else { break }
                guard newline - lineStart < RecordLocation.maximumRecordLength else { throw NoDataError.corruptLog }
                let continueScanning = try visit(pending.subdata(in: lineStart ..< newline), offset)
                offset += UInt64(newline - lineStart + 1)
                if !continueScanning {
                    return offset
                }
                lineStart = newline + 1
                searchFrom = lineStart
            }
            guard pending.count - lineStart < RecordLocation.maximumRecordLength else { throw NoDataError.corruptLog }
            pending = lineStart == 0 ? pending : pending.subdata(in: lineStart ..< pending.count)
        }
        return offset
    }

    private static func decodeChanges(_ data: Data) throws -> [Change] {
        let decoder = JSONDecoder()
        if let change = try? decoder.decode(Change.self, from: data) {
            return [change]
        }
        return try decoder.decode([Change].self, from: data)
    }

    private static func decodeHeaders(_ data: Data, cipher: JournalCipher) throws -> [ChangeHeader] {
        let decoder = JSONDecoder()
        guard cipher.isEncrypted else {
            if let change = try? decoder.decode(ChangeHeader.self, from: data) {
                return [change]
            }
            return try decoder.decode([ChangeHeader].self, from: data)
        }
        let sealed = if let one = try? decoder.decode(SealedChange.self, from: data) {
            [one]
        } else {
            try decoder.decode([SealedChange].self, from: data)
        }
        if let first = sealed.first(where: { $0.sealed != nil }) {
            _ = try openSealed(first, cipher: cipher)
        }
        return try sealed.map { change in
            try decoder.decode(ChangeHeader.self, from: JSONEncoder().encode(ChangeShape(
                revision: change.revision, collection: change.collection, id: change.id,
                fields: change.sealed == nil ? nil : [String: JSONValue]()
            )))
        }
    }

    /// Encrypted lines are sealed changes, which always carry a `sealed` key; plain lines carry `fields` or neither.
    /// Only the first element is inspected, since one record is never mixed.
    private static func checkEncryption(_ payload: Data, cipher: JournalCipher) throws {
        guard payload.first == UInt8(ascii: "{") || payload.first == UInt8(ascii: "[") else {
            throw cipher.isEncrypted ? NoDataError.encryptionMismatch : NoDataError.corruptLog
        }
        guard let first = payload.withUnsafeBytes({ JSONElementSpans.of($0)?.first }) else { return }
        let element = payload[payload.startIndex + first.lowerBound ..< payload.startIndex + first.upperBound]
        guard let keys = topLevelKeys(Data(element)), !keys.contains("kind") else { return }
        if keys.contains("sealed") != cipher.isEncrypted {
            throw NoDataError.encryptionMismatch
        }
    }

    /// The fast-path form of the check above: every change in a line must match the store's encryption, and an
    /// encrypted line's first sealed document must open with the configured key.
    private static func checkEncryption(
        _ headers: [JSONLineHeaders.Header], payload: Data, cipher: JournalCipher
    ) throws {
        guard let first = headers.first else { return }
        if first.isSealed != cipher.isEncrypted {
            throw NoDataError.encryptionMismatch
        }
        guard headers.allSatisfy({ $0.isSealed == cipher.isEncrypted }) else { throw NoDataError.corruptLog }
        guard cipher.isEncrypted, let sealed = headers.first(where: { !$0.change.isDelete }) else { return }
        let element = payload[(payload.startIndex + sealed.range.lowerBound) ..< (payload.startIndex + sealed.range.upperBound)]
        do {
            _ = try openSealed(JSONDecoder().decode(SealedChange.self, from: element), cipher: cipher)
        } catch let error as NoDataError {
            throw error
        } catch {
            throw NoDataError.corruptLog
        }
    }

    private static func topLevelKeys(_ element: Data) -> Set<String>? {
        (try? JSONDecoder().decode([String: JSONKeyProbe].self, from: element)).map { Set($0.keys) }
    }

    /// Converts a plain change payload into sealed elements, one encrypted document per change.
    /// Each document's original bytes are sealed as-is, so typed reads decode them directly.
    private static func sealPayload(_ plain: Data, cipher: JournalCipher) throws -> Data {
        guard cipher.isEncrypted else { return plain }
        if (try? JSONDecoder().decode(JSONCheckpoint.self, from: plain)) != nil {
            return plain
        }
        let headers = try decodeHeaders(plain, cipher: JournalCipher(encryption: nil, collection: ""))
        guard let ranges = plain.withUnsafeBytes({ JSONElementSpans.of($0) }), ranges.count == headers.count else {
            throw NoDataError.invalidDocument
        }
        let sealed = try zip(headers, ranges).map { header, range in
            let element = plain[plain.startIndex + range.lowerBound ..< plain.startIndex + range.upperBound]
            let document = header.isDelete ? nil : try fieldsBytes(of: Data(element))
            return try SealedChange(
                revision: header.revision, collection: header.collection, id: header.id,
                sealed: document.map {
                    try cipher.sealElement($0, id: header.id, revision: header.revision).base64EncodedString()
                }
            )
        }
        let encoder = JSONEncoder()
        return plain.first == UInt8(ascii: "[") ? try encoder.encode(sealed) : try encoder.encode(sealed[0])
    }

    /// Returns the raw bytes of an element's `fields` value without re-encoding it.
    private static func fieldsBytes(of element: Data) throws -> Data {
        guard let object = try JSONSerialization.jsonObject(with: element, options: [.fragmentsAllowed]) as? [String: Any],
              let fields = object["fields"], !(fields is NSNull)
        else { throw NoDataError.invalidDocument }
        return try JSONSerialization.data(withJSONObject: fields, options: [.fragmentsAllowed])
    }

    /// Decrypts a whole line back into the plain change JSON that the rest of the store decodes.
    private static func openPayload(_ stored: Data, cipher: JournalCipher) throws -> Data {
        try checkEncryption(stored, cipher: cipher)
        guard cipher.isEncrypted else { return stored }
        if (try? JSONDecoder().decode(JSONCheckpoint.self, from: stored)) != nil {
            return stored
        }
        let encoder = JSONEncoder()
        if let one = try? JSONDecoder().decode(SealedChange.self, from: stored) {
            return try encoder.encode(openSealed(one, cipher: cipher))
        }
        return try encoder.encode(JSONDecoder().decode([SealedChange].self, from: stored).map {
            try openSealed($0, cipher: cipher)
        })
    }

    /// Decrypts one sealed element into plain change JSON.
    private static func openElement(_ element: Data, cipher: JournalCipher) throws -> Data {
        guard cipher.isEncrypted else { return element }
        return try JSONEncoder().encode(openSealed(JSONDecoder().decode(SealedChange.self, from: element), cipher: cipher))
    }

    private static func openSealed(_ change: SealedChange, cipher: JournalCipher) throws -> Change {
        let fields = try change.sealed.map { sealed in
            guard let data = Data(base64Encoded: sealed) else { throw NoDataError.decryptionFailed }
            return try JSONDecoder().decode(
                [String: JSONValue].self,
                from: cipher.openElement(data, id: change.id, revision: change.revision)
            )
        }
        return Change(revision: change.revision, collection: change.collection, id: change.id, fields: fields)
    }

    private func encodeFields(_ value: Value) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(value))
    }

    private func decode(_ fields: [String: JSONValue]) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(fields))
    }

    private func readChanges(at location: RecordLocation) throws -> [Change] {
        if let cachedBatch, cachedBatch.offset == location.offset {
            return cachedBatch.changes
        }
        let changes = try Self.decodeChanges(readRecord(at: location))
        cachedBatch = (offset: location.offset, changes: changes)
        return changes
    }

    /// Returns the plain change JSON for a whole line; for encrypted stores this decrypts every document in it.
    private func readRecord(at location: RecordLocation) throws -> Data {
        try Self.openPayload(readStoredLine(at: location), cipher: cipher)
    }

    /// Returns a line's verified on-disk bytes (sealed elements for encrypted stores), caching the last one.
    private func readStoredLine(at location: RecordLocation) throws -> Data {
        if let cachedPlaintext, cachedPlaintext.offset == location.offset {
            return cachedPlaintext.payload
        }
        let payload = try Self.readStored(at: location, from: handle)
        cachedPlaintext = (offset: location.offset, payload: payload)
        return payload
    }

    /// Returns the checksummed, still-sealed line so decryption can run on worker tasks.
    private static func readStored(at location: RecordLocation, from reader: FileHandle) throws -> Data {
        try JournalChecksum.jsonPayload(CandidateReads.read(reader, at: location.offset, count: location.length))
    }

    private func orderedLocations() -> [(id: String, location: RecordLocation)] {
        locations.fileOrder()
    }

    private func visitValues(_ visit: (String, Value) throws -> Void) throws {
        var cachedOffset: UInt64?
        var typed: [TypedChange<Value>]?
        var fallback: [Change] = []
        for entry in orderedLocations() {
            if cachedOffset != entry.location.offset {
                let data = try readRecord(at: entry.location)
                typed = try? Self.decodeTypedChanges(data)
                fallback = typed == nil ? try Self.decodeChanges(data) : []
                cachedOffset = entry.location.offset
            }
            if let typed {
                guard typed.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
                let change = typed[entry.location.position]
                guard change.id == entry.id, change.revision == entry.location.revision,
                      let value = change.fields else { throw NoDataError.corruptLog }
                try visit(entry.id, value)
            } else {
                guard fallback.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
                let change = fallback[entry.location.position]
                guard change.id == entry.id, change.revision == entry.location.revision,
                      let fields = change.fields else { throw NoDataError.corruptLog }
                try visit(entry.id, decode(fields))
            }
        }
    }

    private static func decodeTypedChanges(_ data: Data) throws -> [TypedChange<Value>] {
        if let direct = try? JSONDirectDecoder.changes(Value.self, from: data) {
            return direct
        }
        let decoder = JSONDecoder()
        if let change = try? decoder.decode(TypedChange<Value>.self, from: data) {
            return [change]
        }
        return try decoder.decode([TypedChange<Value>].self, from: data)
    }

    private static func matchBatch<Result>(
        _ data: Data, entries: [(id: String, location: RecordLocation)], collection: String,
        transform: (String, Value) throws -> Result?
    ) throws -> [(id: String, result: Result)] {
        var matches: [(id: String, result: Result)] = []
        if let typed = try? decodeTypedChanges(data) {
            for entry in entries {
                guard typed.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
                let change = typed[entry.location.position]
                guard change.id == entry.id, change.revision == entry.location.revision,
                      change.collection == collection, let value = change.fields else { throw NoDataError.corruptLog }
                if let result = try transform(entry.id, value) {
                    matches.append((id: entry.id, result: result))
                }
            }
        } else {
            let changes = try decodeChanges(data)
            for entry in entries {
                guard changes.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
                let change = changes[entry.location.position]
                guard change.id == entry.id, change.revision == entry.location.revision,
                      change.collection == collection, let fields = change.fields else { throw NoDataError.corruptLog }
                let value = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(fields))
                if let result = try transform(entry.id, value) {
                    matches.append((id: entry.id, result: result))
                }
            }
        }
        return matches
    }

    private func visitDocuments(_ visit: (Document) throws -> Void) throws {
        var cachedOffset: UInt64?
        var changes: [Change] = []
        for entry in orderedLocations() {
            if cachedOffset != entry.location.offset {
                changes = try readChanges(at: entry.location)
                cachedOffset = entry.location.offset
            }
            guard changes.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
            let change = changes[entry.location.position]
            guard change.id == entry.id, change.revision == entry.location.revision, let fields = change.fields else {
                throw NoDataError.corruptLog
            }
            try visit(Document(collection: collection, id: entry.id, revision: change.revision, fields: fields))
        }
    }

    private func validateIDs(_ ids: [String]) throws {
        guard ids.allSatisfy({ !$0.isEmpty }) else { throw NoDataError.invalidIdentifier }
        guard Set(ids).count == ids.count else { throw NoDataError.duplicateIdentifier }
    }

    private func appendSingle(fields: [String: JSONValue]?, id: String) async throws -> Change {
        guard !id.isEmpty else { throw NoDataError.invalidIdentifier }
        guard !rollbackPending else { throw NoDataError.rollbackFailed }
        if let maximumLiveDocuments, fields != nil, locations[id] == nil,
           locations.count >= maximumLiveDocuments
        {
            throw NoDataError.capacityExceeded
        }
        guard revision < UInt64.max else { throw NoDataError.revisionExhausted }
        let change = Change(revision: revision + 1, collection: collection, id: id, fields: fields)
        let observedValue: Value? = if observers.hasSubscribers || indexes.isBuilt, let fields {
            try decode(fields)
        } else {
            nil
        }
        let pendingIndex = try indexes.updates(ids: [id], values: [observedValue], table: locations)
        let (offset, length, end) = try append(Self.sealPayload(JSONEncoder().encode(change), cipher: cipher))
        let location = fields == nil
            ? nil : RecordLocation(offset: offset, length: length, position: 0, revision: change.revision)
        stage(
            offset: offset, end: end, applying: [(id: id, location: location)],
            revision: change.revision, indexUpdates: pendingIndex,
            published: observers.hasSubscribers
                ? [NoDataChange(id: id, revision: change.revision, value: observedValue)] : []
        )
        try await awaitDurable(end)
        return change
    }

    private func appendBatch(_ entries: [(id: String, fields: [String: JSONValue]?)]) async throws -> [Change] {
        guard !entries.isEmpty else { return [] }
        guard !rollbackPending else { throw NoDataError.rollbackFailed }
        guard entries.allSatisfy({ !$0.id.isEmpty }) else { throw NoDataError.invalidIdentifier }
        guard UInt64(entries.count) <= UInt64.max - revision else { throw NoDataError.revisionExhausted }
        let changes = entries.enumerated().map { index, entry in
            Change(revision: revision + UInt64(index) + 1, collection: collection, id: entry.id, fields: entry.fields)
        }
        let decoded: [NoDataChange<Value>] = if observers.hasSubscribers || indexes.isBuilt {
            try changes.map { change in
                try NoDataChange(id: change.id, revision: change.revision, value: change.fields.map { try decode($0) })
            }
        } else {
            []
        }
        let pendingIndex = try indexes.updates(ids: decoded.map(\.id), values: decoded.map(\.value), table: locations)
        let encoded = try Self.sealPayload(JSONEncoder().encode(changes), cipher: cipher)
        let (offset, length, end) = try append(encoded)
        let spans = ElementSpan.list(in: encoded, ranges: Self.elementRanges(encoded), count: changes.count)
        stage(
            offset: offset, end: end,
            applying: changes.enumerated().map { position, change in
                (id: change.id, location: change.fields == nil ? nil : RecordLocation(
                    offset: offset, length: length, position: position, revision: change.revision,
                    element: spans?[position]
                ))
            },
            revision: changes[changes.count - 1].revision, indexUpdates: pendingIndex,
            published: observers.hasSubscribers ? decoded : []
        )
        try await awaitDurable(end)
        return changes
    }

    /// Appends one record without syncing; returns its offset, length without the newline, and end offset.
    /// `encoded` must already be in on-disk form (sealed elements for encrypted stores).
    private func append(_ encoded: Data) throws -> (UInt64, Int, UInt64) {
        guard !rollbackPending else { throw NoDataError.rollbackFailed }
        let data = JournalChecksum.jsonRecord(encoded)
        guard data.count <= RecordLocation.maximumRecordLength else { throw NoDataError.invalidDocument }
        let offset = try handle.seekToEnd()
        do {
            try failure?(.beforeWrite)
            try handle.write(contentsOf: data)
        } catch {
            try rollBack(to: offset)
            throw error
        }
        return (offset, data.count - 1, offset + UInt64(data.count))
    }

    private func rollBack(to offset: UInt64) throws {
        cachedBatch = nil
        cachedPlaintext = nil
        do {
            try failure?(.beforeRollback)
            try handle.truncate(atOffset: offset)
        } catch {
            rollbackPending = true
            throw NoDataError.rollbackFailed
        }
    }
}

import Foundation
import SwiftProtobuf

actor ProtobufDocumentStore<Value: Codable & Sendable> {
    private static var maximumFrameSize: Int {
        16 * 1024 * 1024
    }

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
    private let compression: NoDataCompression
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
    private var cachedBatch: (offset: UInt64, batch: Nodata_Storage_Batch)?
    /// Last verified, decrypted frame and its record spans, so point reads parse one record.
    private var cachedFrame: (offset: UInt64, plain: Data, spans: [Range<Int>])?
    private let observers = ChangeObservers<NoDataChange<Value>>()
    private let commits = CommitQueue<PendingCommit<Value>>()

    static var defaultURL: URL {
        StorePaths.defaultURL(for: Value.self, fileName: "store.pbdb")
    }

    init() throws {
        try self.init(at: Self.defaultURL)
    }

    init(
        at url: URL, maximumLiveDocuments: Int? = nil, hintThreshold: UInt64? = 1 << 20,
        indexes: [NoDataIndex<Value>] = [], encryption: NoDataEncryption? = nil,
        protection: FileProtectionType? = nil, durability: NoDataDurability = .standard,
        compression: NoDataCompression = .none, failure: (@Sendable (JournalFaultPoint) throws -> Void)? = nil
    ) throws {
        self.compression = compression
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
        let header = Self.header(for: collectionName, encrypted: encryption != nil)
        let keyCheck = try Self.keyCheck(cipher)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let (handle, lock) = try ExclusiveFileLock.open(at: url)
        self.handle = handle
        fileLock = lock
        JournalReplacement.removeAbandoned(for: url)
        try FileProtection.apply(protection, to: url)
        if try handle.seekToEnd() == 0 {
            try handle.write(contentsOf: header + keyCheck)
            try handle.synchronize()
        }
        _ = try handle.seek(toOffset: 0)
        let storedHeader = try Self.read(handle, count: header.count)
        guard storedHeader.count == header.count else { throw NoDataError.corruptLog }
        if storedHeader == Self.header(for: collectionName, encrypted: encryption == nil) {
            throw NoDataError.encryptionMismatch
        }
        guard storedHeader == header else { throw NoDataError.incompatibleType }
        if !keyCheck.isEmpty {
            let storedCheck = try Self.read(handle, count: keyCheck.count)
            guard storedCheck.count == keyCheck.count else { throw NoDataError.corruptLog }
            guard (try? cipher.openElement(storedCheck, id: "", revision: 0)) == Self.keyCheckPlaintext else {
                throw NoDataError.decryptionFailed
            }
        }
        let journalStart = UInt64(header.count + keyCheck.count)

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
        let end = try handle.seekToEnd()
        var offset = max(journalStart, hint?.coveredLength ?? 0)
        while offset < end {
            _ = try handle.seek(toOffset: offset)
            let prefix = try Self.read(handle, count: 8)
            guard prefix.count == 8 else { break }
            let size = Int(Data(prefix.prefix(4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
            guard size > 0, size <= Self.maximumFrameSize else { throw NoDataError.corruptLog }
            let data = try Self.read(handle, count: size)
            guard data.count == size else { break }
            let checksum = Data(prefix.suffix(4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
            guard JournalChecksum.value(of: data) == checksum else { throw NoDataError.corruptLog }
            let batch = try Self.decodeBatch(data)
            let spans = ElementSpan.list(
                in: data, ranges: data.withUnsafeBytes { ProtobufRecordSpans.of($0) }, count: batch.records.count
            )
            if batch.checkpointRevision != 0 {
                guard offset == journalStart, batch.records.isEmpty, !batch.snapshot else {
                    throw NoDataError.corruptLog
                }
                loadedRevision = batch.checkpointRevision
                loadedFloor = batch.checkpointRevision
                snapshotPhase = true
            } else if batch.snapshot {
                guard snapshotPhase, !batch.records.isEmpty else { throw NoDataError.corruptLog }
                for (position, record) in batch.records.enumerated() {
                    guard !record.id.isEmpty, !record.deleted, record.revision > 0,
                          record.revision <= loadedFloor, loadedLocations[record.id] == nil
                    else {
                        throw NoDataError.corruptLog
                    }
                    if let maximumLiveDocuments, loadedLocations.count >= maximumLiveDocuments {
                        throw NoDataError.capacityExceeded
                    }
                    loadedLocations[record.id] = RecordLocation(
                        offset: offset + 8, length: size, position: position, revision: record.revision,
                        element: spans?[position]
                    )
                }
            } else {
                snapshotPhase = false
                guard !batch.records.isEmpty else { throw NoDataError.corruptLog }
                for (position, record) in batch.records.enumerated() {
                    guard !record.id.isEmpty, loadedRevision < UInt64.max,
                          record.revision == loadedRevision + 1 else { throw NoDataError.corruptLog }
                    loadedRevision = record.revision
                    if record.deleted {
                        loadedLocations[record.id] = nil
                    } else {
                        if let maximumLiveDocuments, loadedLocations[record.id] == nil,
                           loadedLocations.count >= maximumLiveDocuments
                        {
                            throw NoDataError.capacityExceeded
                        }
                        loadedLocations[record.id] = RecordLocation(
                            offset: offset + 8, length: size, position: position, revision: record.revision,
                            element: spans?[position]
                        )
                    }
                }
            }
            offset += UInt64(8 + size)
        }
        if offset != end {
            try handle.truncate(atOffset: offset)
        }
        locations = loadedLocations
        revision = loadedRevision
        historyFloor = loadedFloor
        var covered = hint?.coveredLength ?? 0
        if hintThreshold != nil, offset > covered {
            let state = JournalState(locations: loadedLocations, revision: loadedRevision, historyFloor: loadedFloor)
            covered = Self.storeHint(state, url: url, handle: handle, cipher: cipher, protection: protection) ?? covered
        }
        hintedLength = covered
        commits.reset(durableLength: offset)
        _ = try handle.seekToEnd()
        if hintThreshold != nil, !indexes.isEmpty {
            savedIndexState = (revision: loadedRevision, length: offset)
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

    /// Waits until every appended frame is durable, so reads never observe an unsynced write.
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

    /// Restores pre-write state for every unsynced commit, newest first, then truncates their frames.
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
            _ = try ProtobufDocumentStore<Value>(
                at: temporary, maximumLiveDocuments: maximumLiveDocuments, hintThreshold: nil, encryption: encryption
            )
        }
    }

    @discardableResult
    func put(_ value: Value, id: String) async throws -> WriteReceipt {
        let receipts = try await append([(id: id, payload: encode(value), deleted: false)], values: [value])
        return receipts[0]
    }

    @discardableResult
    func insert(_ entries: [(id: String, value: Value)]) async throws -> [WriteReceipt] {
        guard !entries.isEmpty else { return [] }
        let ids = entries.map(\.id)
        try validateIDs(ids)
        guard ids.allSatisfy({ locations[$0] == nil }) else { throw NoDataError.documentAlreadyExists }
        let compression = compression
        let payloads = try await ParallelMap.map(entries.map(\.value)) {
            try PayloadCompression.compress(ProtobufValueEncoder.encodeWire($0), using: compression)
        }
        // Encoding may have suspended, letting another write add one of these IDs.
        guard ids.allSatisfy({ locations[$0] == nil }) else { throw NoDataError.documentAlreadyExists }
        let prepared = zip(ids, payloads).map { (id: $0, payload: $1, deleted: false) }
        return try await append(prepared, values: entries.map(\.value))
    }

    func get(id: String) async throws -> Value? {
        try await settle()
        return try committedValue(id: id)
    }

    /// Reads the current in-memory view; callers must have settled pending commits first.
    private func committedValue(id: String) throws -> Value? {
        guard let location = locations[id] else { return nil }
        let record = try readRecord(at: location)
        guard record.id == id, record.revision == location.revision, !record.deleted else {
            throw NoDataError.corruptLog
        }
        return try decode(record)
    }

    private func readRecord(at location: RecordLocation) throws -> Nodata_Storage_Record {
        if let cachedBatch, cachedBatch.offset == location.offset {
            guard cachedBatch.batch.records.indices.contains(location.position) else { throw NoDataError.corruptLog }
            return cachedBatch.batch.records[location.position]
        }
        if let element = location.element, cachedFrame?.offset != location.offset {
            guard element.range.upperBound <= location.length else { throw NoDataError.corruptLog }
            _ = try handle.seek(toOffset: location.offset + UInt64(element.range.lowerBound))
            let bytes = try handle.read(upToCount: element.range.count) ?? Data()
            guard bytes.count == element.range.count, JournalChecksum.value(of: bytes) == element.checksum else {
                throw NoDataError.corruptLog
            }
            do {
                return try Nodata_Storage_Record(serializedBytes: bytes)
            } catch {
                throw NoDataError.corruptLog
            }
        }
        if cachedFrame?.offset != location.offset {
            let plain = try Self.readBatchData(at: location, from: handle)
            guard let spans = plain.withUnsafeBytes({ ProtobufRecordSpans.of($0) }) else { throw NoDataError.corruptLog }
            cachedFrame = (offset: location.offset, plain: plain, spans: spans)
        }
        guard let frame = cachedFrame, frame.spans.indices.contains(location.position) else {
            throw NoDataError.corruptLog
        }
        let span = frame.spans[location.position]
        do {
            return try Nodata_Storage_Record(
                serializedBytes: frame.plain[frame.plain.startIndex + span.lowerBound ..< frame.plain.startIndex + span.upperBound]
            )
        } catch {
            throw NoDataError.corruptLog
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
        let cipher = cipher
        return try await CandidateReads.collect(
            ids.compactMap { id in locations[id].map { (id: id, location: $0) } }, from: url,
            readRecord: { try Self.readBatchData(at: $0, from: $1) }
        ) { entries, bytes, whole, reader in
            if whole {
                return try Self.matchBatch(bytes[0], entries: entries, cipher: cipher, reader: reader) {
                    try filter($1) ? $1 : nil
                }.map { (id: $0.id, value: $0.result) }
            }
            return try zip(entries, bytes).compactMap { entry, element in
                let record = try element.withUnsafeBytes { try ProtobufRecordView($0, record: 0 ..< $0.count) }
                let value = try Self.value(of: record, in: element, for: entry, cipher: cipher, reader: reader)
                return try filter(value) ? (id: entry.id, value: value) : nil
            }
        }
    }

    /// Decodes the entries' records from one batch, reading payloads in place when the batch parses as views.
    private static func matchBatch<Result>(
        _ data: Data, entries: [(id: String, location: RecordLocation)], cipher: JournalCipher, reader: FileHandle,
        transform: (String, Value) throws -> Result?
    ) throws -> [(id: String, result: Result)] {
        guard let records = ProtobufRecordView.records(in: data) else { throw NoDataError.corruptLog }
        return try entries.compactMap { entry in
            guard records.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
            let value = try value(
                of: records[entry.location.position], in: data, for: entry, cipher: cipher, reader: reader
            )
            return try transform(entry.id, value).map { (id: entry.id, result: $0) }
        }
    }

    private static func value(
        of record: ProtobufRecordView, in data: Data, for entry: (id: String, location: RecordLocation),
        cipher: JournalCipher, reader: FileHandle
    ) throws -> Value {
        guard record.id == entry.id, record.revision == entry.location.revision, !record.deleted else {
            throw NoDataError.corruptLog
        }
        let payload = data[(data.startIndex + record.payload.lowerBound) ..< (data.startIndex + record.payload.upperBound)]
        return try ProtobufValueCodec.decode(
            Value.self,
            from: resolvedPayload(payload, id: record.id, revision: record.revision, cipher: cipher, reader: reader)
        )
    }

    /// Opens a stored payload and, when it is a patch, rebuilds the full document from the records it builds on.
    private static func resolvedPayload(
        _ stored: Data, id: String, revision: UInt64, cipher: JournalCipher, reader: FileHandle
    ) throws -> Data {
        let opened = try cipher.openElement(stored, id: id, revision: revision)
        guard opened.first == ProtobufPatch.marker else { return opened }
        let patch = try ProtobufPatch(opened)
        guard patch.depth >= 1, Int(patch.depth) <= ProtobufPatch.maximumDepth, patch.base.revision < revision,
              patch.base.length <= maximumFrameSize, patch.base.offset >= 4
        else {
            throw NoDataError.corruptLog
        }
        let (record, data) = try storedRecord(at: patch.base, reader: reader)
        guard record.id == id, record.revision == patch.base.revision, !record.deleted else {
            throw NoDataError.corruptLog
        }
        let basePayload = data[(data.startIndex + record.payload.lowerBound) ..< (data.startIndex + record.payload.upperBound)]
        var full = try PayloadCompression.decompress(
            resolvedPayload(basePayload, id: id, revision: record.revision, cipher: cipher, reader: reader)
        )
        // Concatenated `Object` messages merge, and a repeated map key keeps its last value.
        full.append(patch.changed)
        return full
    }

    /// Reads and verifies one record, from its element span when it has one.
    private static func storedRecord(
        at location: RecordLocation, reader: FileHandle
    ) throws -> (record: ProtobufRecordView, data: Data) {
        if let element = location.element {
            guard element.range.upperBound <= location.length else { throw NoDataError.corruptLog }
            let bytes = try CandidateReads.read(
                reader, at: location.offset + UInt64(element.range.lowerBound), count: element.range.count
            )
            guard JournalChecksum.value(of: bytes) == element.checksum else { throw NoDataError.corruptLog }
            return try (bytes.withUnsafeBytes { try ProtobufRecordView($0, record: 0 ..< $0.count) }, bytes)
        }
        let data = try readBatchData(at: location, from: reader)
        guard let records = ProtobufRecordView.records(in: data), records.indices.contains(location.position) else {
            throw NoDataError.corruptLog
        }
        return (records[location.position], data)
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

    func query(where predicate: @escaping @Sendable (Value) -> Bool) async throws -> [(id: String, value: Value)] {
        try await scan { predicate($1) ? $1 : nil }.sorted { $0.id < $1.id }.map { (id: $0.id, value: $0.result) }
    }

    /// Decodes every live document on worker tasks and keeps the non-`nil` results, in no particular order.
    private func scan<Result: Sendable>(
        _ transform: @escaping @Sendable (String, Value) throws -> Result?
    ) async throws -> [(id: String, result: Result)] {
        try await settle()
        let ordered = locations.fileOrder()
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let workerCount = CandidateReads.workerCount
        return try await withThrowingTaskGroup(of: [(id: String, result: Result)].self) { group in
            var matches: [(id: String, result: Result)] = []
            var outstanding = 0
            var index = 0
            while index < ordered.count {
                let location = ordered[index].location
                var batchEntries: [(id: String, location: RecordLocation)] = []
                repeat {
                    batchEntries.append(ordered[index])
                    index += 1
                } while index < ordered.count && ordered[index].location.offset == location.offset
                let data = try Self.readBatchData(at: location, from: reader)
                let cipher = cipher
                group.addTask {
                    try Self.matchBatch(data, entries: batchEntries, cipher: cipher, reader: reader, transform: transform)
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
    func update(id: String, mutate: @Sendable (inout Value) -> Void) async throws -> Value {
        try validateIDs([id])
        try await settle()
        guard var value = try committedValue(id: id), let location = locations[id] else {
            throw NoDataError.documentNotFound
        }
        let original = try ProtobufValueEncoder.encode(value)
        mutate(&value)
        _ = try await append(
            [(id: id, payload: updatePayload(value, original: original, base: location), deleted: false)],
            values: [value]
        )
        return value
    }

    @discardableResult
    func update(ids: [String], mutate: @Sendable (inout Value) -> Void) async throws -> [Value] {
        try validateIDs(ids)
        try await settle()
        let prepared = try ids.map { id -> (id: String, value: Value, payload: Data) in
            guard var value = try committedValue(id: id), let location = locations[id] else {
                throw NoDataError.documentNotFound
            }
            let original = try ProtobufValueEncoder.encode(value)
            mutate(&value)
            return try (id: id, value: value, payload: updatePayload(value, original: original, base: location))
        }
        _ = try await append(
            prepared.map { (id: $0.id, payload: $0.payload, deleted: false) }, values: prepared.map(\.value)
        )
        return prepared.map(\.value)
    }

    @discardableResult
    func update(_ entries: [(id: String, value: Value)]) async throws -> [WriteReceipt] {
        try validateIDs(entries.map(\.id))
        guard entries.allSatisfy({ locations[$0.id] != nil }) else { throw NoDataError.documentNotFound }
        let prepared = try entries.map { try (id: $0.id, payload: encode($0.value), deleted: false) }
        return try await append(prepared, values: entries.map(\.value))
    }

    @discardableResult
    func delete(id: String) async throws -> Bool {
        guard locations[id] != nil else { return false }
        _ = try await append([(id: id, payload: Data(), deleted: true)], values: [nil])
        return true
    }

    @discardableResult
    func delete(ids: [String]) async throws -> Int {
        try validateIDs(ids)
        let existing = ids.filter { locations[$0] != nil }
        _ = try await append(
            existing.map { (id: $0, payload: Data(), deleted: true) }, values: existing.map { _ in nil }
        )
        return existing.count
    }

    @discardableResult
    func deleteAll() async throws -> Int {
        try await deleteAll(batchSize: 10000)
    }

    func deleteAll(batchSize: Int) async throws -> Int {
        guard batchSize > 0 else { throw NoDataError.invalidDocument }
        let ids = locations.keys.sorted()
        var deleted = 0
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            deleted += try await deleteBatch(ids[start ..< min(start + batchSize, ids.count)])
        }
        return deleted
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
        var entries: [(id: String, payload: Data, deleted: Bool)] = []
        var values: [Value?] = []
        for write in transaction.writes {
            if let value = write.value {
                try entries.append((id: write.id, payload: encode(value), deleted: false))
                values.append(value)
            } else if locations[write.id] != nil {
                entries.append((id: write.id, payload: Data(), deleted: true))
                values.append(nil)
            }
        }
        return try await append(entries, values: values)
    }

    private func deleteBatch(_ ids: ArraySlice<String>) async throws -> Int {
        do {
            return try await delete(ids: Array(ids))
        } catch NoDataError.invalidDocument where ids.count > 1 {
            let midpoint = ids.startIndex + ids.count / 2
            let first = try await deleteBatch(ids[..<midpoint])
            return try await first + deleteBatch(ids[midpoint...])
        }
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
            let header = try Self.header(for: collection, encrypted: cipher.isEncrypted) + Self.keyCheck(cipher)
            try pending.handle.write(contentsOf: header)
            offset += UInt64(header.count)

            var marker = Nodata_Storage_Batch()
            marker.checkpointRevision = revision
            let checkpoint = try Self.frame(marker.serializedData())
            try pending.handle.write(contentsOf: checkpoint)
            offset += UInt64(checkpoint.count)

            var snapshot: [Nodata_Storage_Record] = []
            var estimatedSize = 0
            for id in locations.keys.sorted() {
                guard let location = locations[id] else { continue }
                let batch = try readBatch(at: location)
                guard batch.records.indices.contains(location.position) else { throw NoDataError.corruptLog }
                let record = batch.records[location.position]
                guard record.id == id, record.revision == location.revision, !record.deleted else {
                    throw NoDataError.corruptLog
                }
                let cost = record.payload.count + id.utf8.count + 32
                if estimatedSize + cost > Self.maximumFrameSize / 2, !snapshot.isEmpty {
                    try Self.writeSnapshot(
                        snapshot, to: pending.handle, offset: &offset, locations: &compactedLocations
                    )
                    snapshot.removeAll(keepingCapacity: true)
                    estimatedSize = 0
                }
                try snapshot.append(reseal(record))
                estimatedSize += cost
            }
            try Self.writeSnapshot(
                snapshot, to: pending.handle, offset: &offset, locations: &compactedLocations
            )

            let replacement = try JournalReplacement.commit(pending, replacing: url, failure: failure)
            try? handle.close()
            handle = replacement.handle
            locations.relocate(to: compactedLocations)
            cachedBatch = nil
            cachedFrame = nil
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

    /// Rewrites a payload as a full document sealed with the current key, so compaction completes key rotation and
    /// replaces patches, whose base records the compacted journal no longer has.
    private func reseal(_ record: Nodata_Storage_Record) throws -> Nodata_Storage_Record {
        let opened = try cipher.openElement(record.payload, id: record.id, revision: record.revision)
        guard cipher.isEncrypted || opened.first == ProtobufPatch.marker else { return record }
        var resealed = record
        let full = try opened.first == ProtobufPatch.marker
            ? PayloadCompression.compress(
                PayloadCompression.decompress(Self.resolvedPayload(
                    record.payload, id: record.id, revision: record.revision, cipher: cipher, reader: handle
                )),
                using: compression
            )
            : opened
        resealed.payload = try cipher.sealElement(full, id: record.id, revision: record.revision)
        return resealed
    }

    private static func writeSnapshot(
        _ records: [Nodata_Storage_Record], to output: FileHandle,
        offset: inout UInt64, locations: inout DocumentTable
    ) throws {
        guard !records.isEmpty else { return }
        var batch = Nodata_Storage_Batch()
        batch.snapshot = true
        batch.records = records
        let data = try batch.serializedData()
        if data.count > maximumFrameSize, records.count > 1 {
            let midpoint = records.count / 2
            try writeSnapshot(Array(records[..<midpoint]), to: output, offset: &offset, locations: &locations)
            try writeSnapshot(Array(records[midpoint...]), to: output, offset: &offset, locations: &locations)
            return
        }
        let framed = try frame(data)
        try output.write(contentsOf: framed)
        let spans = ElementSpan.list(
            in: data, ranges: data.withUnsafeBytes { ProtobufRecordSpans.of($0) }, count: records.count
        )
        for (position, record) in records.enumerated() {
            locations[record.id] = RecordLocation(
                offset: offset + 8, length: data.count, position: position, revision: record.revision,
                element: spans?[position]
            )
        }
        offset += UInt64(framed.count)
    }

    func changes(after revision: UInt64, limit: Int? = nil) async throws -> [ProtobufChange] {
        try await settle()
        var result: [ProtobufChange] = []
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
                value: change.payload.map { try decode($0) }
            ))
        }
        return observers.stream(replaying: history)
    }

    @discardableResult
    func forEachChange(after revision: UInt64, visit: @Sendable (ProtobufChange) throws -> Void) async throws -> Int {
        try await settle()
        return try scanChanges(after: revision, visit: visit)
    }

    private static var keyCheckPlaintext: Data {
        Data("nodata-key-check".utf8)
    }

    /// Encrypted stores follow the header with a sealed constant, so a wrong key fails on open.
    private static func keyCheck(_ cipher: JournalCipher) throws -> Data {
        cipher.isEncrypted ? try cipher.sealElement(keyCheckPlaintext, id: "", revision: 0) : Data()
    }

    private static func header(for typeName: String, encrypted: Bool) -> Data {
        let typeData = Data(typeName.utf8)
        var header = Data((encrypted ? "NDPBF" : "NDPB1").utf8)
        var size = UInt32(typeData.count).littleEndian
        withUnsafeBytes(of: &size) { header.append(contentsOf: $0) }
        header.append(typeData)
        return header
    }

    private static func read(_ handle: FileHandle, count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        return data
    }

    private func scanChanges(after revision: UInt64, limit: Int? = nil, visit: (ProtobufChange) throws -> Void) throws -> Int {
        guard revision >= historyFloor else { throw NoDataError.historyPruned }
        if let limit, limit < 1 {
            throw NoDataError.invalidPageSize
        }
        var count = 0
        try scanBatches { batch, _ in
            if batch.checkpointRevision != 0 || batch.snapshot {
                return true
            }
            for record in batch.records where record.revision > revision {
                try visit(ProtobufChange(
                    revision: record.revision, id: record.id,
                    payload: record.deleted
                        ? nil : Self.resolvedPayload(
                            record.payload, id: record.id, revision: record.revision, cipher: cipher, reader: handle
                        )
                ))
                count += 1
                if let limit, count >= limit {
                    return false
                }
            }
            return true
        }
        return count
    }

    private func scanBatches(_ visit: (Nodata_Storage_Batch, UInt64) throws -> Bool) throws {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let headerSize = try Self.header(for: collection, encrypted: cipher.isEncrypted).count + Self.keyCheck(cipher).count
        _ = try reader.seek(toOffset: UInt64(headerSize))
        var offset = UInt64(headerSize)
        while true {
            let prefix = try Self.read(reader, count: 8)
            if prefix.isEmpty {
                break
            }
            guard prefix.count == 8 else { throw NoDataError.corruptLog }
            let size = Int(Data(prefix.prefix(4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
            guard size > 0, size <= Self.maximumFrameSize else { throw NoDataError.corruptLog }
            let data = try Self.read(reader, count: size)
            guard data.count == size else { throw NoDataError.corruptLog }
            let checksum = Data(prefix.suffix(4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
            guard JournalChecksum.value(of: data) == checksum else { throw NoDataError.corruptLog }
            if try !visit(Self.decodeBatch(data), offset) {
                return
            }
            offset += UInt64(8 + size)
        }
    }

    private func readBatch(at location: RecordLocation) throws -> Nodata_Storage_Batch {
        if let cachedBatch, cachedBatch.offset == location.offset {
            return cachedBatch.batch
        }
        let data = try Self.readBatchData(at: location, from: handle)
        let batch = try Self.decodeBatch(data)
        cachedBatch = (offset: location.offset, batch: batch)
        return batch
    }

    private static func decodeBatch(_ plain: Data) throws -> Nodata_Storage_Batch {
        do {
            return try Nodata_Storage_Batch(serializedBytes: plain)
        } catch {
            throw NoDataError.corruptLog
        }
    }

    private static func readBatchData(at location: RecordLocation, from reader: FileHandle) throws -> Data {
        guard location.offset >= 4 else { throw NoDataError.corruptLog }
        let framed = try CandidateReads.read(reader, at: location.offset - 4, count: location.length + 4)
        let checksum = Data(framed.prefix(4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let data = Data(framed.dropFirst(4))
        guard JournalChecksum.value(of: data) == checksum else { throw NoDataError.corruptLog }
        return data
    }

    /// A patch with only the changed top-level fields when the document is large, nothing was removed, and the chain
    /// of earlier patches is short; otherwise the whole document.
    private func updatePayload(_ value: Value, original: [String: JSONValue], base: RecordLocation) throws -> Data {
        let fields = try ProtobufValueEncoder.encode(value)
        let full = try ProtobufValueCodec.encode(fields)
        guard full.count >= ProtobufPatch.minimumDocumentSize, original.keys.allSatisfy({ fields[$0] != nil }) else {
            return PayloadCompression.compress(full, using: compression)
        }
        let changed = fields.filter { original[$0.key] != $0.value }
        guard changed.count < fields.count else { return PayloadCompression.compress(full, using: compression) }
        let (record, data) = try Self.storedRecord(at: base, reader: handle)
        let basePayload = data[(data.startIndex + record.payload.lowerBound) ..< (data.startIndex + record.payload.upperBound)]
        let opened = try cipher.openElement(basePayload, id: record.id, revision: record.revision)
        let depth = ProtobufPatch.depth(of: opened) + 1
        let patch = try ProtobufPatch(depth: UInt8(depth), base: base, changed: ProtobufValueCodec.encode(changed)).encoded()
        guard depth <= ProtobufPatch.maximumDepth, patch.count * 2 < full.count else {
            return PayloadCompression.compress(full, using: compression)
        }
        return patch
    }

    private func encode(_ value: Value) throws -> Data {
        try PayloadCompression.compress(ProtobufValueEncoder.encodeWire(value), using: compression)
    }

    private func decode(_ data: Data) throws -> Value {
        try ProtobufValueCodec.decode(Value.self, from: data)
    }

    private func decode(_ record: Nodata_Storage_Record) throws -> Value {
        try decode(Self.resolvedPayload(
            record.payload, id: record.id, revision: record.revision, cipher: cipher, reader: handle
        ))
    }

    private func visitValues(_ visit: (String, Value) throws -> Void) throws {
        let ordered = locations.fileOrder()
        for entry in ordered {
            let batch = try readBatch(at: entry.location)
            guard batch.records.indices.contains(entry.location.position) else { throw NoDataError.corruptLog }
            let record = batch.records[entry.location.position]
            guard record.id == entry.id, record.revision == entry.location.revision, !record.deleted else {
                throw NoDataError.corruptLog
            }
            try visit(entry.id, decode(record))
        }
    }

    private func validateIDs(_ ids: [String]) throws {
        guard ids.allSatisfy({ !$0.isEmpty }) else { throw NoDataError.invalidIdentifier }
        guard Set(ids).count == ids.count else { throw NoDataError.duplicateIdentifier }
    }

    /// `values` are the decoded documents for `entries` (`nil` for deletes), so writes need not decode payloads.
    private func append(
        _ entries: [(id: String, payload: Data, deleted: Bool)], values: [Value?]
    ) async throws -> [WriteReceipt] {
        guard !entries.isEmpty else { return [] }
        guard !rollbackPending else { throw NoDataError.rollbackFailed }
        guard entries.allSatisfy({ !$0.id.isEmpty }) else { throw NoDataError.invalidIdentifier }
        guard UInt64(entries.count) <= UInt64.max - revision else { throw NoDataError.revisionExhausted }
        if let maximumLiveDocuments {
            let added = Set(entries.filter { !$0.deleted && locations[$0.id] == nil }.map(\.id)).count
            let removed = Set(entries.filter { $0.deleted && locations[$0.id] != nil }.map(\.id)).count
            if locations.count + added - removed > maximumLiveDocuments {
                throw NoDataError.capacityExceeded
            }
        }
        let pendingIndex = try indexes.updates(ids: entries.map(\.id), values: values, table: locations)
        let published: [NoDataChange<Value>] = if observers.hasSubscribers {
            entries.enumerated().map { index, entry in
                NoDataChange(id: entry.id, revision: revision + UInt64(index) + 1, value: values[index])
            }
        } else {
            []
        }
        var batch = Nodata_Storage_Batch()
        batch.records = try entries.enumerated().map { position, entry in
            var record = Nodata_Storage_Record()
            record.id = entry.id
            record.revision = revision + UInt64(position) + 1
            record.payload = entry.deleted
                ? entry.payload : try cipher.sealElement(entry.payload, id: entry.id, revision: record.revision)
            record.deleted = entry.deleted
            return record
        }
        let data = try batch.serializedData()
        let frame = try Self.frame(data)
        let spans = ElementSpan.list(
            in: data, ranges: data.withUnsafeBytes { ProtobufRecordSpans.of($0) }, count: entries.count
        )
        let offset = try handle.seekToEnd()
        do {
            try failure?(.beforeWrite)
            try handle.write(contentsOf: frame)
        } catch {
            try rollBack(to: offset)
            throw error
        }
        let end = offset + UInt64(frame.count)
        let applied = batch.records.enumerated().map { position, record in
            (id: record.id, location: record.deleted ? nil : RecordLocation(
                offset: offset + 8, length: data.count, position: position, revision: record.revision,
                element: spans?[position]
            ))
        }
        let commit = PendingCommit(
            offset: offset, previousRevision: revision,
            previousLocations: applied.map { (id: $0.id, location: locations[$0.id]) },
            indexUpdates: pendingIndex, changes: published
        )
        indexes.apply(pendingIndex, locations: applied, to: &locations)
        revision = batch.records[batch.records.count - 1].revision
        commits.add(commit, end: end)
        try await awaitDurable(end)
        return batch.records.map { WriteReceipt(id: $0.id, revision: $0.revision) }
    }

    private func rollBack(to offset: UInt64) throws {
        cachedBatch = nil
        cachedFrame = nil
        do {
            try failure?(.beforeRollback)
            try handle.truncate(atOffset: offset)
        } catch {
            rollbackPending = true
            throw NoDataError.rollbackFailed
        }
    }

    private static func frame(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= maximumFrameSize else { throw NoDataError.invalidDocument }
        var size = UInt32(data.count).littleEndian
        var checksum = JournalChecksum.value(of: data).littleEndian
        var frame = Data()
        withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &checksum) { frame.append(contentsOf: $0) }
        frame.append(data)
        return frame
    }
}

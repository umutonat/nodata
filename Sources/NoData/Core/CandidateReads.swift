import Foundation

/// Reads many located documents in file order, touching each record once and only the bytes its matches need.
enum CandidateReads {
    typealias Entry = (id: String, location: RecordLocation)

    /// Below this many candidates, plain point reads beat opening a reader and spawning workers.
    static var serialLimit: Int {
        32
    }

    /// One worker per performance core (at least four where available), so large Macs decode in parallel
    /// without oversubscribing phones, whose efficiency cores make up most of their CPUs.
    static let workerCount: Int = {
        #if os(watchOS)
            return 1
        #else
            let active = max(1, ProcessInfo.processInfo.activeProcessorCount)
            var performance: Int32 = 0
            var size = MemoryLayout<Int32>.size
            let found = sysctlbyname("hw.perflevel0.physicalcpu", &performance, &size, nil, 0) == 0
            return min(active, max(4, found ? Int(performance) : 4), 16)
        #endif
    }()

    /// Restores the order of `ids` to results that come back in ID order, dropping IDs that were not found.
    static func ordered<Value>(_ found: [(id: String, value: Value)], as ids: some Sequence<String>) -> [(id: String, value: Value)] {
        let values = Dictionary(found.map { ($0.id, $0.value) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { id in values[id].map { (id: id, value: $0) } }
    }

    /// Sorts entries into file order and groups those that share a record.
    static func grouped(_ entries: [Entry]) -> [[Entry]] {
        let ordered = entries.sorted { first, second in
            if first.location.offset != second.location.offset {
                return first.location.offset < second.location.offset
            }
            return first.location.position < second.location.position
        }
        var groups: [[Entry]] = []
        for entry in ordered {
            if let last = groups.last?.last, last.location.offset == entry.location.offset {
                groups[groups.count - 1].append(entry)
            } else {
                groups.append([entry])
            }
        }
        return groups
    }

    /// Returns each entry's verified element bytes, or `nil` when the record has no element spans and must be read whole.
    /// Nearby elements come from one covering read; sparse matches in a large record are read one by one.
    static func elements(of group: [Entry], from reader: FileHandle) throws -> [Data]? {
        let spans = group.compactMap(\.location.element)
        guard let first = group.first, spans.count == group.count else { return nil }
        let lower = spans.map(\.range.lowerBound).min() ?? 0
        let upper = spans.map(\.range.upperBound).max() ?? 0
        guard upper <= first.location.length else { throw NoDataError.corruptLog }
        let needed = spans.reduce(0) { $0 + $1.range.count }
        let elements: [Data]
        if upper - lower <= max(1 << 16, needed * 4) {
            let covering = try read(reader, at: first.location.offset + UInt64(lower), count: upper - lower)
            elements = spans.map { span in
                covering[covering.startIndex + span.range.lowerBound - lower ..< covering.startIndex + span.range.upperBound - lower]
            }
        } else {
            elements = try spans.map { span in
                try read(reader, at: first.location.offset + UInt64(span.range.lowerBound), count: span.range.count)
            }
        }
        for (element, span) in zip(elements, spans) where JournalChecksum.value(of: element) != span.checksum {
            throw NoDataError.corruptLog
        }
        return elements
    }

    /// Reads and decodes candidates in file order on up to `workerCount` tasks, returning them sorted by ID.
    /// `decode` receives either one element per entry or, when `whole` is set, the single record shared by all entries.
    static func collect<Value: Sendable>(
        _ entries: [Entry], from url: URL,
        readRecord: @escaping @Sendable (RecordLocation, FileHandle) throws -> Data,
        decode: @escaping @Sendable (
            _ entries: [Entry], _ bytes: [Data], _ whole: Bool, _ reader: FileHandle
        ) throws -> [(id: String, value: Value)]
    ) async throws -> [(id: String, value: Value)] {
        let state = Signposts.signposter.beginInterval("Candidate reads")
        defer { Signposts.signposter.endInterval("Candidate reads", state) }
        let groups = grouped(entries)
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        return try await withThrowingTaskGroup(of: [(id: String, value: Value)].self) { group in
            var matches: [(id: String, value: Value)] = []
            var outstanding = 0
            var index = 0
            while index < groups.count {
                var batch: [[Entry]] = []
                var documents = 0
                while index < groups.count, documents < 256 {
                    batch.append(groups[index])
                    documents += groups[index].count
                    index += 1
                }
                let jobs = batch
                group.addTask {
                    try jobs.flatMap { entries in
                        if let elements = try elements(of: entries, from: reader) {
                            return try decode(entries, elements, false, reader)
                        }
                        return try decode(entries, [readRecord(entries[0].location, reader)], true, reader)
                    }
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
            return matches.sorted { $0.id < $1.id }
        }
    }

    /// Positional read: one system call and no shared file offset, so workers can share a handle.
    static func read(_ reader: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        var data = Data(count: count)
        let complete = data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                let result = pread(
                    reader.fileDescriptor, buffer.baseAddress! + done, count - done, off_t(offset) + off_t(done)
                )
                if result < 0, errno == EINTR {
                    continue
                }
                guard result > 0 else { return false }
                done += result
            }
            return true
        }
        guard complete else { throw NoDataError.corruptLog }
        return data
    }
}

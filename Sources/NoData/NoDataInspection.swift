import Foundation

/// A read-only summary of a database file, readable without the stored Swift type or encryption key.
public struct NoDataInspection: Sendable, Equatable {
    public let engine: NoDataEngine
    /// The stored Swift type's name, as `String(reflecting:)` wrote it.
    public let typeName: String
    public let isEncrypted: Bool
    public let fileSize: UInt64
    /// Complete, checksummed records (JSON lines or protobuf frames).
    public let recordCount: Int
    public let liveDocuments: Int
    public let deletedDocuments: Int
    public let latestRevision: UInt64
    /// Revisions at or below this were compacted into a snapshot.
    public let compactedThrough: UInt64
    /// Bytes after the last complete record, which the next writable open discards.
    public let incompleteTailBytes: UInt64

    /// Scans `url` without taking the writer lock or changing it. Throws `corruptLog` on a damaged complete record.
    public static func inspect(_ url: URL) throws -> NoDataInspection {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        if data.starts(with: Data("NDPB".utf8)) {
            return try inspectProtobuf(data)
        }
        return try inspectJSON(data)
    }

    private static func inspectJSON(_ data: Data) throws -> NoDataInspection {
        var live: Set<String> = []
        var deleted: Set<String> = []
        var records = 0
        var latest: UInt64 = 0
        var floor: UInt64 = 0
        var typeName = ""
        var encrypted = false
        var start = data.startIndex
        while let newline = data[start...].firstIndex(of: 0x0A) {
            let payload = try JournalChecksum.jsonPayload(Data(data[start ..< newline]))
            records += 1
            start = newline + 1
            if records == 1, let checkpoint = try? JSONDecoder().decode(JSONCheckpoint.self, from: payload),
               checkpoint.kind == "checkpoint"
            {
                (latest, floor) = (checkpoint.revision, checkpoint.revision)
                typeName = checkpoint.collection ?? typeName
                continue
            }
            for change in try headers(payload) {
                typeName = change.collection
                encrypted = encrypted || change.sealed
                latest = max(latest, change.revision)
                if change.isDelete {
                    live.remove(change.id)
                    deleted.insert(change.id)
                } else {
                    live.insert(change.id)
                    deleted.remove(change.id)
                }
            }
        }
        return NoDataInspection(
            engine: .json, typeName: typeName, isEncrypted: encrypted, fileSize: UInt64(data.count),
            recordCount: records, liveDocuments: live.count, deletedDocuments: deleted.count, latestRevision: latest,
            compactedThrough: floor, incompleteTailBytes: UInt64(data.endIndex - start)
        )
    }

    private struct Header: Decodable {
        let revision: UInt64
        let collection: String
        let id: String
        let isDelete: Bool
        let sealed: Bool

        private enum CodingKeys: String, CodingKey {
            case revision, collection, id, fields, sealed
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            revision = try container.decode(UInt64.self, forKey: .revision)
            collection = try container.decode(String.self, forKey: .collection)
            id = try container.decode(String.self, forKey: .id)
            sealed = container.contains(.sealed)
            let key: CodingKeys = sealed ? .sealed : .fields
            isDelete = try !container.contains(key) || container.decodeNil(forKey: key)
        }
    }

    private static func headers(_ payload: Data) throws -> [Header] {
        do {
            if payload.first == UInt8(ascii: "[") {
                return try JSONDecoder().decode([Header].self, from: payload)
            }
            return try [JSONDecoder().decode(Header.self, from: payload)]
        } catch {
            throw NoDataError.corruptLog
        }
    }

    private static func inspectProtobuf(_ data: Data) throws -> NoDataInspection {
        guard data.count >= 9 else { throw NoDataError.corruptLog }
        let encrypted = data[data.startIndex + 4] == UInt8(ascii: "F")
        let nameLength = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 5, as: UInt32.self).littleEndian })
        guard data.count >= 9 + nameLength else { throw NoDataError.corruptLog }
        let typeName = String(decoding: data[(data.startIndex + 9) ..< (data.startIndex + 9 + nameLength)], as: UTF8.self)
        var offset = 9 + nameLength
        if encrypted {
            // The sealed key check: 6-byte header, 12-byte nonce, 16-byte plaintext, 16-byte tag.
            offset += 50
        }
        var live: Set<String> = []
        var deleted: Set<String> = []
        var records = 0
        var latest: UInt64 = 0
        var floor: UInt64 = 0
        while offset + 8 <= data.count {
            let (size, checksum) = data.withUnsafeBytes {
                (Int($0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian),
                 $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).littleEndian)
            }
            guard offset + 8 + size <= data.count else { break }
            let frame = Data(data[(data.startIndex + offset + 8) ..< (data.startIndex + offset + 8 + size)])
            guard JournalChecksum.value(of: frame) == checksum else { throw NoDataError.corruptLog }
            let batch: Nodata_Storage_Batch
            do { batch = try Nodata_Storage_Batch(serializedBytes: frame) }
            catch { throw NoDataError.corruptLog }
            records += 1
            if batch.checkpointRevision != 0 {
                (latest, floor) = (batch.checkpointRevision, batch.checkpointRevision)
            }
            for record in batch.records {
                latest = max(latest, record.revision)
                if record.deleted {
                    live.remove(record.id)
                    deleted.insert(record.id)
                } else {
                    live.insert(record.id)
                    deleted.remove(record.id)
                }
            }
            offset += 8 + size
        }
        return NoDataInspection(
            engine: .protobuf, typeName: typeName, isEncrypted: encrypted, fileSize: UInt64(data.count),
            recordCount: records, liveDocuments: live.count, deletedDocuments: deleted.count, latestRevision: latest,
            compactedThrough: floor, incompleteTailBytes: UInt64(data.count - offset)
        )
    }
}

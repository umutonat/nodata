import Darwin
import Foundation

/// A rebuildable cache of the live-ID index for a journal prefix; any mismatch falls back to full replay.
struct JournalHint {
    private static let window: UInt64 = 4096

    private static func magic(encrypted: Bool) -> Data {
        Data((encrypted ? "NDHINTG\n" : "NDHINT4\n").utf8)
    }

    let collection: String
    let coveredLength: UInt64
    let state: JournalState

    static func url(for journal: URL) -> URL {
        URL(fileURLWithPath: journal.path + ".hint")
    }

    static func remove(for journal: URL) {
        try? FileManager.default.removeItem(at: url(for: journal))
    }

    static func load(
        for journal: URL, from handle: FileHandle, collection: String, cipher: JournalCipher
    ) -> JournalHint? {
        let magic = magic(encrypted: cipher.isEncrypted)
        guard let stored = try? Data(contentsOf: url(for: journal)), stored.count > magic.count + 4,
              stored.prefix(magic.count) == magic
        else { return nil }
        let sealed = Data(stored.dropFirst(magic.count).dropLast(4))
        let checksum = stored.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard JournalChecksum.value(of: sealed) == checksum, let body = try? cipher.open(sealed),
              let parsed = parse(body), parsed.hint.collection == collection,
              let length = try? handle.seekToEnd(), length >= parsed.hint.coveredLength,
              (try? fingerprint(of: handle, through: parsed.hint.coveredLength)) == parsed.fingerprint
        else { return nil }
        return parsed.hint
    }

    func write(
        for journal: URL, from handle: FileHandle, cipher: JournalCipher, protection: FileProtectionType?
    ) throws {
        var body: [UInt8] = []
        body.reserveCapacity(64 + state.locations.count * 48)
        Self.append(collection, to: &body)
        Self.append(coveredLength, to: &body)
        for value in try Self.fingerprint(of: handle, through: coveredLength) {
            Self.append(value, to: &body)
        }
        Self.append(state.revision, to: &body)
        Self.append(state.historyFloor, to: &body)
        Self.append(UInt64(state.locations.count), to: &body)
        for (id, location) in state.locations {
            Self.append(id, to: &body)
            Self.append(location.offset, to: &body)
            Self.append(UInt64(location.length), to: &body)
            Self.append(UInt64(location.position), to: &body)
            Self.append(location.revision, to: &body)
            Self.append(UInt64(location.element?.range.lowerBound ?? 0), to: &body)
            Self.append(UInt64(location.element?.range.upperBound ?? 0), to: &body)
            Self.append(UInt64(location.element?.checksum ?? 0), to: &body)
        }
        let sealed = try cipher.seal(Data(body))
        var stored = Self.magic(encrypted: cipher.isEncrypted)
        stored.append(sealed)
        withUnsafeBytes(of: JournalChecksum.value(of: sealed).littleEndian) { stored.append(contentsOf: $0) }
        let destination = Self.url(for: journal)
        let pending = try JournalReplacement.prepare(for: destination, protection: protection)
        do {
            try pending.handle.write(contentsOf: stored)
            try JournalReplacement.commit(pending, replacing: destination).handle.close()
        } catch {
            JournalReplacement.discard(pending)
            throw error
        }
    }

    /// File identity plus head and tail checksums; any rewrite or replacement changes at least one.
    private static func fingerprint(of handle: FileHandle, through length: UInt64) throws -> [UInt64] {
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0 else { throw POSIXError(.EIO) }
        let headLength = min(length, window)
        let tailStart = length - min(length, window)
        return try [
            UInt64(bitPattern: Int64(status.st_dev)), UInt64(status.st_ino),
            UInt64(checksum(of: handle, from: 0, count: headLength)),
            UInt64(checksum(of: handle, from: tailStart, count: length - tailStart)),
        ]
    }

    private static func checksum(of handle: FileHandle, from offset: UInt64, count: UInt64) throws -> UInt32 {
        _ = try handle.seek(toOffset: offset)
        let bytes = try handle.read(upToCount: Int(count)) ?? Data()
        guard bytes.count == Int(count) else { throw NoDataError.corruptLog }
        return JournalChecksum.value(of: bytes)
    }

    private static func parse(_ body: Data) -> (hint: JournalHint, fingerprint: [UInt64])? {
        body.withUnsafeBytes { raw -> (hint: JournalHint, fingerprint: [UInt64])? in
            var cursor = 0
            func integer() -> UInt64? {
                guard raw.count - cursor >= 8 else { return nil }
                defer { cursor += 8 }
                return UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: cursor, as: UInt64.self))
            }
            func string() -> String? {
                guard let count = integer(), count <= UInt64(raw.count - cursor) else { return nil }
                let start = cursor
                cursor += Int(count)
                return String(decoding: UnsafeRawBufferPointer(rebasing: raw[start ..< cursor]), as: UTF8.self)
            }
            guard let collection = string(), let covered = integer() else { return nil }
            let fingerprint = (0 ..< 4).compactMap { _ in integer() }
            guard fingerprint.count == 4, let revision = integer(), let floor = integer(), let count = integer(),
                  count <= UInt64(raw.count / 64)
            else { return nil }
            var locations: [String: RecordLocation] = [:]
            locations.reserveCapacity(Int(count))
            for _ in 0 ..< count {
                guard let id = string(), let offset = integer(), let length = integer(), let position = integer(),
                      let recordRevision = integer(), let lower = integer(), let upper = integer(),
                      let checksum = integer(), length <= UInt64(Int.max), position <= UInt64(Int.max),
                      lower <= upper, upper <= UInt64(Int.max), checksum <= UInt64(UInt32.max)
                else { return nil }
                let element = upper == 0 ? nil : ElementSpan(range: Int(lower) ..< Int(upper), checksum: UInt32(checksum))
                locations[id] = RecordLocation(
                    offset: offset, length: Int(length), position: Int(position), revision: recordRevision,
                    element: element
                )
            }
            guard cursor == raw.count, locations.count == Int(count) else { return nil }
            let state = JournalState(locations: locations, revision: revision, historyFloor: floor)
            let hint = JournalHint(collection: collection, coveredLength: covered, state: state)
            return (hint: hint, fingerprint: fingerprint)
        }
    }

    private static func append(_ value: UInt64, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private static func append(_ text: String, to bytes: inout [UInt8]) {
        let utf8 = Array(text.utf8)
        append(UInt64(utf8.count), to: &bytes)
        bytes.append(contentsOf: utf8)
    }
}

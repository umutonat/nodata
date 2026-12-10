import Foundation

/// Saved index keys for each live document, valid only for the exact journal state of the hint it was written with.
enum IndexSnapshot {
    private static let magic = Data("NDIDX2\n".utf8)

    static func url(for journal: URL) -> URL {
        URL(fileURLWithPath: journal.path + ".index")
    }

    static func remove(for journal: URL) {
        try? FileManager.default.removeItem(at: url(for: journal))
    }

    /// `signature` names the declared indexes; `revision` and `length` tie the file to one journal state.
    static func write(
        _ keysByID: [String: [[IndexKey]]], signature: String, revision: UInt64, length: UInt64,
        for journal: URL, cipher: JournalCipher, protection: FileProtectionType?
    ) throws {
        var body: [UInt8] = []
        body.reserveCapacity(64 + keysByID.count * 32)
        append(Data(signature.utf8), to: &body)
        append(revision, to: &body)
        append(length, to: &body)
        append(UInt64(keysByID.count), to: &body)
        for (id, keys) in keysByID {
            append(Data(id.utf8), to: &body)
            append(UInt64(keys.count), to: &body)
            for indexKeys in keys {
                append(UInt64(indexKeys.count), to: &body)
                for key in indexKeys {
                    guard let encoded = try? key.encoded() else {
                        remove(for: journal)
                        return
                    }
                    append(encoded, to: &body)
                }
            }
        }
        let sealed = try cipher.seal(Data(body))
        var stored = magic
        stored.append(sealed)
        withUnsafeBytes(of: JournalChecksum.value(of: sealed).littleEndian) { stored.append(contentsOf: $0) }
        let destination = url(for: journal)
        let pending = try JournalReplacement.prepare(for: destination, protection: protection)
        do {
            try pending.handle.write(contentsOf: stored)
            try JournalReplacement.commit(pending, replacing: destination).handle.close()
        } catch {
            JournalReplacement.discard(pending)
            throw error
        }
    }

    static func load(
        for journal: URL, signature: String, revision: UInt64, length: UInt64, cipher: JournalCipher
    ) -> [String: [[IndexKey]]]? {
        guard let stored = try? Data(contentsOf: url(for: journal)), stored.count > magic.count + 4,
              stored.prefix(magic.count) == magic
        else { return nil }
        let sealed = Data(stored.dropFirst(magic.count).dropLast(4))
        let checksum = stored.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard JournalChecksum.value(of: sealed) == checksum, let body = try? cipher.open(sealed) else { return nil }
        return body.withUnsafeBytes { raw -> [String: [[IndexKey]]]? in
            var cursor = 0
            func integer() -> UInt64? {
                guard raw.count - cursor >= 8 else { return nil }
                defer { cursor += 8 }
                return UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: cursor, as: UInt64.self))
            }
            func bytes() -> UnsafeRawBufferPointer? {
                guard let count = integer(), count <= UInt64(raw.count - cursor) else { return nil }
                defer { cursor += Int(count) }
                return UnsafeRawBufferPointer(rebasing: raw[cursor ..< cursor + Int(count)])
            }
            guard let storedSignature = bytes(), String(decoding: storedSignature, as: UTF8.self) == signature,
                  integer() == revision, integer() == length, let count = integer(),
                  count <= UInt64(raw.count / 16)
            else { return nil }
            var keysByID: [String: [[IndexKey]]] = [:]
            keysByID.reserveCapacity(Int(count))
            for _ in 0 ..< count {
                guard let id = bytes(), let indexCount = integer(), indexCount <= 64 else { return nil }
                var keys: [[IndexKey]] = []
                keys.reserveCapacity(Int(indexCount))
                for _ in 0 ..< indexCount {
                    guard let keyCount = integer(), keyCount <= UInt64(raw.count - cursor) else { return nil }
                    var indexKeys: [IndexKey] = []
                    indexKeys.reserveCapacity(Int(keyCount))
                    for _ in 0 ..< keyCount {
                        guard let encoded = bytes(), let key = try? IndexKey(encoded: Data(encoded)) else { return nil }
                        indexKeys.append(key)
                    }
                    keys.append(indexKeys)
                }
                keysByID[String(decoding: id, as: UTF8.self)] = keys
            }
            return cursor == raw.count && keysByID.count == Int(count) ? keysByID : nil
        }
    }

    private static func append(_ value: UInt64, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private static func append(_ data: Data, to bytes: inout [UInt8]) {
        append(UInt64(data.count), to: &bytes)
        bytes.append(contentsOf: data)
    }
}

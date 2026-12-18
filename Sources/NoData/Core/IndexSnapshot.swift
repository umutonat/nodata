import Foundation

/// Saved secondary indexes, valid only for the exact journal state they were written with. Distinct keys are stored
/// once, and each document lists codes into that table. Plain files are memory-mapped and parsed in place.
enum IndexSnapshot {
    private static let magic = Data("NDIDX3\n".utf8)

    typealias Contents = (keys: [IndexKey], documents: [(id: String, codes: [Int32])])

    static func url(for journal: URL) -> URL {
        URL(fileURLWithPath: journal.path + ".index")
    }

    static func remove(for journal: URL) {
        try? FileManager.default.removeItem(at: url(for: journal))
    }

    /// `signature` names the declared indexes; `revision` and `length` tie the file to one journal state.
    static func write(
        _ contents: Contents, signature: String, revision: UInt64, length: UInt64,
        for journal: URL, cipher: JournalCipher, protection: FileProtectionType?
    ) throws {
        var body: [UInt8] = []
        body.reserveCapacity(64 + contents.documents.count * 24)
        append(Data(signature.utf8), to: &body)
        append64(revision, to: &body)
        append64(length, to: &body)
        append32(UInt32(contents.keys.count), to: &body)
        for key in contents.keys {
            let lengthAt = body.count
            append32(0, to: &body)
            guard (try? key.encode(into: &body)) != nil else {
                remove(for: journal)
                return
            }
            let length = UInt32(body.count - lengthAt - 4).littleEndian
            withUnsafeBytes(of: length) { body.replaceSubrange(lengthAt ..< lengthAt + 4, with: $0) }
        }
        append32(UInt32(contents.documents.count), to: &body)
        for document in contents.documents {
            append32(UInt32(document.id.utf8.count), to: &body)
            body.append(contentsOf: document.id.utf8)
            append32(UInt32(document.codes.count), to: &body)
            for code in document.codes {
                append32(UInt32(bitPattern: code), to: &body)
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
    ) -> Contents? {
        guard let stored = try? Data(contentsOf: url(for: journal), options: .alwaysMapped),
              stored.count > magic.count + 4, stored.prefix(magic.count) == magic
        else { return nil }
        let sealed = stored[(stored.startIndex + magic.count) ..< (stored.endIndex - 4)]
        let checksum = stored.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard JournalChecksum.value(of: sealed) == checksum, let body = try? cipher.open(sealed) else { return nil }
        return body.withUnsafeBytes { parse($0, signature: signature, revision: revision, length: length) }
    }

    private static func parse(
        _ raw: UnsafeRawBufferPointer, signature: String, revision: UInt64, length: UInt64
    ) -> Contents? {
        var reader = BinaryReader(raw)
        func bytes() -> UnsafeRawBufferPointer? {
            reader.uint32().flatMap { reader.bytes(count: Int($0)) }
        }
        guard let storedSignature = bytes(), storedSignature.elementsEqual(signature.utf8),
              reader.uint64() == revision, reader.uint64() == length, let keyCount = reader.uint32(),
              Int(keyCount) <= raw.count / 4
        else { return nil }
        var keys: [IndexKey] = []
        keys.reserveCapacity(Int(keyCount))
        for _ in 0 ..< keyCount {
            guard let encoded = bytes(), let key = try? IndexKey(encoded: encoded) else { return nil }
            keys.append(key)
        }
        guard let documentCount = reader.uint32(), Int(documentCount) <= raw.count / 8 else { return nil }
        var documents: [(id: String, codes: [Int32])] = []
        documents.reserveCapacity(Int(documentCount))
        for _ in 0 ..< documentCount {
            guard let id = bytes(), let codeCount = reader.uint32(),
                  let codeBytes = reader.bytes(count: Int(codeCount) * 4)
            else { return nil }
            let codes = (0 ..< Int(codeCount)).map { index in
                Int32(bitPattern: UInt32(littleEndian: codeBytes.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)))
            }
            documents.append((id: String(decoding: id, as: UTF8.self), codes: codes))
        }
        return reader.isAtEnd ? (keys: keys, documents: documents) : nil
    }

    private static func append64(_ value: UInt64, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private static func append32(_ value: UInt32, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private static func append(_ data: Data, to bytes: inout [UInt8]) {
        append32(UInt32(data.count), to: &bytes)
        bytes.append(contentsOf: data)
    }
}

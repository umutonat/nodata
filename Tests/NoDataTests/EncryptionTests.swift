import CryptoKit
import Foundation
@testable import NoData
import Testing

struct EncryptionTests {
    private let secret = "plaintext-secret-marker"

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func encryptedStoreRoundTripsWithoutPlaintextOnDisk(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let encryption = try NoDataEncryption(key: SymmetricKey(size: .bits256))
        do {
            let store = try NoData<Note>(engine, at: url, encryption: encryption)
            _ = try await store.insert([(id: "1", value: note(secret)), (id: "2", value: note("other"))])
            _ = try await store.delete(id: "2")
            try await store.compact(through: store.currentRevision)
            _ = try await store.put(note(secret), id: "3")
        }
        for file in [url, JournalHint.url(for: url)] {
            let bytes = try Data(contentsOf: file)
            #expect(bytes.range(of: Data(secret.utf8)) == nil)
            #expect(bytes.range(of: Data("\"title\"".utf8)) == nil)
        }
        let reopened = try NoData<Note>(engine, at: url, encryption: encryption)
        #expect(await reopened.count == 2)
        #expect(try await reopened.get(id: "1")?.title == secret)
        #expect(try await reopened.query { $0.title == secret }.map(\.id) == ["1", "3"])
        #expect(try await reopened.changes(after: 3).map(\.id) == ["3"])
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func wrongOrMissingKeyIsRejected(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: url, encryption: NoDataEncryption(key: SymmetricKey(size: .bits256)))
            _ = try await store.put(note(secret), id: "1")
        }
        try FileManager.default.removeItem(at: JournalHint.url(for: url))
        #expect(throws: NoDataError.decryptionFailed) {
            try NoData<Note>(engine, at: url, encryption: NoDataEncryption(key: SymmetricKey(size: .bits256)))
        }
        #expect(throws: NoDataError.encryptionMismatch) {
            try NoData<Note>(engine, at: url)
        }

        let plain = temporaryURL()
        defer { try? FileManager.default.removeItem(at: plain.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(engine, at: plain)
            _ = try await store.put(note("plain"), id: "1")
        }
        #expect(throws: NoDataError.encryptionMismatch) {
            try NoData<Note>(engine, at: plain, encryption: NoDataEncryption(key: SymmetricKey(size: .bits256)))
        }
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func keyRotationRewritesRecordsOnCompaction(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let oldKey = SymmetricKey(size: .bits256)
        let newKey = SymmetricKey(size: .bits256)
        do {
            let store = try NoData<Note>(engine, at: url, encryption: NoDataEncryption(key: oldKey, keyID: 1))
            _ = try await store.put(note("before"), id: "1")
        }
        let rotation = try NoDataEncryption(key: newKey, keyID: 2, previousKeys: [1: oldKey])
        do {
            let store = try NoData<Note>(engine, at: url, encryption: rotation)
            #expect(try await store.get(id: "1")?.title == "before")
            _ = try await store.put(note("after"), id: "2")
            try await store.compact(through: store.currentRevision)
        }
        try FileManager.default.removeItem(at: JournalHint.url(for: url))
        let rotated = try NoData<Note>(engine, at: url, encryption: NoDataEncryption(key: newKey, keyID: 2))
        #expect(try await rotated.get(id: "1")?.title == "before")
        #expect(try await rotated.get(id: "2")?.title == "after")
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func encryptedBackupRestoresWithTheSameKey(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        let backup = url.deletingLastPathComponent().appendingPathComponent("backup")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let encryption = try NoDataEncryption(key: SymmetricKey(size: .bits256))
        do {
            let store = try NoData<Note>(engine, at: url, encryption: encryption)
            _ = try await store.put(note(secret), id: "1")
            try await store.backup(to: backup)
            _ = try await store.put(note("later"), id: "2")
        }
        #expect(throws: NoDataError.decryptionFailed) {
            try NoData<Note>.restore(
                from: backup, engine: engine, at: url,
                encryption: NoDataEncryption(key: SymmetricKey(size: .bits256))
            )
        }
        try NoData<Note>.restore(from: backup, engine: engine, at: url, encryption: encryption)
        let restored = try NoData<Note>(engine, at: url, encryption: encryption)
        #expect(await restored.count == 1)
        #expect(try await restored.get(id: "1")?.title == secret)
    }

    @Test func invalidKeysAreRejected() {
        #expect(throws: NoDataError.invalidEncryptionKey) {
            try NoDataEncryption(key: SymmetricKey(size: .bits128))
        }
        let key = SymmetricKey(size: .bits256)
        #expect(throws: NoDataError.invalidEncryptionKey) {
            try NoDataEncryption(key: key, keyID: 1, previousKeys: [1: key])
        }
    }

    @Test func sealedDocumentsAreBoundToTheirIDAndRevision() throws {
        let cipher = try JournalCipher(
            encryption: NoDataEncryption(key: SymmetricKey(size: .bits256)), collection: "Note"
        )
        let sealed = try cipher.sealElement(Data("doc".utf8), id: "a", revision: 3)
        #expect(try cipher.openElement(sealed, id: "a", revision: 3) == Data("doc".utf8))
        #expect(throws: NoDataError.decryptionFailed) { try cipher.openElement(sealed, id: "b", revision: 3) }
        #expect(throws: NoDataError.decryptionFailed) { try cipher.openElement(sealed, id: "a", revision: 4) }
    }

    @Test(arguments: [NoDataEngine.json, .protobuf])
    func encryptedRecordsStayIndividuallyReadableAfterReopen(_ engine: NoDataEngine) async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let encryption = try NoDataEncryption(key: SymmetricKey(size: .bits256))
        do {
            let store = try NoData<Note>(engine, at: url, encryption: encryption)
            _ = try await store.insert((0 ..< 50).map { (id: "\($0)", value: note("v\($0)")) })
            _ = try await store.delete(id: "7")
        }
        let reopened = try NoData<Note>(engine, at: url, encryption: encryption)
        for id in ["49", "0", "23", "7"] {
            #expect(try await reopened.get(id: id)?.title == (id == "7" ? nil : "v\(id)"))
        }
        #expect(try await reopened.changes(after: 50).map(\.id) == ["7"])
    }

    @Test func tamperedCiphertextIsRejected() throws {
        let cipher = try JournalCipher(
            encryption: NoDataEncryption(key: SymmetricKey(size: .bits256)), collection: "Note"
        )
        let sealed = try cipher.seal(Data("payload".utf8))
        #expect(try cipher.open(sealed) == Data("payload".utf8))
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0x01
        #expect(throws: NoDataError.decryptionFailed) { try cipher.open(tampered) }
        let foreign = try JournalCipher(encryption: cipher.encryption, collection: "Other")
        #expect(throws: NoDataError.decryptionFailed) { try foreign.open(sealed) }
    }

    private func note(_ title: String) -> Note {
        Note(title: title, tags: [], counters: [:], unsignedCounters: [:])
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("database")
    }
}

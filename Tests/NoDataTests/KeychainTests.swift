import CryptoKit
import Foundation
import NoData
import Security
import Testing

/// The data-protection Keychain needs a signed host with entitlements; unsigned `swift test` runs skip.
struct KeychainTests {
    private let keychain = NoDataKeychain(service: "NoDataTests.\(UUID().uuidString)")

    private func available() throws -> Bool {
        do {
            try keychain.save(SymmetricKey(size: .bits256), account: "probe")
            try keychain.delete("probe")
            return true
        } catch NoDataKeychainError.status(errSecMissingEntitlement) {
            return false
        }
    }

    @Test func keysPersistRotateAndOpenTheStore() async throws {
        guard try available() else { return }
        defer {
            for account in ["notes", "notes#2", "notes#current"] {
                try? keychain.delete(account)
            }
        }
        let first = try keychain.key(for: "notes")
        #expect(try keychain.key(for: "notes").withUnsafeBytes { Data($0) } == first.withUnsafeBytes { Data($0) })

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent("database")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try NoData<Note>(.protobuf, at: url, encryption: keychain.encryption(for: "notes"))
            _ = try await store.put(Note(title: "secret", tags: [], counters: [:], unsignedCounters: [:]), id: "a")
        }
        let rotated = try keychain.rotate("notes")
        do {
            let store = try NoData<Note>(.protobuf, at: url, encryption: rotated)
            try await store.compact(through: store.currentRevision)
        }
        try keychain.finishRotation(for: "notes")
        #expect(try keychain.load("notes") == nil)
        let reopened = try NoData<Note>(.protobuf, at: url, encryption: keychain.encryption(for: "notes"))
        #expect(try await reopened.get(id: "a")?.title == "secret")
    }

    @Test func rejectsKeysOfTheWrongSize() {
        #expect(throws: NoDataError.invalidEncryptionKey) {
            try keychain.save(SymmetricKey(size: .bits128), account: "short")
        }
    }
}

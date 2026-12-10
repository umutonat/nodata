import CryptoKit
import Foundation

/// Seals journal payloads as `[format][algorithm][key ID][AES-256-GCM combined box]`.
struct JournalCipher: Sendable {
    private static let format: UInt8 = 1
    private static let aes256GCM: UInt8 = 1
    private static let headerSize = 6

    let encryption: NoDataEncryption?
    private let context: Data

    init(encryption: NoDataEncryption?, collection: String) {
        self.encryption = encryption
        context = Data(collection.utf8)
    }

    var isEncrypted: Bool {
        encryption != nil
    }

    func seal(_ payload: Data) throws -> Data {
        guard let encryption, let key = encryption.keys[encryption.currentKeyID] else { return payload }
        var header = Data([Self.format, Self.aes256GCM])
        withUnsafeBytes(of: encryption.currentKeyID.littleEndian) { header.append(contentsOf: $0) }
        guard let combined = try AES.GCM.seal(payload, using: key, authenticating: header + context).combined else {
            throw NoDataError.decryptionFailed
        }
        return header + combined
    }

    func open(_ stored: Data) throws -> Data {
        guard let encryption else { return stored }
        let start = stored.startIndex
        guard stored.count > Self.headerSize, stored[start] == Self.format, stored[start + 1] == Self.aes256GCM else {
            throw NoDataError.decryptionFailed
        }
        let keyID = stored[(start + 2) ..< (start + 6)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard let key = encryption.keys[keyID] else { throw NoDataError.decryptionFailed }
        do {
            let box = try AES.GCM.SealedBox(combined: stored[(start + Self.headerSize)...])
            return try AES.GCM.open(box, using: key, authenticating: stored[start ..< (start + Self.headerSize)] + context)
        } catch {
            throw NoDataError.decryptionFailed
        }
    }

    func sealText(_ payload: Data) throws -> Data {
        encryption == nil ? payload : try seal(payload).base64EncodedData()
    }

    /// Seals one document for an element-encrypted record, binding it to its ID and revision.
    func sealElement(_ payload: Data, id: String, revision: UInt64) throws -> Data {
        guard let encryption, let key = encryption.keys[encryption.currentKeyID] else { return payload }
        var header = Data([Self.format, Self.aes256GCM])
        withUnsafeBytes(of: encryption.currentKeyID.littleEndian) { header.append(contentsOf: $0) }
        let bound = header + context + Self.binding(id: id, revision: revision)
        guard let combined = try AES.GCM.seal(payload, using: key, authenticating: bound).combined else {
            throw NoDataError.decryptionFailed
        }
        return header + combined
    }

    func openElement(_ stored: Data, id: String, revision: UInt64) throws -> Data {
        guard let encryption else { return stored }
        let start = stored.startIndex
        guard stored.count > Self.headerSize, stored[start] == Self.format, stored[start + 1] == Self.aes256GCM else {
            throw NoDataError.decryptionFailed
        }
        let keyID = stored[(start + 2) ..< (start + 6)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard let key = encryption.keys[keyID] else { throw NoDataError.decryptionFailed }
        let header = stored[start ..< (start + Self.headerSize)]
        do {
            let box = try AES.GCM.SealedBox(combined: stored[(start + Self.headerSize)...])
            return try AES.GCM.open(box, using: key, authenticating: header + context + Self.binding(id: id, revision: revision))
        } catch {
            throw NoDataError.decryptionFailed
        }
    }

    private static func binding(id: String, revision: UInt64) -> Data {
        var data = Data(id.utf8)
        data.append(0)
        withUnsafeBytes(of: revision.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    func openText(_ stored: Data) throws -> Data {
        let isPlaintext = stored.first == UInt8(ascii: "{") || stored.first == UInt8(ascii: "[")
        guard encryption != nil else {
            guard isPlaintext else { throw NoDataError.encryptionMismatch }
            return stored
        }
        guard !isPlaintext, let envelope = Data(base64Encoded: stored) else { throw NoDataError.encryptionMismatch }
        return try open(envelope)
    }
}

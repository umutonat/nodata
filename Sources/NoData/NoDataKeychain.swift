import CryptoKit
import Foundation
import Security

/// Stores 256-bit encryption keys as generic-password items in the Keychain.
/// Keys are device-only (`ThisDeviceOnly`), so they are never synced or restored to another device.
public struct NoDataKeychain: Sendable {
    public typealias Accessibility = NoDataKeychainAccessibility

    public let service: String
    /// A shared Keychain access group, for app groups and extensions; `nil` uses the app's default group.
    public let accessGroup: String?

    public init(service: String = "NoData", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    /// Returns the key stored for `account`, creating and saving a new random key if there is none.
    /// `.afterFirstUnlock` lets background work open the store; use `.whenUnlocked` to match `.complete` file protection.
    public func key(for account: String, accessibility: Accessibility = .afterFirstUnlock) throws -> SymmetricKey {
        if let existing = try load(account) {
            return existing
        }
        let key = SymmetricKey(size: .bits256)
        do {
            try save(key, account: account, accessibility: accessibility)
            return key
        } catch NoDataKeychainError.status(errSecDuplicateItem) {
            // Another process saved a key first; use that one so both open the same store.
            guard let existing = try load(account) else { throw NoDataKeychainError.status(errSecItemNotFound) }
            return existing
        }
    }

    /// Returns the key stored for `account`, or `nil`.
    public func load(_ account: String) throws -> SymmetricKey? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else { throw NoDataKeychainError.status(status) }
        guard data.count == 32 else { throw NoDataError.invalidEncryptionKey }
        return SymmetricKey(data: data)
    }

    /// Saves `key` for `account`; throws `NoDataKeychainError.status(errSecDuplicateItem)` if one exists.
    public func save(_ key: SymmetricKey, account: String, accessibility: Accessibility = .afterFirstUnlock) throws {
        guard key.bitCount == 256 else { throw NoDataError.invalidEncryptionKey }
        var query = baseQuery(account)
        query[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        query[kSecAttrAccessible as String] = accessibility.attribute
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw NoDataKeychainError.status(status) }
    }

    /// Deletes the key for `account`. Data encrypted with it can no longer be read.
    public func delete(_ account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NoDataKeychainError.status(status) }
    }

    /// Creates a new current key and keeps the old one as a previous key. Open the store with the returned
    /// encryption, compact it so every record uses the new key, then call `finishRotation(for:)`.
    public func rotate(
        _ account: String, accessibility: Accessibility = .afterFirstUnlock
    ) throws -> NoDataEncryption {
        let current = try encryption(for: account, accessibility: accessibility)
        let next = SymmetricKey(size: .bits256)
        let nextID = (current.keys.keys.max() ?? 0) + 1
        // A rotation interrupted before it switched keys can leave an unused key here; nothing was sealed with it.
        try delete(Self.keyAccount(account, nextID))
        try save(next, account: Self.keyAccount(account, nextID), accessibility: accessibility)
        try replace(
            withUnsafeBytes(of: nextID.littleEndian) { Data($0) }, account: Self.currentAccount(account),
            accessibility: accessibility
        )
        return try encryption(for: account, accessibility: accessibility)
    }

    /// Deletes every key for `account` except the current one, after compaction has rewritten the store.
    public func finishRotation(for account: String) throws {
        let current = try currentKeyID(account) ?? 1
        for id in 1 ..< current {
            try delete(Self.keyAccount(account, id))
        }
    }

    /// The store encryption for `account`: its current key plus any keys kept from earlier rotations.
    /// Creates the first key when none exists.
    public func encryption(
        for account: String, accessibility: Accessibility = .afterFirstUnlock
    ) throws -> NoDataEncryption {
        let currentID = try currentKeyID(account) ?? 1
        let current = currentID == 1
            ? try key(for: Self.keyAccount(account, 1), accessibility: accessibility)
            : try load(Self.keyAccount(account, currentID))
        guard let current else { throw NoDataKeychainError.status(errSecItemNotFound) }
        var previous: [UInt32: SymmetricKey] = [:]
        for id in 1 ..< currentID {
            previous[id] = try load(Self.keyAccount(account, id))
        }
        return try NoDataEncryption(key: current, keyID: currentID, previousKeys: previous)
    }

    private func currentKeyID(_ account: String) throws -> UInt32? {
        var query = baseQuery(Self.currentAccount(account))
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 4 else {
            throw NoDataKeychainError.status(status)
        }
        return data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    private func replace(_ data: Data, account: String, accessibility: Accessibility) throws {
        try delete(account)
        var query = baseQuery(account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = accessibility.attribute
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw NoDataKeychainError.status(status) }
    }

    private static func keyAccount(_ account: String, _ id: UInt32) -> String {
        id == 1 ? account : "\(account)#\(id)"
    }

    private static func currentAccount(_ account: String) -> String {
        "\(account)#current"
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}

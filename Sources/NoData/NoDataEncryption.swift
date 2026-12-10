import CryptoKit

public struct NoDataEncryption: Sendable {
    let currentKeyID: UInt32
    let keys: [UInt32: SymmetricKey]

    /// `previousKeys` keep older records readable; compaction rewrites them with `key`.
    public init(key: SymmetricKey, keyID: UInt32 = 1, previousKeys: [UInt32: SymmetricKey] = [:]) throws {
        guard key.bitCount == 256, previousKeys[keyID] == nil,
              previousKeys.values.allSatisfy({ $0.bitCount == 256 })
        else { throw NoDataError.invalidEncryptionKey }
        currentKeyID = keyID
        keys = previousKeys.merging([keyID: key]) { _, current in current }
    }
}

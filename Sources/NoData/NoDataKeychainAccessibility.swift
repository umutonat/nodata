import Security

/// When a stored key can be read. Both choices keep the key on this device only.
public enum NoDataKeychainAccessibility: Sendable {
    case whenUnlocked
    case afterFirstUnlock

    var attribute: CFString {
        switch self {
        case .whenUnlocked: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }
}

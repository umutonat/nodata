import Foundation
import Security

public enum NoDataKeychainError: Error, Equatable, LocalizedError {
    /// A Keychain call failed with this `OSStatus`.
    case status(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .status(status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown error"
            return "Keychain error \(status): \(message)"
        }
    }
}

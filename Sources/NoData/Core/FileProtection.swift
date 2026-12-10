import Foundation

enum FileProtection {
    static func apply(_ protection: FileProtectionType?, to url: URL) throws {
        #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
            guard let protection else { return }
            try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        #endif
    }
}

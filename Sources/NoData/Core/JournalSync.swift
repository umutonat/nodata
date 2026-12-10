import Foundation

enum JournalSync {
    /// Runs off the store's actor so other writers can append while the disk flushes.
    @concurrent
    static func synchronize(
        _ handle: FileHandle, failure: (@Sendable (JournalFaultPoint) throws -> Void)?
    ) async -> (any Error)? {
        do {
            try failure?(.beforeFileSync)
            try handle.synchronize()
            return nil
        } catch {
            return error
        }
    }
}

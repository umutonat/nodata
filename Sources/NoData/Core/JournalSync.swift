import Foundation

enum JournalSync {
    /// Runs off the store's actor so other writers can append while the disk flushes.
    @concurrent
    static func synchronize(
        _ handle: FileHandle, durability: NoDataDurability, failure: (@Sendable (JournalFaultPoint) throws -> Void)?
    ) async -> (any Error)? {
        do {
            try failure?(.beforeFileSync)
            try Signposts.interval("Sync") { try flush(handle, durability) }
            return nil
        } catch {
            return error
        }
    }

    static func flush(_ handle: FileHandle, _ durability: NoDataDurability) throws {
        let command: Int32
        switch durability {
        case .standard:
            try handle.synchronize()
            return
        case .barrier: command = F_BARRIERFSYNC
        case .full: command = F_FULLFSYNC
        }
        // File systems without these commands fall back to fsync.
        if fcntl(handle.fileDescriptor, command) == -1 {
            try handle.synchronize()
        }
    }
}

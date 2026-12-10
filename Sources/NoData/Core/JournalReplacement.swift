import Darwin
import Foundation

enum JournalReplacement {
    static func prepare(
        for url: URL, protection: FileProtectionType? = nil
    ) throws -> (url: URL, handle: FileHandle) {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(temporary.path, O_RDWR | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let pending = (url: temporary, handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
        do {
            try FileProtection.apply(protection, to: temporary)
        } catch {
            discard(pending)
            throw error
        }
        return pending
    }

    static func commit(
        _ pending: (url: URL, handle: FileHandle), replacing url: URL,
        failure: (@Sendable (JournalFaultPoint) throws -> Void)? = nil
    ) throws -> JournalCommit {
        try pending.handle.synchronize()
        _ = try pending.handle.seekToEnd()
        try failure?(.beforeRename)
        guard Darwin.rename(pending.url.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let directorySynced: Bool
        do {
            try failure?(.beforeDirectorySync)
            try syncDirectory(at: url)
            directorySynced = true
        } catch {
            directorySynced = false
        }
        return JournalCommit(handle: pending.handle, directorySynced: directorySynced)
    }

    static func syncDirectory(at url: URL) throws {
        let directory = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(directory) }
        let result = Darwin.fsync(directory)
        let code = errno
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }

    static func discard(_ pending: (url: URL, handle: FileHandle)) {
        try? pending.handle.close()
        try? FileManager.default.removeItem(at: pending.url)
    }

    /// Deletes temp files a killed process left for `url` or its hint; call only while holding the writer lock.
    static func removeAbandoned(for url: URL) {
        let directory = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent)."
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(prefix) && (name.hasSuffix(".tmp") || name.hasSuffix(".tmp.lock")) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

enum JournalFaultPoint: Equatable, Sendable {
    case beforeWrite
    case beforeFileSync
    case beforeRollback
    case beforeRename
    case beforeDirectorySync
}

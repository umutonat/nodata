/// An appended write awaiting its fsync, with what is needed to publish it or undo it.
struct PendingCommit<Value: Sendable> {
    let offset: UInt64
    let previousRevision: UInt64
    let previousLocations: [(id: String, location: RecordLocation?)]
    let indexUpdates: [SecondaryIndexes<Value>.Update]
    let changes: [NoDataChange<Value>]
}

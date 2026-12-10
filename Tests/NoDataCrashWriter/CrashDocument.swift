struct CrashDocument: Codable, Equatable, Sendable {
    /// The revision this value was written at, so verification can match it against the store.
    let revision: UInt64
    let payload: String
}

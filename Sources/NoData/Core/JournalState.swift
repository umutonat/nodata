struct JournalState {
    var locations: [String: RecordLocation] = [:]
    var revision: UInt64 = 0
    var historyFloor: UInt64 = 0
}

struct JournalState {
    var locations: DocumentTable = [:]
    var revision: UInt64 = 0
    var historyFloor: UInt64 = 0
}

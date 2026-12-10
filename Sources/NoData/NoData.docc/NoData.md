# ``NoData``

A local document store for Codable Swift values, written in Swift, with JSON and protobuf journals.

## Overview

Create a ``NoData`` store for any `Codable & Sendable` struct, then put, get, query, and observe documents by ID.
Every write is a revisioned, checksummed journal record, so history can be paged and synchronized later.

```swift
struct Note: Codable, Sendable {
    var title: String
    var priority: Int
}

let notes = try NoData<Note>(.protobuf, indexes: [NoDataIndex(\.priority)])
try await notes.put(Note(title: "Ship", priority: 1), id: "ship")
let urgent = try await notes.query(index: "\\Note.priority", in: ...1)
```

## Topics

### Stores

- ``NoData``
- ``NoDataEngine``
- ``NoDataDurability``
- ``NoDataEncryption``

### Indexes and queries

- ``NoDataIndex``
- ``NoDataCompoundKey``
- ``NoDataDocument``

### Writes and history

- ``NoDataTransaction``
- ``WriteReceipt``
- ``NoDataChange``

### SwiftUI

- ``NoDataResults``

### Diagnostics

- ``NoDataInspection``
- ``NoDataError``

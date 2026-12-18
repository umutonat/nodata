# NoData

NoData is a Swift-only local document database for iOS 17+, watchOS 10+, and macOS 14+. Define a `Codable & Sendable` struct, choose a storage engine, and use the same typed API on each platform. No SQL engine or backend is required.

## Add the package

Requires Swift 6.4+. In Xcode, add this directory as a local package dependency and link the `NoData` library. In another Swift package, add `.package(path: "../nodata")` to `dependencies` and `.product(name: "NoData", package: "nodata")` to your target's dependencies; adjust the relative path for your project.

## Quick start

```swift
import NoData

struct Note: Codable, Sendable {
    var title: String
    let tags: [String]
}

let store = try NoData<Note>(.json) // Or .protobuf
let note = Note(title: "Ideas", tags: ["swift"])
let receipt = try await store.put(note, id: "note-1")
let saved = try await store.get(id: "note-1")
let inserted = try await store.insert([(id: "note-2", value: Note(title: "More", tags: ["swift"]))])
let matches = try await store.query { $0.tags.contains("swift") }
let updated = try await store.update(id: "note-1") { $0.title = "Ready" }
let changes = try await store.changes(after: 0)
let removed = try await store.delete(ids: ["note-1", "note-2"])
```

`NoData<Note>()` defaults to `.json`. Pass `.protobuf` to use the binary store instead. These are separate databases, not synchronized copies of each other. Both accept plain Swift structs; you do not need `.proto` files, generated types, or a direct SwiftProtobuf import.

## Operations

| Method | Behavior |
| --- | --- |
| `put(_:id:)` | Upsert one document; returns its ID and local revision. |
| `insert(_:)` | Insert an array of `(id, value)` pairs; rejects existing or duplicate IDs. |
| `get(id:)`, `all()` | Fetch one document or all documents as typed values. Missing IDs return `nil`. |
| `query(_:)` | Run a `#Predicate`; uses a matching key-path index when possible, otherwise scans. Returns `(id, value)` pairs in ID order. |
| `query(where:)` | Decode a full scan in bounded parallel batches; return matching `(id, value)` pairs in ID order. |
| `forEach(where:visit:)` | Process matches without retaining a result array. |
| `update(id:mutate:)`, `update(ids:mutate:)` | Mutate one or several typed values; batch updates validate before writing. |
| `delete(id:)`, `delete(ids:)`, `deleteAll()` | Remove documents and return whether/how many were deleted. |
| `changes(after:limit:)`, `forEachChange(after:visit:)` | Read typed changes by local revision; `value == nil` means deleted. Pages default to 256 changes; the visitor streams without accumulating a page. |
| `observe()` | Receive committed typed changes as a live `AsyncThrowingStream`. |
| `observe(after:)` | Atomically replay up to 256 pending revisions, then continue with live changes. |
| `transaction(_:)` | Commit several puts and deletes as one record, or none if the closure throws. |
| `put(_:id:ifRevision:)`, `delete(id:ifRevision:)` | Write only if the document is still at the expected revision; `0` means it must not exist. |
| `revision(of:)` | Return a document's current revision, or `nil` if it does not exist. |
| `query(index:equals:)` | Look up documents through a declared index; returns `(id, value)` pairs in ID order. |
| `query(index:in:order:limit:offset:)`, `query(index:order:limit:offset:)` | Range scan or sort through an index; results are ordered by key, then ID. |
| `count(index:equals:)`, `count(index:in:)` | Count indexed matches without reading documents. |
| `search(index:matching:prefix:)` | Find documents containing every word, through a `.words` index. |
| `results(where:)`, `results(_:)`, `NoDataResults` | Live query results as an `AsyncThrowingStream` or an `@Observable` model for SwiftUI. |
| `get(ids:)`, `ids()`, `put(_:)` | Read several documents, list IDs, or upsert several documents as one record. |
| `migrate(from:batchSize:transform:)` | Copy another store's documents into this one, converting each value. |
| `NoDataInspection.inspect(_:)` | Summarize a database file without its type or key; also available as the `nodata-inspect` tool. |
| `compact(through:)` | Replace acknowledged history with a snapshot of live documents. |
| `backup(to:)` | Copy and validate a committed snapshot without overwriting an existing backup. |
| `NoData<T>.restore(from:engine:at:encryption:fileProtection:)` | Validate and replace a closed database file from a backup. |

Revisions are local ordering markers, not globally unique sync versions. Backend synchronization is not implemented.

## Transactions and conditional writes

A transaction buffers puts and deletes, then commits them as one checksummed record: after a crash, either all of them are visible or none are. Reads inside the closure see the transaction's own pending writes.

```swift
try await store.transaction { transaction in
    guard var note = try transaction.get(id: "note-1") else { return }
    note.title = "Moved"
    try transaction.put(note, id: "note-1")
    try transaction.delete(id: "note-2")
}
```

The closure is synchronous and cannot `await`, so no other write can interleave with it. If it throws, nothing is written. Call `transaction.expect(id:revision:)` inside it to abort with `NoDataError.revisionConflict` when a document changed since you last read it.

For a single document, `put(_:id:ifRevision:)` and `delete(id:ifRevision:)` do the same check:

```swift
let revision = await store.revision(of: "note-1") ?? 0
try await store.put(updated, id: "note-1", ifRevision: revision)
```

A revision of `0` means the document must not exist yet. Transactions cover one store; there are no transactions across Swift types or files.

## Indexes

Declare key-path indexes when creating the store, then query with `#Predicate`. NoData picks a matching index automatically:

```swift
let store = try NoData<Note>(indexes: [NoDataIndex(\Note.title), .elements(\Note.tags)])
let tagged = try await store.query(#Predicate { $0.tags.contains("swift") && $0.title != "Draft" })
```

An index is used for `property == value`, a comparison such as `property < value` or `value <= property`, `string.starts(with: prefix)`, or `array.contains(value)` on an indexed key path, including nested paths such as `\.metadata.region`. Comparisons on the same property combine into one range. In an `&&` chain, every indexed part narrows the candidates and the other parts are checked afterwards; an `||` uses indexes only when both sides can. NoData then evaluates the whole predicate on just those candidates. Anything else, such as `!=` or other string matching, still returns correct results through a full scan. `.elements` indexes each element of an array. Index values must be `Hashable`, and the value in the predicate must have the same type as the property.

Indexes can also be declared with a name and closure, then queried by name:

```swift
let store = try NoData<Note>(indexes: [NoDataIndex("title") { $0.title }])
let notes = try await store.query(index: "title", equals: "Ideas")
```

Closure indexes are not used by `#Predicate` queries. Index names must be unique (`NoDataError.invalidIndex`), and querying an undeclared name throws `NoDataError.unknownIndex`.

Indexes are ordered, so they also serve ranges, sorting, paging, and counts. Key-path indexes are named after their key path unless you pass `name:`:

```swift
let store = try NoData<Ticket>(indexes: [
    NoDataIndex(\.due),
    NoDataIndex(\.email, unique: true),
    NoDataIndex("project-priority") { NoDataCompoundKey($0.project, $0.priority) },
    .words("title") { $0.title },
])
let soon = try await store.query(index: "\\Ticket.due", in: now ..< nextWeek, limit: 20)
let newest = try await store.query(index: "\\Ticket.due", order: .reverse, limit: 10)
let open = try await store.count(index: "\\Ticket.due", in: now...)
let top = try await store.query(index: "project-priority", in: NoDataCompoundKey("ios", 0) ..< NoDataCompoundKey("ios", 3))
let found = try await store.search(index: "title", matching: "crash laun", prefix: true)
```

- Results are ordered by key and then by ID. `offset` skips results before `limit` applies. A range only matches keys of the same type as its bounds.
- `unique: true` rejects a write that would give two documents the same key with `NoDataError.uniqueConstraintViolated`. Unique indexes are built before the first write after opening, and checked against the final state of each batch or transaction, so swapping keys in one transaction works.
- `NoDataCompoundKey` combines several values into one key, compared value by value, for equality and prefix-style ranges over several properties.
- `.words` indexes the words of a text, ignoring case, accents, and punctuation. `search` returns documents containing every word; with `prefix: true`, the last word also matches longer words it begins, for search as you type. It is a word index, not ranked full-text search.

The first indexed query builds the indexes with one full scan; after that, every committed write keeps them current, and a failed write leaves them unchanged. When the store closes, built indexes are saved to a `.index` file next to the database and loaded on the next open, so they do not need rebuilding. A saved index is used only if it exactly matches the database file and the declared indexes; otherwise it is ignored and rebuilt. Index values of type `String`, `Int`, `Int64`, `UInt64`, `Bool`, `Double`, `UUID`, `Date`, or a `NoDataCompoundKey` of these can be saved; indexes with other value types are rebuilt after each open. Index key closures must be deterministic. Once an index is built, each write also computes the new document's keys, which adds a little time per write.

## Encryption and file protection

Pass a 256-bit key to encrypt every record and the index cache file with AES-256-GCM:

```swift
let keychain = NoDataKeychain()
let store = try NoData<Note>(encryption: keychain.encryption(for: "notes"), fileProtection: .complete)
```

`NoDataKeychain` creates a random key on first use and stores it as a device-only Keychain item (`ThisDeviceOnly`), so it is never synced or restored to another device. Pass `accessGroup:` to share keys with app extensions, and `accessibility: .whenUnlocked` to match `.complete` file protection; the default, `.afterFirstUnlock`, lets background work open the store. Deleting the key with `delete(_:)` makes the data unreadable. You can also manage keys yourself and pass `NoDataEncryption(key:)` directly. The Keychain needs a signed app with the Keychain entitlement; unsigned command-line tools get `errSecMissingEntitlement`.

- Each document is encrypted separately, so reading one document decrypts only that document. IDs and revisions stay unencrypted so the store can index and replay without the key; document contents do not.
- Encryption also detects tampering: a modified record, or a document copied to another ID, revision, or store, throws `NoDataError.decryptionFailed`, as does a wrong key.
- Opening an encrypted file without encryption configured, or a plain file with it, throws `NoDataError.encryptionMismatch`. Existing data is not converted: to encrypt an existing store, read its documents and write them into a new encrypted store.
- Backups stay encrypted with the store's key, and `restore` needs the same key.
- To rotate keys, call `keychain.rotate("notes")` and open the store with the encryption it returns, or pass `NoDataEncryption(key: newKey, keyID: 2, previousKeys: [1: oldKey])` yourself. New writes use the new key, and the next `compact(through:)` rewrites everything with it. Then call `keychain.finishRotation(for: "notes")` to delete the old keys.
- AES-256 is considered safe against quantum computers. Each record stores its algorithm and key IDs, so the format can adopt new algorithms later.
- `fileProtection` applies OS data protection to the database, index cache, and backup files on iOS and watchOS. It has no effect on macOS. With `.complete`, the store cannot be read or written while the device is locked.

## Read change pages

`changes(after:limit:)` returns at most `limit` changes (256 by default). Save the last processed revision as your cursor and request the next page after it. A zero or negative limit throws `NoDataError.invalidPageSize`.

```swift
var cursor: UInt64 = 0
while true {
    let page = try await store.changes(after: cursor, limit: 128)
    guard !page.isEmpty else { break }
    for change in page {
        try await process(change)
        cursor = change.revision
    }
}
```

A page with fewer than `limit` entries is not a permanent end of the feed; more writes may arrive later. Individual documents and protobuf batches still have their own size limits, so paging bounds the number of returned changes, not total bytes or scan time. `forEachChange(after:visit:)` streams historical changes when retaining even one page is undesirable.

## Observe changes

Subscribe before making writes to receive live updates on either engine:

```swift
let stream = await store.observe()
let observation = Task {
    do {
        for try await change in stream {
            print(change.id, change.revision, change.value as Any)
        }
    } catch {
        print(error)
    }
}
```

Keep the task for as long as the view or service needs updates, then call `observation.cancel()`. `observe()` is live-only. To resume without a gap after revision `cursor`, use `try await store.observe(after: cursor)`: it replays pending events and registers live delivery in one actor operation. An observer buffers at most 256 events. If the backlog or consumer lag exceeds that limit, the stream throws `NoDataError.observerOverflow`; use `changes(after:limit:)` or `forEachChange(after:visit:)` to catch up, then subscribe again from the last handled revision. Writes can arrive during catch-up; handle another overflow and retry as needed. If history was compacted past the cursor, `NoDataError.historyPruned` means you must rebuild state from `all()`. Events are local writes committed by this store, not backend synchronization.

## Live results and SwiftUI

`results(where:)` and `results(_:)` yield the matching documents now and again after every commit that changes them, in ID order. A `#Predicate` uses an index for the first read when it can. If the stream falls behind, it re-reads instead of failing. For SwiftUI, `NoDataResults` wraps a live query in an `@Observable` model that updates on the main actor:

```swift
struct NotesView: View {
    @State private var results: NoDataResults<Note>

    init(store: NoData<Note>) {
        _results = State(initialValue: NoDataResults(store, matching: #Predicate { $0.tags.contains("swift") }))
    }

    var body: some View {
        List(results.documents) { document in Text(document.value.title) }
    }
}
```

Each update re-evaluates only the changed documents and skips writes that leave the results unchanged, but publishes the whole result array, so keep live results to sets you would display. Like `observe()`, an active live result blocks compaction.

## Migrate between types, engines, or keys

`migrate(from:batchSize:transform:)` copies every document from another store in bounded batches. Return the converted value, or `nil` to drop a document:

```swift
let old = try NoData<NoteV1>(.json, at: oldURL)
let new = try NoData<Note>(.protobuf, at: newURL, encryption: NoDataEncryption(key: key))
try await new.migrate(from: old) { id, note in Note(title: note.title, tags: note.tags) }
```

Use it to change a stored type, rename a type while the old one still exists, switch engines, or encrypt an existing store. History is not copied: documents get new revisions in the target. The source is left unchanged; delete it after checking the result. Fields that only gain defaults or new optional properties need no migration, because `Codable` decoding handles them.

## Compact acknowledged history

Compaction keeps the current documents and next revision while dropping earlier change history. Only call it after you no longer need **all** changes through the current revision, for example after an external sync adapter has acknowledged them:

```swift
let latest = await store.currentRevision
try await store.compact(through: latest)
```

Compaction requires exactly the current revision and no active live observers. It atomically replaces the journal with a checksummed snapshot and records `oldestAvailableRevision`. Calls to `changes(after:)` or `observe(after:)` below that floor throw `historyPruned`. New JSON checkpoints record the stored type even when no documents remain; older checkpoints without any live records lack that type marker. Compaction does not bound the live-ID index, which still grows with the number of live documents.

If you never need change history, let the store compact itself:

```swift
let store = try NoData<Note>(compaction: .automatic(wasteRatio: 0.5, minimumBytes: 4 << 20))
```

Every 256 writes it checks whether the file is at least `minimumBytes` and more than `wasteRatio` of it holds overwritten or deleted documents, and compacts if so. The check is cheap because the store tracks how many bytes live documents occupy. Automatic compaction drops history like manual compaction does, and it is skipped while observers or live results are active.

## Back up and restore

`backup(to:)` runs on the store actor, synchronizes committed writes, copies the journal in bounded chunks, and validates the copy. Choose a new destination path; an existing file returns `NoDataError.backupAlreadyExists` and is never replaced. Keep backups somewhere separate from the live file and retain a known-good copy before risky maintenance.

```swift
let backupURL = archiveDirectory.appendingPathComponent("notes-backup.ndjson")
try await store.backup(to: backupURL)
```

To restore, release every store using the destination and backup files first, then call the static API **before** opening a replacement store. Restore validates a temporary copy against the requested engine and Swift type before replacing the destination; a corrupt or incomplete backup leaves the previous database intact. Unlike ordinary reopen, restore rejects backups that would need to discard an incomplete trailing write. Restoring an older backup rolls back subsequent writes. Keep the original backup for future recovery.

```swift
try NoData<Note>.restore(from: backupURL, engine: .json, at: databaseURL)
let restored = try NoData<Note>(.json, at: databaseURL)
```

Omit `at:` to restore to that type's default path. Match `engine:` to the backup's engine (the default is `.json`). A live writer on either path causes `NoDataError.storeAlreadyOpen`.

`NoDataError.durabilityUncertain` means a backup, restore, or compaction may already have completed its file replacement, but the parent directory could not be synchronized. Do not assume the operation rolled back or blindly retry it; inspect the resulting file and reopen it to determine the state. File and directory synchronization improve crash durability but cannot promise survival of every power loss or storage failure.

## Crash safety

A write returns only after its record is synchronized to disk. Writes that arrive together share one disk sync (group commit), so many concurrent writers are faster than one sync each; a single writer is unaffected. Reads, counts, and change feeds wait for pending syncs, so they never show a write that could still be lost. If a shared sync fails, every write in that group throws and is rolled back.

If the app crashes or is killed, reopening keeps every write that had returned and discards writes that had not. An opt-in test verifies this by killing a writer process, including during concurrent writes, at random points; see [CONTRIBUTING.md](CONTRIBUTING.md).

If a failed write cannot be undone, it throws `NoDataError.rollbackFailed`. The store then rejects further writes until it is reopened, and reopening discards the partial write.

By default, a write is acknowledged after `fsync`, which survives app crashes. On Apple platforms the drive may still hold that write in its cache during a sudden power loss. Pass `durability: .barrier` to keep writes in order across power loss, or `.full` to flush the drive cache before each acknowledgment (`F_FULLFSYNC`). `.full` makes every sync much slower; group commit shares that cost among concurrent writers.

## Diagnostics

`NoDataInspection.inspect(url)` reads a database file without the writer lock, the Swift type, or the encryption key, and reports the engine, stored type, encryption, record and document counts, revisions, compaction floor, and any incomplete tail. The same summary is available from the command line:

```sh
swift run nodata-inspect path/to/store.pbdb
```

Store operations emit signpost intervals (subsystem `NoData`, Points of Interest) for syncs, candidate reads, index builds, and compaction, so they appear in Instruments alongside your app's work.

## Storage and limits

- Each Swift type gets an Application Support directory under `NoData/<encoded type>/`. JSON uses `store.ndjson`; protobuf uses `store.pbdb`. Pass `at: URL` to choose a file yourself. Renaming or moving a Swift type changes its storage identity, even with an explicit file URL. Migrate while the old type remains available, with `migrate(from:batchSize:transform:)`. Backup/restore does not rename a stored type.
- Writes are actor-serialized and synchronized to disk. Opening a second writer for the same file throws `NoDataError.storeAlreadyOpen`; external programs that ignore advisory locks are not supported.
- Document bodies load on demand, while an index of live IDs and recently decoded batches remain in memory. Each document's location includes a checksum of its own bytes, so a point read loads, verifies, and (for encrypted stores) decrypts just that document instead of its whole batch. Opening loads a `.hint` cache of that index and replays only records written after it; a missing, damaged, or outdated hint is ignored and the whole log is replayed instead. Predicate queries decode independent batches in parallel (one worker per performance core, at least four and at most 16, on macOS/iOS; one on watchOS) but still scan every live document; use declared indexes for fast lookups. Indexed queries read only matching documents, in file order and in parallel. Protobuf documents decode directly into your type from the stored bytes, and large inserts encode on several workers. In memory, each live document costs about 75 bytes (IDs longer than 15 UTF-8 bytes add their own allocation), and about 15 more bytes for one declared index once built (measured with 200,000 documents; see below). Each ID is stored once and shared by the indexes. A saved index is loaded the first time an index is used, not when the store opens. `forEach(where:visit:)` remains a single-worker streaming scan. Acknowledged history can be compacted as described above.
- To bound the live-ID index on memory-constrained devices, pass `maximumLiveDocuments:` when creating `NoData<T>`. It must be positive, and the limit is enforced on both writes and reopen, including compacted snapshots. The default is unlimited; a limit does not bound payload size or the result returned by `all()`.
- Protobuf stores can compress each document with `compression: .lzfse` or `.zlib`, using Apple's Compression framework. Documents that would not shrink, or are smaller than 96 bytes, are stored as-is. Compression can be switched on or off at any time; each document records whether it is compressed. On the test's repetitive text documents it saved 40 to 55%; it does not apply to JSON stores, which stay human-readable.
- Protobuf updates through `update(id:mutate:)` and `update(ids:mutate:)` write only the changed top-level properties when a document is at least 1 KB and the change is less than half its size. Reads rebuild the document from up to eight such patches; compaction writes the full document again. Nested properties are replaced whole, and an update that removes a property writes the whole document.
- Deletes leave revisioned tombstones. Protobuf `deleteAll()` may commit multiple bounded batches, so an I/O failure can leave a partial deletion; calling it again safely finishes the remainder. Each protobuf batch is limited to 16 MiB and each JSON record (one write or batch) to 1 GiB.
- Each committed JSON record and protobuf frame includes a CRC32 checksum. Reopening discards an incomplete trailing write; a complete record with a bad checksum throws `NoDataError.corruptLog` rather than returning altered data. To recover, close every store using that file and restore a known-good backup at the same path. Do not remove a corrupt record by hand: later revisions and tombstones may depend on it. CRC32 detects accidental corruption; enable encryption to also detect tampering.

## License

NoData is licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE).

## Performance benchmark

The performance test is opt-in; ordinary `swift test` runs stay quick. Run a small smoke test or the full 1,000,000-document test from the package root:

```sh
NODATA_PERFORMANCE_TEST=1 NODATA_BENCHMARK_COUNT=1000 swift test --filter millionDocumentBenchmark
NODATA_PERFORMANCE_TEST=1 swift test -c release --filter millionDocumentBenchmark
NODATA_PROTOBUF_PERFORMANCE_TEST=1 NODATA_BENCHMARK_COUNT=1000 swift test --filter millionProtobufDocuments
NODATA_PROTOBUF_PERFORMANCE_TEST=1 swift test -c release --filter millionProtobufDocuments
NODATA_QUERY_STORE="$PWD/.build/performance/<run-id>/store.ndjson" swift test -c release --filter existingStoreQueryBenchmark
```

Per-call costs through the public API are measured separately with `NODATA_OPERATION_BENCHMARK=1 swift test -c release --filter OperationBenchmarks`, and decode costs with `--filter CodecBenchmarks`.

The million-document benchmarks exercise the concrete stores directly, not the `NoData<T>` wrapper. JSON runs write a valid JSON array to `.build/performance/<run-id>/documents.json` and a `store.ndjson` database file; protobuf runs write `store.pbdb` under their own run directory. Both use the same deterministic `BenchmarkDocument` with nested `BenchmarkMetadata` and `BenchmarkDetails` structs, inserting in batches of 2,000, with one declared index on `number`. JSON fixture generation is timed separately from database insertion. Both runs report 1,000 point reads, a full predicate query through nested details, building the index, 1,000 indexed lookups, 1,000 field updates, 1,000 deletions, a full reopen without the `.hint` file, and a reopen with it. The query-only command reuses a previously generated JSON database. Results are hardware- and build-configuration-dependent, with no time-based pass/fail threshold.

### One million documents (release mode, checksummed records)

Measured on December 18, 2026 with Apple Swift 6.4 on the same Apple Silicon machine (14 cores, 10 performance). Each column is one run, rounded as shown; the values are not performance guarantees. Encryption was off.

| Operation | JSON store | Protobuf store |
| --- | ---: | ---: |
| Batch insert (s) | 4.39 | 3.06 |
| 1,000 point reads (s) | 0.0092 | 0.0066 |
| Nested-field query, full scan (s) | 1.66 | 1.16 |
| First indexed query, builds index (s) | 2.29 | 1.65 |
| 1,000 indexed lookups (s) | 0.010 | 0.008 |
| 1,000 updates (s) | 0.096 | 0.017 |
| 1,000 deletes (s) | 0.0024 | 0.0012 |
| Reopen, full replay (s) | 1.11 | 0.52 |
| Reopen with `.hint` file (s) | 0.063 | 0.065 |
| Reopen with saved index + first indexed query (s) | 0.25 | 0.24 |
| Database log (MB) | 435.7 | 400.7 |

Both runs used the default, unlimited live-document count. The JSON run also generated a separate 347 MB fixture in 5.49s; fixture generation is excluded. Compaction is not included in these timings. Updates and deletes ran after the index was built, so they include keeping it current. Closure queries still inspect every live document; indexed lookups and indexable `#Predicate` queries do not.

### Single operations (release mode, 100,000 documents)

Measured on December 18, 2026 through `NoData<T>`, one run per row, averaged over 1,000 calls. "Get" reads IDs in nearby order, so consecutive reads often share a cached batch; "random get" reads IDs in random order, so each read usually loads a different batch from disk.

| Microseconds per call | Put | Get | Random get | Update | Delete |
| --- | ---: | ---: | ---: | ---: | ---: |
| JSON | 43 | 8 | 8 | 65 | 33 |
| JSON, indexed | 49 | 8 | 8 | 70 | 37 |
| JSON, encrypted | 65 | 12 | 12 | 91 | 42 |
| Protobuf | 41 | 7 | 6 | 49 | 31 |
| Protobuf, indexed | 42 | 6 | 7 | 53 | 38 |
| Protobuf, encrypted | 41 | 8 | 8 | 55 | 31 |

Each write waits for `fsync`, so put, update, and delete costs are dominated by the disk. These rows use one writer at a time. With 16 concurrent writers sharing syncs, throughput was about 29,000 to 38,000 puts per second on each engine across runs, compared with about 20,000 when every write synced alone. Run artifacts are ignored by Git under `.build/performance/<run-id>`; remove old runs when no longer needed.

An indexed query returning 5,000 of the 100,000 documents took 20 ms on JSON and 14 ms on protobuf, averaged over 10 queries. Decoding one benchmark document takes about 3.1 µs from protobuf and about 4.0 µs from JSON, against about 4.9 µs with Foundation's `JSONDecoder`; encoding one to protobuf takes about 3.4 µs.

### Memory (release mode, 200,000 documents)

Heap bytes held per live document after reopening, with short IDs; one engine at a time.

| Bytes per document | JSON | Protobuf |
| --- | ---: | ---: |
| No index | 72 | 76 |
| One built index | 88 | 88 |
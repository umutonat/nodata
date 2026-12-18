# Contributing

NoData is one SwiftPM library target with two storage formats. Keep public types stable and put each hand-written struct, enum, class, or actor in its own file.

## Layout

- [Sources/NoData/NoData.swift](Sources/NoData/NoData.swift) is the user-facing facade; [Sources/NoData/NoDataEngine.swift](Sources/NoData/NoDataEngine.swift) selects the backend.
- [Sources/NoData/JSON/DocumentStore.swift](Sources/NoData/JSON/DocumentStore.swift) owns the JSON journal and JSON-specific update APIs.
- [Sources/NoData/Protobuf/ProtobufDocumentStore.swift](Sources/NoData/Protobuf/ProtobufDocumentStore.swift) owns the binary journal. Its Codable bridge lives under [Sources/NoData/Protobuf/Coding/ProtobufValueCodec.swift](Sources/NoData/Protobuf/Coding/ProtobufValueCodec.swift); values are read by [Sources/NoData/Protobuf/Coding/ProtobufWireDecoder.swift](Sources/NoData/Protobuf/Coding/ProtobufWireDecoder.swift) straight from wire bytes, and decoded into `Decodable` types by [Sources/NoData/Protobuf/Coding/ProtobufDirectDecoder.swift](Sources/NoData/Protobuf/Coding/ProtobufDirectDecoder.swift) without an intermediate value tree.
- [Sources/nodata-inspect/main.swift](Sources/nodata-inspect/main.swift) is the read-only inspector built on `NoDataInspection`.
- [Sources/NoData/Core/ExclusiveFileLock.swift](Sources/NoData/Core/ExclusiveFileLock.swift) and the other Core files provide shared persistence infrastructure, including [Sources/NoData/Core/JournalHint.swift](Sources/NoData/Core/JournalHint.swift) for fast reopen, [Sources/NoData/Core/JournalCipher.swift](Sources/NoData/Core/JournalCipher.swift) for encryption, and [Sources/NoData/Core/SecondaryIndexes.swift](Sources/NoData/Core/SecondaryIndexes.swift) for declared indexes.
- Internal schemas are under [Protos/nodata_value.proto](Protos/nodata_value.proto) and generated Swift messages under [Sources/NoData/Generated/nodata_value.pb.swift](Sources/NoData/Generated/nodata_value.pb.swift). Clients never generate messages.
- Tests are grouped under [Tests/NoDataTests/JSON/NoDataTests.swift](Tests/NoDataTests/JSON/NoDataTests.swift), [Tests/NoDataTests/Protobuf/ProtobufCodableStoreTests.swift](Tests/NoDataTests/Protobuf/ProtobufCodableStoreTests.swift), and [Tests/NoDataTests/Performance/PerformanceTests.swift](Tests/NoDataTests/Performance/PerformanceTests.swift). The facade has its own [Tests/NoDataTests/NoDataFacadeTests.swift](Tests/NoDataTests/NoDataFacadeTests.swift); each newer feature has its own suite, such as [Tests/NoDataTests/TransactionTests.swift](Tests/NoDataTests/TransactionTests.swift) and [Tests/NoDataTests/EncryptionTests.swift](Tests/NoDataTests/EncryptionTests.swift).
- [Tests/NoDataCrashWriter/CrashWriter.swift](Tests/NoDataCrashWriter/CrashWriter.swift) is the child process for crash tests. It is an executable target, not a product, so clients never build it.

## Build and test

```sh
swift test
swift build -c release --target NoData
swift build --target NoData --triple arm64-apple-ios17.0-simulator --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)"
swift build --target NoData --triple arm64-apple-watchos10.0-simulator --sdk "$(xcrun --sdk watchsimulator --show-sdk-path)"
```

Format hand-written sources and tests with `swiftformat Sources Tests` and check with `swiftformat Sources Tests --lint`. The root `.swiftformat` configuration excludes generated protobuf code. Do not hand-edit generated files.

The million-document benchmarks are opt-in; commands and current measurements are in [README.md](README.md). Use small `NODATA_BENCHMARK_COUNT` values during development.

Randomized tests are seeded and replay the same cases. `FuzzTests` mutates encoded values, batches, JSON records, and index keys; `ModelTests` runs random operations, reopens, and compactions against an in-memory dictionary. Run longer passes before changing parsers or write paths:

```sh
NODATA_FUZZ_ITERATIONS=30000 NODATA_MODEL_STEPS=5000 swift test --filter 'FuzzTests|ModelTests'
```

`FormatFixtureTests` opens journals written by an earlier release under [Tests/NoDataTests/Fixtures/v1](Tests/NoDataTests/Fixtures/v1). Never regenerate them to make a failing test pass: a failure means existing user files would stop opening. Add a new fixture directory for an intentional format change and keep the old one.

CI ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs lint, tests, longer fuzz and model passes, the crash test, release and simulator builds, and the DocC build. Documentation lives in [Sources/NoData/NoData.docc](Sources/NoData/NoData.docc); build it locally with `xcodebuild docbuild -scheme NoData -destination 'generic/platform=macOS'`.

## Restart soak test

Run the opt-in worker from a new directory. Each `swift test` invocation is a separate process that reopens the previous cycle's database, exercises writes, updates, deletes, paged history, compaction, backup, and restore, then reports peak test-process RSS:

```sh
soak_dir="$PWD/.build/soak-$(uuidgen)"
for engine in json protobuf; do
	for cycle in $(seq 0 29); do
		NODATA_SOAK_DIRECTORY="$soak_dir" NODATA_SOAK_ENGINE="$engine" \
		NODATA_SOAK_CYCLE="$cycle" NODATA_SOAK_COUNT=500 \
		swift test --filter restartSoakCycle || break 2
	done
done
```

Cycles for each engine must start at zero and run in order; use a fresh `soak_dir` to repeat. `NODATA_SOAK_COUNT` must be at least 40. Compare RSS across cycles for growth; it includes the test runner and is not a measure of the store alone. The run checks restart behavior, not actual power-loss durability. Files remain under the ignored `.build` directory for inspection.

## Crash test

The opt-in crash test launches `NoDataCrashWriter`, which writes continuously to an encrypted, indexed store, including bursts of concurrent writers that share syncs, and logs each acknowledged revision. The test kills it with SIGKILL at a random point, then verifies in a fresh process that no acknowledged revision was lost, history has no gaps, every value matches its stored revision, the index matches a full scan, and no temporary files remain. Each round runs per engine:

```sh
swift build --product NoDataCrashWriter
NODATA_CRASH_TEST=100 swift test --filter CrashTests
```

Rebuild the writer after changing library code. SIGKILL simulates an app crash, not power loss: data the OS accepted but had not yet written to the device is not tested.

## Regenerate internal messages

The runtime SwiftProtobuf dependency is written in Swift. `protoc` is only a contributor build tool. When changing a `.proto` schema, rebuild the matching generator and regenerate committed Swift sources:

```sh
swift build --product protoc-gen-swift
protoc -I Protos --plugin=protoc-gen-swift="$(swift build --show-bin-path)/protoc-gen-swift" --swift_out=Sources/NoData/Generated Protos/nodata_record.proto Protos/nodata_batch.proto Protos/nodata_value.proto Protos/nodata_array.proto Protos/nodata_object.proto
```

Do not hand-edit generated `.pb.swift` files. Keep one top-level protobuf message per schema file. If the binary format changes, cover existing-file rejection or migration explicitly in tests and update the user-facing compatibility notes.

## Storage invariants

- Only one writable actor may own a file at a time. Both stores use a persistent sidecar advisory lock, append records, and replace journals via a synced temporary file plus atomic rename.
- Writes use group commit: append the record, stage its in-memory effects with what is needed to undo them, then await `CommitQueue`. One waiter leads an `fsync` covering every record appended so far, off the actor; the rest wait. On sync failure, undo every pending commit newest first, truncate to the oldest, and fail all waiters. Every read, count, revision, change feed, backup, and compaction must `settle()` first, so nothing unsynced is ever visible.
- Failed batch validation must not append a partial transaction. Revisions must remain ordered, and deletes must remain visible as tombstones to future sync adapters.
- Live observers publish only after a durable commit, from the group-commit completion handler. Keep buffers bounded, signal `observerOverflow` rather than dropping events silently, and cancel upstream observation when a consumer terminates.
- Reopening must discard only incomplete trailing records, not silently accept malformed complete records. Maintain separate JSON and protobuf data files for each stored type.
- JSON records and protobuf frames carry CRC32 checksums. Keep checksum validation at every disk-read boundary; test parseable byte flips and incomplete tail recovery in both formats. Corrupt complete records require restoring a known-good offline backup, never silent truncation.
- Compaction requires acknowledgement through the current revision, stops while observers are active, snapshots live documents in bounded batches, and rejects replay requests older than the checkpoint. Do not discard unacknowledged tombstones or reset the revision counter.
- Backups copy a synchronized journal under the owning actor, validate it, and publish without replacing existing backups. Offline restore locks both paths and validates a temporary copy before replacing the destination. Reject a validation that trims an incomplete tail rather than restoring a silently shortened backup. A directory-sync failure after publishing or renaming must report `durabilityUncertain`; callers must not interpret it as rollback.
- Keep storage failure hooks scoped to the owning store instance. Fault tests must check both in-memory state and reopen: failed partial writes and file syncs leave no acknowledged change; pre-rename failures preserve the old journal; post-rename directory-sync failures leave the new journal visible but report `durabilityUncertain`.
- Keep public change pages bounded by a positive limit and resumable with the last delivered local revision. Leave `forEachChange(after:visit:)` streaming and preserve `historyPruned` for cursors below the checkpoint floor.
- `query(where:)` sorts live record locations, pins a file handle, and decodes independent batches with bounded Swift task groups. A worker receives only its batch bytes and live locations; preserve snapshot semantics across actor reentrancy and compaction. Do not add an index to this predicate API or claim sublinear search.
- Transactions and conditional writes must commit as one journal record. Never call a transaction body across an `await`. Apply capacity limits to the net change, counting deletes.
- A failed append must roll back by truncation. If truncation also fails, set the store's rollback flag, throw `rollbackFailed`, and reject further writes and backups until reopen.
- `.hint` files are caches. Validate the magic, checksum, collection, file identity, and head and tail checksums, and fall back to full replay on any mismatch. Never write a hint from a store whose `init` failed. Restore deletes the destination's hint.
- Secondary indexes change only after a write commits; capture old and new keys before persisting. They are built lazily and kept in memory together with each live document's current keys, so writes never reread old documents to update postings. On close, built indexes are saved to `.index` (format `NDIDX3`: distinct keys once, then per-document codes); the file is memory-mapped and loaded on the first index use, only when the declared index names, revision, and journal length all match, no write has happened since opening, and the saved IDs match the live IDs exactly. A store that loaded its saved index and wrote nothing skips rewriting `.index` on close. Restore deletes the destination's `.index`.
- Refresh the `.hint` only after a write's locations and revision are applied, never between persisting and indexing.
- `#Predicate` planning only narrows candidates: every candidate must still pass `predicate.evaluate`, and an unplannable predicate must fall back to a full scan. `PredicatePlanner.plan` returns an `IndexPlan`: an `&&` may drop unplannable sides (`all` intersects the rest), but an `||` (`any`) is a union and is plannable only when every branch is. Never return a plan that could miss a matching document.
- Each document in a multi-document record has an element span with its own CRC-32. Point reads load and verify only those bytes from disk, then decrypt that one document if the store is encrypted. Spans are recorded only when their count matches the record count, and must be bounds-checked before use. Clear the line and frame caches on rollback and compaction.
- With encryption, each document is sealed separately with AES-GCM; record framing, IDs, and revisions stay readable. The collection name, document ID, and revision are authenticated data, so a sealed document cannot move to another store, ID, or revision. JSON stores write sealed changes with an always-present `sealed` key; protobuf stores seal each record's payload and put a sealed key-check value after the file header, so a wrong key fails on open. Hints and saved indexes are sealed whole. Encrypted and plain files must be distinguishable before decryption, so a mismatch throws `encryptionMismatch`, not `corruptLog`. Compaction reseals every document with the current key.
- Only the owner of the writer lock may delete leftover temporary files from killed processes.
- Per-document memory is the main scaling cost. `RecordLocation` is packed to 40 bytes, so record lengths, positions, and element spans must fit in 32 bits; JSON lines are limited to 1 GiB and protobuf batches to 16 MiB. `DocumentTable` stores each ID once in an open-addressing hash and gives it a document number that stays fixed while the document is live, including across compaction (`relocate(to:)`). Secondary indexes refer to documents only by those numbers, so location and index changes must go through `SecondaryIndexes.apply`/`revert`, which update both in step: removing a document frees its number for reuse. Index keys are interned to integer codes, a document with one key per index keeps its codes inline, and `Postings` stores a key held by one document inline rather than in a set. Measure with `heapBytesPerLiveDocument` after changing in-memory structures.
- `ProtobufWireDecoder` must accept exactly what the generated messages accept for `Object`, `Value`, and `Array`: skip unknown fields, keep the last repeated map key or oneof field, reject invalid UTF-8, and throw `corruptLog` on malformed input. Update it together with any schema change.
- Ordered index views (`sortedCodes`) are built on the first range, sort, prefix, or count query per index, then kept current by every write. Writes after that point pay a binary search when they add or remove a distinct key. `IndexKey` ordering ranks types first, so ranges never mix key types; keep `IndexKey.rank`, `<`, `encode(into:)`, and `init(encoded:)` in sync when adding a key type. Every `BinaryInteger` is normalized to `Int64` or (above `Int64.max`) `UInt64` storage, so integers of different widths with the same value are equal keys.
- Unique indexes are checked in `SecondaryIndexes.updates` against the final state of each write, before anything is appended. The facade builds unique indexes before the first write after opening; any new write path must call `prepareWrites()` first.
- Index builds retry if a write lands during the scan. Live results replay from the revision read before their initial query, and restart from a fresh read on observer overflow.
- `ProtobufDirectDecoder` must decode exactly what `ProtobufValueDecoder` decodes. `ProtobufValueCodec.decode` falls back to the tree decoder on any error, so a direct-decoder bug becomes a slowdown rather than wrong data; `directDecoderMatchesTreeDecoderWithoutFallback` checks the direct path alone.
- Batch inserts encode values on worker tasks and recheck ID existence after encoding, because encoding suspends the actor. Revisions are assigned only after that check.
- `durability` only changes how `JournalSync.flush` syncs the journal; replacements, backups, and hints keep using `fsync`.
- Protobuf payload first bytes are reserved: `0x00` marks a compressed payload (`PayloadCompression`) and `0x01` a patch (`ProtobufPatch`); a protobuf `Object` can start with neither. Every protobuf payload read must go through `resolvedPayload` (patches) and `ProtobufValueCodec.decode` (compression), including change feeds and compaction. Patches name their base record's exact location and revision, are at most eight deep, and are written only from `update(id:mutate:)`/`update(ids:mutate:)`; compaction always rewrites full documents, because the compacted journal no longer has the bases.
- Automatic compaction uses `DocumentTable.liveBytes`, which counts each live document's element bytes (or its whole record when it has no span). Keep that count right when changing how locations are stored.
- `JSONDirectDecoder` validates the whole document strictly before decoding and throws on anything it cannot read exactly as `JSONDecoder` would; callers then use `JSONDecoder`. It may be stricter than `JSONDecoder`, never looser. `directJSONDecoderAgreesWithJSONDecoder` fuzzes that rule.
- JSON replay and inserts read change headers with `JSONLineHeaders`, which returns `nil` for anything unusual (checkpoints, escapes, duplicate or unknown keys) so the caller falls back to `JSONDecoder`. When it does return headers, they must equal what `JSONDecoder` reads; `replayHeadersAgreeWithJSONDecoder` fuzzes that.
- `ProtobufWireEncoder` writes the same bytes as building and serializing the generated messages; `protobufWireEncoderMatchesGeneratedMessages` fuzzes that. Update it together with any schema change.
- `NoDataKeychain` stores data-protection Keychain items with `ThisDeviceOnly` accessibility. Its tests skip when the test host lacks the Keychain entitlement, as unsigned `swift test` runs do.
- Indexed queries with more than a few candidates go through `CandidateReads`: candidates are grouped by record in file order, nearby element spans share one positional read, and worker tasks read and decode in parallel. Use `pread`, never `seek` + `read`, on any handle shared by workers. Every element is still checksum-verified and its ID and revision checked.
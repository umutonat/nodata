/// When the store compacts its journal on its own.
public enum NoDataCompaction: Sendable, Equatable {
    /// Only `compact(through:)` compacts; full history stays available for change feeds and sync.
    case manual
    /// Every 256 writes, compacts once the file is at least `minimumBytes` and more than `wasteRatio` (between 0 and 1)
    /// of it holds overwritten or deleted documents. This drops change history, so `changes(after:)` below the
    /// compaction revision throws `historyPruned`; use it only when history is not needed. Skipped while observers
    /// or live results are active.
    case automatic(wasteRatio: Double = 0.5, minimumBytes: UInt64 = 4 << 20)
}

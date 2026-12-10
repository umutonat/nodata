/// Group commit for one actor-owned journal: writers append records, then share one fsync.
/// One waiter at a time leads a sync covering every record appended so far; the rest wait for it.
/// Only the owning actor touches it; `deinit` reads `hasPending` after all other access has ended.
final class CommitQueue<Commit>: @unchecked Sendable {
    private var pending: [(end: UInt64, commit: Commit)] = []
    private var waiters: [(end: UInt64, continuation: CheckedContinuation<Bool, any Error>)] = []
    private var leaderActive = false
    private(set) var durableLength: UInt64 = 0

    var hasPending: Bool {
        !pending.isEmpty
    }

    var lastPendingEnd: UInt64? {
        pending.last?.end
    }

    func reset(durableLength: UInt64) {
        self.durableLength = durableLength
    }

    func add(_ commit: Commit, end: UInt64) {
        pending.append((end: end, commit: commit))
    }

    /// Returns once every byte before `end` is durable. `completed` and `failed` run before any waiter resumes;
    /// `failed` receives every pending commit, oldest first, and returns the error to report.
    func waitUntilDurable(
        _ end: UInt64,
        appendedLength: () throws -> UInt64,
        synchronize: @Sendable () async -> (any Error)?,
        completed: ([Commit]) -> Void,
        failed: ([Commit], any Error) -> any Error
    ) async throws {
        guard end > durableLength else { return }
        if leaderActive {
            let lead = try await withCheckedThrowingContinuation { waiters.append((end: end, continuation: $0)) }
            guard lead else { return }
        }
        leaderActive = true
        let target: UInt64
        let syncError: (any Error)?
        do {
            target = try appendedLength()
            syncError = await synchronize()
        } catch {
            target = 0
            syncError = error
        }
        if let syncError {
            let thrown = failed(pending.map(\.commit), syncError)
            pending.removeAll()
            let failedWaiters = waiters
            waiters.removeAll()
            leaderActive = false
            for waiter in failedWaiters {
                waiter.continuation.resume(throwing: thrown)
            }
            throw thrown
        }
        durableLength = target
        let split = pending.firstIndex { $0.end > target } ?? pending.count
        let done = pending[..<split].map(\.commit)
        pending.removeFirst(split)
        completed(done)
        var remaining: [(end: UInt64, continuation: CheckedContinuation<Bool, any Error>)] = []
        for waiter in waiters {
            if waiter.end <= target {
                waiter.continuation.resume(returning: false)
            } else {
                remaining.append(waiter)
            }
        }
        if remaining.isEmpty {
            waiters = []
            leaderActive = false
        } else {
            waiters = Array(remaining.dropFirst())
            remaining[0].continuation.resume(returning: true)
        }
    }
}

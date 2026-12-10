import Foundation
import Observation

/// Live query results for SwiftUI: `documents` updates on the main actor after every committed change that affects it.
/// Keep a reference (for example in `@State`) for as long as the view needs updates.
@MainActor
@Observable
public final class NoDataResults<Value: Codable & Sendable> {
    public private(set) var documents: [NoDataDocument<Value>] = []
    /// Set when observation stops because of an error; `documents` keeps its last value.
    public private(set) var error: (any Error)?
    /// False until the first result arrives.
    public private(set) var isLoaded = false
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(_ store: NoData<Value>, where predicate: @escaping @Sendable (Value) -> Bool = { _ in true }) {
        start(store.results(where: predicate))
    }

    public init(_ store: NoData<Value>, matching predicate: Predicate<Value>) {
        start(store.results(predicate))
    }

    isolated deinit {
        task?.cancel()
    }

    private func start(_ stream: AsyncThrowingStream<[NoDataDocument<Value>], Error>) {
        task = Task { [weak self] in
            do {
                for try await documents in stream {
                    self?.documents = documents
                    self?.isLoaded = true
                }
            } catch {
                self?.error = error
            }
        }
    }
}

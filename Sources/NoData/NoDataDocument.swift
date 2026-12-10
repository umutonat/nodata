/// A stored value with its ID, for live results and SwiftUI lists.
public struct NoDataDocument<Value: Sendable>: Identifiable, Sendable {
    public let id: String
    public let value: Value
}

extension NoDataDocument: Equatable where Value: Equatable {}

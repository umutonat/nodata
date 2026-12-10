import Foundation

struct TicketV2: Codable, Equatable, Sendable {
    var title: String
    var urgent: Bool
    var owner: String
}

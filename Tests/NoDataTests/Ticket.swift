import Foundation

struct Ticket: Codable, Equatable, Sendable {
    var title: String
    var priority: Int
    var due: Date
    var email: String
    var project: String
}

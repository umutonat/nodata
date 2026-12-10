import os

/// Points of Interest intervals for Instruments: subsystem `NoData`, category `PointsOfInterest`.
enum Signposts {
    static let signposter = OSSignposter(subsystem: "NoData", category: .pointsOfInterest)

    static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        try signposter.withIntervalSignpost(name, around: body)
    }

    static func interval<T>(_ name: StaticString, _ body: () async throws -> T) async rethrows -> T {
        let state = signposter.beginInterval(name)
        defer { signposter.endInterval(name, state) }
        return try await body()
    }
}

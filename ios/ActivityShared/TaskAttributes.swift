import ActivityKit
import Foundation

/// The extension receives only this bounded projection. Neither remote IDs
/// nor user-visible descriptions of the work belong in ActivityKit data.
struct TaskAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable, Sendable {
        case queued, working, tool, testing, subagent, permission, question, stopping, idle
        case completed, failed, stopped, stale
    }
    struct ContentState: Codable, Hashable, Sendable {
        let phase: Phase
        let since: Date
        let verified: Date
    }

    var version = 1
    let reference: UUID

    var url: URL? { URL(string: "lagoon://activity/" + reference.uuidString) }
}

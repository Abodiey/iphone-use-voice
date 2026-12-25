import ActivityKit
import Foundation

// Shared by the app (starts/updates the activity) and AgentWidget (renders it).
struct AgentActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var step: Int
        var line: String
        var running: Bool
        /// Current task text; attributes are fixed at request time, so updates live here.
        var prompt: String
        /// True while the hands-free mic is open, including between tasks.
        var listening: Bool
    }

    var prompt: String
    var startedAt: Date
}

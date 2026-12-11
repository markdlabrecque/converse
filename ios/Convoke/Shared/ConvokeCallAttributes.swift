import ActivityKit
import Foundation

/// The Live Activity shown for the length of a Convoke call (spike, #112).
struct ConvokeCallAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isMuted: Bool
    }

    let startedAt: Date
}

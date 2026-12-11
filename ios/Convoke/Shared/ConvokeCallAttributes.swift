import ActivityKit
import Foundation

/// The Live Activity shown for the length of a Convoke call.
struct ConvokeCallAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isMuted: Bool
    }

    let startedAt: Date
}

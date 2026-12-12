import ActivityKit
import Foundation

/// The Live Activity shown for the length of a Converse call.
struct ConverseCallAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isMuted: Bool
        var isReconnecting: Bool = false
    }

    let startedAt: Date
}

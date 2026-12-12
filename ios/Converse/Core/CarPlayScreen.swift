import Foundation

/// What the CarPlay screen shows, derived only from the session's published values.
/// CarPlay keeps no state of its own. At most three screens exist.
public enum CarPlayScreen: Equatable {
    case voice(VoiceStatus)
    case notSetUp
    case error(SessionError)

    public enum VoiceStatus: String, CaseIterable {
        case ready, connecting, listening, waiting, playing, muted
        case reconnecting, reconnectingMuted

        public var title: String {
            switch self {
            case .ready: return "Ready"
            case .connecting: return "Connecting"
            case .listening: return "Listening"
            case .waiting: return "Waiting for reply"
            case .playing: return "Playing reply"
            case .muted: return "Muted"
            case .reconnecting, .reconnectingMuted: return "Reconnecting"
            }
        }
    }

    /// Text shown when no server address is saved. States the condition only: CarPlay forbids
    /// wording that asks people to handle their iPhone.
    public static let notSetUpText = "Converse isn't set up yet"

    public init(state: SessionController.State, isConversationActive: Bool, isMuted: Bool,
                hasServerAddress: Bool, error: SessionError?) {
        if isConversationActive {
            if state == .reconnecting {
                self = .voice(isMuted ? .reconnectingMuted : .reconnecting)
                return
            }
            if isMuted { self = .voice(.muted); return }
            switch state {
            case .ready, .recording: self = .voice(.listening)
            case .waiting: self = .voice(.waiting)
            case .playing: self = .voice(.playing)
            // Connecting and disconnected are not reachable while a conversation is active.
            // Reconnecting is handled above.
            case .connecting, .disconnected, .reconnecting: self = .voice(.listening)
            }
            return
        }
        if !hasServerAddress { self = .notSetUp; return }
        if let error { self = .error(error); return }
        self = .voice(state == .connecting ? .connecting : .ready)
    }

    @MainActor
    public init(_ session: SessionController) {
        self.init(state: session.state, isConversationActive: session.isConversationActive,
                  isMuted: session.isMuted, hasServerAddress: session.hasServerAddress,
                  error: session.error)
    }

    /// The only text the screen shows besides fixed titles.
    public var text: String {
        switch self {
        case .voice(let status): return status.title
        case .notSetUp: return Self.notSetUpText
        case .error(let error): return error.carPlayText
        }
    }
}

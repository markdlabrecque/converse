import Foundation

/// SPIKE (carplay-spike-prototype): what the CarPlay screen shows, derived only from the
/// session's published values. CarPlay keeps no state of its own.
public enum CarPlayScreen: Equatable {
    case voice(VoiceStatus)
    case setup
    case error(String)

    public enum VoiceStatus: String, CaseIterable {
        case ready, connecting, listening, waiting, playing, muted, reconnecting

        public var title: String {
            switch self {
            case .ready: return "Ready"
            case .connecting: return "Connecting"
            case .listening: return "Listening"
            case .waiting: return "Waiting for reply"
            case .playing: return "Playing reply"
            case .muted: return "Muted"
            case .reconnecting: return "Reconnecting"
            }
        }
    }

    /// Text shown when no server address is saved. Apple's guideline 2 for all CarPlay apps forbids
    /// wording that asks people to handle their iPhone, so this states the condition only.
    public static let setupText = "Converse needs a server address before it can start."

    public init(state: SessionController.State, isConversationActive: Bool, isMuted: Bool,
                hasServerAddress: Bool, errorMessage: String?) {
        if isConversationActive {
            if isMuted { self = .voice(.muted); return }
            switch state {
            case .ready, .recording: self = .voice(.listening)
            case .waiting: self = .voice(.waiting)
            case .playing: self = .voice(.playing)
            // Not reachable today: the session has no retry window yet, so a dropped
            // connection ends the conversation. Kept so the state exists on CarPlay.
            case .connecting, .disconnected: self = .voice(.reconnecting)
            }
            return
        }
        if !hasServerAddress { self = .setup; return }
        if let errorMessage { self = .error(Self.carPhrase(for: errorMessage)); return }
        self = .voice(state == .connecting ? .connecting : .ready)
    }

    @MainActor
    public init(_ session: SessionController) {
        self.init(state: session.state, isConversationActive: session.isConversationActive,
                  isMuted: session.isMuted, hasServerAddress: session.hasServerAddress,
                  errorMessage: session.errorMessage)
    }

    /// Several phone phrases tell the user to open Converse or Settings, which CarPlay forbids.
    /// SPIKE: matching on the phone's text is a second copy of the phrases; the real ticket
    /// should turn `errorMessage` into an enum that carries both texts.
    static func carPhrase(for phoneMessage: String) -> String {
        if phoneMessage.hasPrefix("Could not connect") { return "Converse could not reach your server." }
        if phoneMessage.hasPrefix("The connection to the server failed") { return "The connection to your server was lost." }
        if phoneMessage.hasPrefix("iOS did not start the call") { return "Converse could not start the call." }
        if phoneMessage.hasPrefix("Sending to the server failed") { return "Sending to your server failed." }
        if phoneMessage.hasPrefix("Audio playback failed") { return "The reply could not be played." }
        if phoneMessage.hasPrefix("That was too long") { return "That was too long to send." }
        return "Converse could not start the conversation."
    }
}

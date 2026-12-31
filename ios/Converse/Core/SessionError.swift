import Foundation

/// Why the session is showing an error. Never contains transcript text.
public enum SessionError: Error, Equatable {
    case invalidURL
    case couldNotConnect
    case connectionLost
    case receiveFailed
    case startInterrupted
    case callRefused
    case capture(SpeechCaptureError)
    case tooLong
    case sendFailed
    case playbackFailed
    case historyFull
    case replyCutShort

    /// Text for the phone screen.
    public var phoneText: String {
        switch self {
        case .invalidURL: return "Enter a valid ws:// or wss:// URL."
        case .couldNotConnect: return "Could not connect to the server."
        case .connectionLost:
            return "The connection to the server failed. Connect again to start a new conversation."
        case .receiveFailed: return "The connection to the server failed."
        case .startInterrupted: return "Open Converse and tap Start conversation again."
        case .callRefused: return "iOS did not start the call. End any other call and try again."
        case .capture(let error): return error.message
        case .tooLong: return "That was too long to send. Try a shorter turn."
        case .sendFailed: return "Sending to the server failed."
        case .playbackFailed: return "Audio playback failed."
        case .historyFull: return "Conversation history is full."
        case .replyCutShort: return "The reply was cut short."
        }
    }

    /// Fixed CarPlay-safe phrase. Never asks the driver to handle the phone.
    public var carPlayText: String {
        switch self {
        case .invalidURL, .couldNotConnect: return "Converse could not reach your server."
        case .connectionLost, .receiveFailed: return "The connection to your server was lost."
        case .startInterrupted: return "Converse could not start the conversation."
        case .callRefused: return "Converse could not start the call."
        case .capture(.microphoneDenied): return "Converse has no microphone access."
        case .capture: return "Speech recognition is not available right now."
        case .tooLong: return "That was too long to send."
        case .sendFailed: return "Sending to your server failed."
        case .playbackFailed: return "The reply could not be played."
        case .historyFull: return "Conversation history is full."
        case .replyCutShort: return "The reply was cut short."
        }
    }
}

import AppIntents
import Foundation
import OSLog

/// Commands from the Live Activity's buttons. LiveActivityIntent runs `perform()` in the app
/// process, even when the phone is locked and Converse is in the background, so the app
/// installs `handler`. In the widget extension it stays nil and is never called.
enum CallControls {
    enum Command { case end, setMuted(Bool) }

    @MainActor static var handler: ((Command) -> Void)?

    static let log = Logger(subsystem: "com.markdlabrecque.converse", category: "live-activity")
}

struct EndCallIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "End Call"
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult {
        CallControls.log.notice("EndCallIntent perform; handler installed: \(CallControls.handler != nil, privacy: .public)")
        CallControls.handler?(.end)
        return .result()
    }
}

struct SetMutedIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Mute Call"
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Muted") var muted: Bool

    init() {}
    init(muted: Bool) { self.muted = muted }

    @MainActor
    func perform() async throws -> some IntentResult {
        CallControls.log.notice("SetMutedIntent perform muted=\(muted, privacy: .public); handler installed: \(CallControls.handler != nil, privacy: .public)")
        CallControls.handler?(.setMuted(muted))
        return .result()
    }
}

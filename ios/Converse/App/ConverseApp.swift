import ConverseCore
import OSLog
import SwiftUI
import UIKit

@main
@MainActor
struct ConverseApp: App {
    // Register for backgrounding before either the view or a cold App Intent can use the session.
    private static let runtime: (session: SessionController, call: CallKitCall, backgroundObserver: NotificationCenter.ObservationToken) = {
        let call = CallKitCall()
        let player = PCMPlayer()
        let session = SessionController(
            transport: WebSocketTransport(), recognition: AppleSpeechCapture(waitForActivation: waitForCapture),
            timer: DeadlineTimer(), silenceTimer: DeadlineTimer(), player: player, call: call,
            retryTimer: DeadlineTimer(), windowTimer: DeadlineTimer(), connectTimer: DeadlineTimer(), speaker: SystemPhraseSpeaker(), tones: player,
            log: { level, message in
                let logger = Logger(subsystem: "com.markdlabrecque.converse", category: "session")
                switch level {
                case .notice: logger.notice("\(message, privacy: .public)")
                case .error: logger.error("\(message, privacy: .public)")
                }
            }
        )
        // Inactivity alone can mean a permission sheet is open. During a call the
        // conversation continues in the background; the call ending stops it.
        let observer = NotificationCenter.default.addObserver(of: UIApplication.self, for: .didEnterBackground) { _ in
            if !session.isCallActive { session.disconnect() }
        }
        return (session, call, observer)
    }()

    init() {
        // A Live Activity button can launch Converse in the background; build the runtime first.
        let call = Self.runtime.call
        CallControls.handler = { command in
            switch command {
            case .end: call.requestEnd()
            case .setMuted(let muted): call.requestMute(muted)
            }
        }
        CallKitCall.endStaleActivities()
    }

    var body: some Scene {
        WindowGroup { ContentView(session: Self.runtime.session) }
    }

    /// The CarPlay scene reads the same session and call as the phone UI.
    static var session: SessionController { runtime.session }
    static var call: CallKitCall { runtime.call }

    @discardableResult
    static func requestConversationStart() async -> SessionController.StartRequest {
        await runtime.session.requestConversationStart(whenActive: waitForActiveScene)
    }

    /// Capture runs whenever a call is active, including in the background and on the lock
    /// screen. Outside a call it still needs the foreground scene. Only called once the
    /// runtime exists, so reading it here does not recurse into its initializer.
    private static func waitForCapture(while isCurrent: @MainActor () -> Bool) async -> Bool {
        if runtime.session.isCallActive { return isCurrent() }
        return await waitForActiveScene(while: isCurrent)
    }

    private static func waitForActiveScene(while isCurrent: @MainActor () -> Bool) async -> Bool {
        // Foreground intents can arrive just ahead of scene activation. Wait briefly
        // within this invocation, never leave a flag for some future app launch.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while isCurrent(), !Task.isCancelled, clock.now < deadline {
            if UIApplication.shared.applicationState == .active,
               UIApplication.shared.connectedScenes.contains(where: { $0.activationState == .foregroundActive }) {
                return true
            }
            do { try await clock.sleep(for: .milliseconds(40)) }
            catch { return false }
        }
        return false
    }
}

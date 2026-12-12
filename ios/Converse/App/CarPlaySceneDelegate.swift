import CarPlay
import Combine
import ConverseCore
import OSLog
import UIKit

/// CarPlay scene for the voice-based conversational category. Three templates at most:
/// the voice control template, a not-set-up screen and an error screen, each installed as the
/// root (depth 1). Only the Ready screen's Start button and the error screen's Try again start a
/// conversation; opening Converse on CarPlay does not.
///
/// The voice control template is installed as the root, not presented: CarPlay Simulator
/// (Xcode 27.2, iPhone 17 on iOS 27.2.1) accepted it as the root on December 11, 2026.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private static let log = Logger(subsystem: "com.markdlabrecque.converse", category: "carplay")

    private var interfaceController: CPInterfaceController?
    private var observation: AnyCancellable?
    private var shown: CarPlayScreen?

    private var session: SessionController { ConverseApp.session }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        Self.log.notice("CarPlay connected; app state \(UIApplication.shared.applicationState.rawValue, privacy: .public)")
        self.interfaceController = interfaceController
        // objectWillChange fires before the change; hop to the next main-queue turn to read the new values.
        observation = session.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.render() }
        render()
        // Connecting never starts listening: CarPlay Simulator reopened Converse by itself when
        // CarPlay reconnected, so only the Start button (or Try again) starts a conversation.
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        Self.log.notice("CarPlay disconnected")
        observation = nil
        self.interfaceController = nil
        shown = nil
        // The conversation is left running; the phone's call UI still offers End.
    }

    private func startIfIdle(reason: String) {
        guard session.hasServerAddress, !session.isConversationActive else { return }
        Task {
            let result = await ConverseApp.requestConversationStart()
            Self.log.notice("Start from CarPlay (\(reason, privacy: .public)): \(String(describing: result), privacy: .public)")
        }
    }

    // MARK: Rendering

    private func render() {
        guard let interfaceController else { return }
        let screen = CarPlayScreen(session)
        guard screen != shown else { return }
        shown = screen
        Self.log.notice("Screen \(String(describing: screen), privacy: .public)")
        switch screen {
        case .voice(let status):
            showVoice(status, on: interfaceController)
        case .notSetUp:
            setRoot(information(title: "Converse", detail: CarPlayScreen.notSetUpText, actions: []),
                    on: interfaceController)
        case .error(let error):
            let retry = CPTextButton(title: "Try again", textStyle: .confirm) { [weak self] _ in
                // CarPlay may call button handlers off the main thread.
                Task { @MainActor in self?.startIfIdle(reason: "retry") }
            }
            setRoot(information(title: "Conversation ended", detail: error.carPlayText, actions: [retry]),
                    on: interfaceController)
        }
    }

    /// Installs a new voice control template, holding only the current status, for every status
    /// change (still depth 1). On CarPlay Simulator `activateVoiceControlState` was unreliable: CarPlay
    /// rate-limits it, and after the first change it left Connecting, Listening or the template's
    /// first state on screen while the phone showed Listening or Muted. A template with one state
    /// needs no activation.
    private func showVoice(_ status: CarPlayScreen.VoiceStatus, on controller: CPInterfaceController) {
        let template = CPVoiceControlTemplate(voiceControlStates: [voiceState(status)])
        controller.setRootTemplate(template, animated: false) { ok, error in
            Self.log.notice("Voice control as root (\(status.rawValue, privacy: .public)): \(ok, privacy: .public) \(String(describing: error), privacy: .public)")
        }
    }

    private func setRoot(_ template: CPTemplate, on controller: CPInterfaceController) {
        controller.setRootTemplate(template, animated: false) { ok, error in
            Self.log.notice("Root \(type(of: template), privacy: .public): \(ok, privacy: .public) \(String(describing: error), privacy: .public)")
        }
    }

    private func information(title: String, detail: String, actions: [CPTextButton]) -> CPInformationTemplate {
        CPInformationTemplate(title: title, layout: .leading,
                              items: [CPInformationItem(title: nil, detail: detail)], actions: actions)
    }

    private func voiceState(_ status: CarPlayScreen.VoiceStatus) -> CPVoiceControlState {
        let symbol: String = switch status {
        case .ready: "mic"
        case .connecting: "antenna.radiowaves.left.and.right"
        case .listening: "waveform"
        case .waiting: "ellipsis"
        case .playing: "speaker.wave.2.fill"
        case .muted: "mic.slash.fill"
        case .reconnecting, .reconnectingMuted: "wifi.exclamationmark"
        }
        let state = CPVoiceControlState(identifier: status.rawValue, titleVariants: [status.title],
                                        image: UIImage(systemName: symbol), repeats: false)
        if #available(iOS 26.4, *) {
            state.actionButtons = Array(buttons(for: status).prefix(CPVoiceControlState.maximumActionButtonCount))
        }
        return state
    }

    private func buttons(for status: CarPlayScreen.VoiceStatus) -> [CPButton] {
        switch status {
        case .ready:
            // After End, the next conversation needs its own explicit start.
            return [button("mic.fill") { [weak self] in self?.startIfIdle(reason: "start button") }]
        case .connecting:
            return []
        case .listening, .waiting, .playing, .muted, .reconnecting, .reconnectingMuted:
            // Same CallKit requests as the Live Activity, so CallKit stays the one owner of End and Mute.
            let muted = status == .muted || status == .reconnectingMuted
            return [
                button(muted ? "mic.fill" : "mic.slash.fill") { ConverseApp.call.requestMute(!muted) },
                button("phone.down.fill") { ConverseApp.call.requestEnd() },
            ]
        }
    }

    private func button(_ symbol: String, action: @escaping @MainActor () -> Void) -> CPButton {
        CPButton(image: UIImage(systemName: symbol) ?? UIImage()) { _ in
            // CarPlay calls voice control button handlers on an XPC queue, not the main thread:
            // MainActor.assumeIsolated trapped there on CarPlay Simulator. Hop to the main actor.
            Task { @MainActor in action() }
        }
    }
}

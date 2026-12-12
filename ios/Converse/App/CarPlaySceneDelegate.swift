import CarPlay
import Combine
import ConverseCore
import OSLog
import UIKit

/// SPIKE (carplay-spike-prototype): throwaway CarPlay scene for the voice-based conversational
/// category. Three screens at most, all as the root template (depth 1):
/// the voice control template, a setup screen and an error screen.
/// Opening Converse on the CarPlay screen counts as an explicit start.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    /// Flip to true if the checklist shows CarPlay has no End or Mute for the CallKit call.
    /// The buttons only request CallKit transactions, so CallKit stays the one owner of End and Mute.
    static let showCallButtons = false

    private static let log = Logger(subsystem: "com.converse.app", category: "carplay")

    private var interfaceController: CPInterfaceController?
    private var observation: AnyCancellable?
    private var shown: CarPlayScreen?
    private var voiceTemplate: CPVoiceControlTemplate?
    /// Whether CarPlay accepted the voice control template as the root (question 2 in the spike).
    private var voiceIsRoot = true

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
        // Tapping Converse on CarPlay is the explicit start (owner-approved for this spike).
        startIfIdle(reason: "connect")
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnect interfaceController: CPInterfaceController) {
        Self.log.notice("CarPlay disconnected")
        observation = nil
        self.interfaceController = nil
        voiceTemplate = nil
        shown = nil
        // SPIKE: the conversation is left running; the phone's call UI still offers End.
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
        let previous = shown
        shown = screen
        switch screen {
        case .voice(let status):
            if case .voice = previous, let voiceTemplate {
                // Rate-limited by CarPlay: rapid changes can be dropped (see the spike doc).
                voiceTemplate.activateVoiceControlState(withIdentifier: status.rawValue)
            } else {
                showVoice(status, on: interfaceController)
            }
        case .setup:
            setRoot(information(title: "Set up your server", detail: CarPlayScreen.setupText, actions: []),
                    on: interfaceController)
        case .error(let phrase):
            let retry = CPTextButton(title: "Try again", textStyle: .confirm) { [weak self] _ in
                self?.startIfIdle(reason: "retry")
            }
            setRoot(information(title: "Conversation ended", detail: phrase, actions: [retry]),
                    on: interfaceController)
        }
    }

    private func showVoice(_ status: CarPlayScreen.VoiceStatus, on controller: CPInterfaceController) {
        let template = CPVoiceControlTemplate(voiceControlStates: CarPlayScreen.VoiceStatus.allCases.map(voiceState))
        voiceTemplate = template
        if voiceIsRoot {
            controller.setRootTemplate(template, animated: false) { [weak self] ok, error in
                guard let self else { return }
                Self.log.notice("Voice control as root: \(ok, privacy: .public) \(String(describing: error), privacy: .public)")
                if ok {
                    template.activateVoiceControlState(withIdentifier: status.rawValue)
                } else {
                    // Fallback for question 2: a plain root with the voice template presented over it.
                    self.voiceIsRoot = false
                    self.showVoice(status, on: controller)
                }
            }
        } else {
            let root = information(title: "Converse", detail: "Voice conversation", actions: [])
            controller.setRootTemplate(root, animated: false) { _, _ in
                controller.presentTemplate(template, animated: false) { ok, error in
                    Self.log.notice("Voice control presented: \(ok, privacy: .public) \(String(describing: error), privacy: .public)")
                    if ok { template.activateVoiceControlState(withIdentifier: status.rawValue) }
                }
            }
        }
    }

    private func setRoot(_ template: CPTemplate, on controller: CPInterfaceController) {
        voiceTemplate = nil
        let replace = {
            controller.setRootTemplate(template, animated: false) { ok, error in
                Self.log.notice("Root \(type(of: template), privacy: .public): \(ok, privacy: .public) \(String(describing: error), privacy: .public)")
            }
        }
        if controller.presentedTemplate != nil {
            controller.dismissTemplate(animated: false) { _, _ in replace() }
        } else {
            replace()
        }
    }

    private func information(title: String, detail: String, actions: [CPTextButton]) -> CPInformationTemplate {
        CPInformationTemplate(title: title, layout: .leading,
                              items: [CPInformationItem(title: nil, detail: detail)], actions: actions)
    }

    private func voiceState(_ status: CarPlayScreen.VoiceStatus) -> CPVoiceControlState {
        let symbol: String = switch status {
        case .ready: "mic"
        case .connecting, .reconnecting: "antenna.radiowaves.left.and.right"
        case .listening: "waveform"
        case .waiting: "ellipsis"
        case .playing: "speaker.wave.2.fill"
        case .muted: "mic.slash.fill"
        }
        let state = CPVoiceControlState(identifier: status.rawValue, titleVariants: [status.title],
                                        image: UIImage(systemName: symbol), repeats: false)
        if #available(iOS 26.4, *) {
            state.actionButtons = buttons(for: status)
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
        case .listening, .waiting, .playing, .muted, .reconnecting:
            guard Self.showCallButtons else { return [] }
            let muted = status == .muted
            return [
                button(muted ? "mic.fill" : "mic.slash.fill") { ConverseApp.call.requestMute(!muted) },
                button("phone.down.fill") { ConverseApp.call.requestEnd() },
            ]
        }
    }

    private func button(_ symbol: String, action: @escaping @MainActor () -> Void) -> CPButton {
        CPButton(image: UIImage(systemName: symbol) ?? UIImage()) { _ in
            MainActor.assumeIsolated { action() }
        }
    }
}

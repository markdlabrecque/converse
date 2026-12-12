import AVFoundation
import ConverseCore
import OSLog

/// Speaks Converse's two fixed phrases with the system voice, through the call's audio session.
@MainActor
final class SystemPhraseSpeaker: NSObject, PhraseSpeaker, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var completion: (@MainActor () -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
        // The call owns the audio session; do not let the synthesizer reconfigure it.
        synthesizer.usesApplicationAudioSession = true
    }

    func speak(_ phrase: FixedPhrase, completion: @escaping @MainActor () -> Void) {
        stop()
        self.completion = completion
        synthesizer.speak(AVSpeechUtterance(string: phrase.rawValue))
    }

    /// Drops the pending completion: it is never called after this returns.
    func stop() {
        completion = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    private func finished() {
        let pending = completion
        completion = nil
        pending?()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        MainActor.assumeIsolated { finished() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // stop() already dropped its completion. A cancel from the system still ends the phrase.
        MainActor.assumeIsolated { finished() }
    }
}

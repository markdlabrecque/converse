import AVFoundation
import ConverseCore
import OSLog

/// Speaks Converse's two fixed phrases with the system voice, through the call's audio session.
@MainActor
final class SystemPhraseSpeaker: NSObject, PhraseSpeaker, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var completion: (@MainActor () -> Void)?
    private var current: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
        // The call owns the audio session; do not let the synthesizer reconfigure it.
        synthesizer.usesApplicationAudioSession = true
    }

    func speak(_ phrase: FixedPhrase, completion: @escaping @MainActor () -> Void) {
        stop()
        let utterance = AVSpeechUtterance(string: phrase.rawValue)
        current = utterance
        self.completion = completion
        synthesizer.speak(utterance)
    }

    /// Drops the pending completion: it is never called after this returns.
    func stop() {
        completion = nil
        current = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    private func finished(_ utterance: AVSpeechUtterance) {
        // Ignore late callbacks from an utterance that stop() or speak() replaced.
        guard utterance === current else { return }
        let pending = completion
        completion = nil
        current = nil
        pending?()
    }

    // AVSpeechSynthesizer does not document its delegate thread, so hop rather than assume.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished(utterance) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished(utterance) }
    }
}

import AVFoundation
import ConverseCore
import OSLog

/// Speaks Converse's fixed phrases, agent status lines and news headlines with the system voice, through the
/// call's audio session. Status and headline text is never logged.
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
        speak(text: phrase.rawValue, completion: completion)
    }

    func speak(text: String, completion: @escaping @MainActor () -> Void) {
        speak(text: text, delay: 0, completion: completion)
    }

    /// Starts after the chime (about 330 ms) has played.
    func speak(headline: String, completion: @escaping @MainActor () -> Void) {
        speak(text: headline, delay: 0.4, completion: completion)
    }

    /// The grouped announcement, also after the chime.
    func speak(finished count: Int, completion: @escaping @MainActor () -> Void) {
        speak(text: "\(count) things finished", delay: 0.4, completion: completion)
    }

    private func speak(text: String, delay: TimeInterval, completion: @escaping @MainActor () -> Void) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.preUtteranceDelay = delay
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

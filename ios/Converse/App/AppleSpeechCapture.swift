import AVFoundation
import ConverseCore
import OSLog
import Speech

/// On-device capture with SpeechAnalyzer and SpeechTranscriber (iOS 26+).
/// Audio never leaves the device. Silence and the capture limit are decided
/// by `SessionController`; this adapter reports speech activity, then
/// finalizes within a deadline and never substitutes partial text.
@available(iOS 26.0, macOS 26.0, *)
@MainActor
final class AppleSpeechCapture: SpeechCapture {
    private var engine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?
    private var analyzerFormat: AVAudioFormat?
    private var failureHandler: (() -> Void)?
    private var voiceActivityHandler: (@Sendable () -> Void)?
    private var isCapturing = false

    /// How to pick the tap format. The tap must always use the hardware input
    /// format; installing it with a different format crashes AVAudioEngine.
    enum TapFormatDecision: Equatable {
        case use(AVAudioFormat)
        case rebuild
        case fail
    }

    nonisolated static let voiceActivityThresholdDBFS: Float = -40

    /// Content-free level check: RMS of all samples in dBFS against the
    /// threshold. Nothing is kept; the buffer is only read.
    nonisolated static func isVoiceActivity(_ buffer: AVAudioPCMBuffer) -> Bool {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return false }
        var sum = 0.0
        if let data = buffer.floatChannelData {
            for c in 0..<channels {
                for i in 0..<frames { let v = Double(data[c][i]); sum += v * v }
            }
        } else if let data = buffer.int16ChannelData {
            for c in 0..<channels {
                for i in 0..<frames { let v = Double(data[c][i]) / 32768; sum += v * v }
            }
        } else {
            return false
        }
        let rms = (sum / Double(frames * channels)).squareRoot()
        guard rms > 0 else { return false }
        return Float(20 * log10(rms)) >= voiceActivityThresholdDBFS
    }

    nonisolated static func tapFormat(reported: AVAudioFormat, hardware: AVAudioFormat) -> TapFormatDecision {
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { return .fail }
        guard reported.sampleRate == hardware.sampleRate,
              reported.channelCount == hardware.channelCount else { return .rebuild }
        return .use(hardware)
    }
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var finalization: Task<Void, Never>?
    private var finalizedSegments: [String] = []
    private var volatileText = ""
    private var finalText: String?
    private(set) var isFinishing = false
    private let finalResultTimeout: UInt64
    private let waitForActivation: @MainActor (@MainActor () -> Bool) async -> Bool
    private var completion: CheckedContinuation<String, Error>?
    private var finalDeadline: Task<Void, Never>?
    private var operation = UUID()
    private var hasTap = false

    init(finalResultTimeout: UInt64 = 5_000_000_000,
         waitForActivation: @escaping @MainActor (@MainActor () -> Bool) async -> Bool = { $0() }) {
        self.finalResultTimeout = finalResultTimeout
        self.waitForActivation = waitForActivation
    }

    func start(onSpeech: @escaping () -> Void, onVoiceActivity: @escaping () -> Void, onFailure: @escaping () -> Void) async throws {
        cancel()
        let id = operation
        let isCurrent: @MainActor () -> Bool = { self.operation == id }
        try await requireActive(isCurrent)
        let microphoneAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        guard operation == id else { throw CancellationError() }
        guard microphoneAllowed else { throw SpeechCaptureError.microphoneDenied }
        guard SpeechTranscriber.isAvailable else { throw SpeechCaptureError.modelUnavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            throw SpeechCaptureError.unsupportedLocale
        }
        guard operation == id else { throw CancellationError() }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults], attributeOptions: [])
        // The speech model may need a one-time download. The controller shows
        // "Preparing speech recognition" until this finishes.
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch {
            guard operation == id else { throw CancellationError() }
            throw SpeechCaptureError.modelPreparationFailed
        }
        guard operation == id else { throw CancellationError() }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechCaptureError.modelUnavailable
        }
        guard operation == id else { throw CancellationError() }
        do {
            // Permissions and model preparation can suspend across scene changes.
            try await requireActive(isCurrent)
            // The call adapter configures the audio session and CallKit activates it.
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.analyzer = analyzer
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            inputContinuation = continuation
            resultsTask = Task { @MainActor [weak self] in
                var failed = false
                do {
                    for try await result in transcriber.results {
                        let text = String(result.text.characters)
                        guard let self, self.operation == id else { return }
                        self.processResult(text: text, isFinal: result.isFinal, onSpeech: onSpeech)
                    }
                } catch {
                    failed = true
                }
                guard let self, self.operation == id else { return }
                self.processCompletion(failed: failed, onFailure: onFailure)
            }
            try await analyzer.start(inputSequence: stream)
            try await requireActive(isCurrent)
            // The input route can change while the analyzer or scene is starting.
            self.analyzerFormat = analyzerFormat
            failureHandler = onFailure
            voiceActivityHandler = { [weak self] in
                Task { @MainActor in
                    guard let self, self.operation == id else { return }
                    onVoiceActivity()
                }
            }
            observeConfigurationChanges(id)
            try installTapAndStart(analyzerFormat: analyzerFormat, continuation: continuation)
            isCapturing = true
        } catch {
            guard operation == id else { throw CancellationError() }
            cancel()
            if error is CancellationError { throw CancellationError() }
            throw (error as? SpeechCaptureError) ?? SpeechCaptureError.unavailable
        }
    }

    // Chooses the tap format from the hardware input format, rebuilding the
    // engine once if the engine's reported format disagrees with it.
    private func installTapAndStart(analyzerFormat: AVAudioFormat,
                                    continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        var rebuilt = false
        while true {
            let input = engine.inputNode
            // Echo cancellation: must be set before the formats are read.
            do { try input.setVoiceProcessingEnabled(true) } catch {
                Logger(subsystem: "com.markdlabrecque.converse", category: "capture")
                    .error("Voice processing could not be enabled")
            }
            let hardware = input.inputFormat(forBus: 0)
            let reported = input.outputFormat(forBus: 0)
            switch Self.tapFormat(reported: reported, hardware: hardware) {
            case .use(let format):
                guard let converter = AVAudioConverter(from: format, to: analyzerFormat) else {
                    throw SpeechCaptureError.unavailable
                }
                input.installTap(onBus: 0, bufferSize: 4096, format: format,
                                 block: Self.makeTap(converter: converter, format: analyzerFormat,
                                                     continuation: continuation,
                                                     onVoiceActivity: voiceActivityHandler))
                hasTap = true
                engine.prepare()
                do {
                    try engine.start()
                } catch {
                    stopAudio()
                    throw error
                }
                return
            case .rebuild where !rebuilt:
                rebuilt = true
                let id = operation
                stopAudio()
                engine = AVAudioEngine()
                observeConfigurationChanges(id)
            case .rebuild, .fail:
                throw SpeechCaptureError.unavailable
            }
        }
    }

    private func observeConfigurationChanges(_ id: UUID) {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.configurationChanged(id) }
        }
    }

    // The route or hardware format changed under a live capture. Reinstall the
    // tap at the new format, or stop audio and report failure.
    private func configurationChanged(_ id: UUID) {
        guard operation == id, isCapturing, !isFinishing else { return }
        stopAudio()
        if let format = analyzerFormat, let continuation = inputContinuation {
            do {
                try installTapAndStart(analyzerFormat: format, continuation: continuation)
                isCapturing = true
                return
            } catch {}
        }
        isCapturing = false
        stopAudio()
        resolve(.failure(SpeechCaptureError.recognitionFailed))
        failureHandler?()
    }

    private func requireActive(_ isCurrent: @MainActor () -> Bool) async throws {
        let active = await waitForActivation(isCurrent)
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        guard active else { throw SpeechCaptureError.unavailable }
    }

    // The tap runs on the audio thread, so it is built outside main-actor
    // isolation and only touches the converter and the input stream.
    nonisolated private static func makeTap(
        converter: AVAudioConverter, format: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        onVoiceActivity: (@Sendable () -> Void)?
    ) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { buffer, _ in
            if isVoiceActivity(buffer) { onVoiceActivity?() }
            guard let converted = convert(buffer, using: converter, to: format) else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }

    nonisolated private static func convert(
        _ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }

    // Kept separate from Apple's result stream so ordering can be tested
    // without permissions, speech models, or a microphone.
    func processResult(text: String, isFinal: Bool, onSpeech: () -> Void) {
        let previous = volatileText
        if isFinal {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { finalizedSegments.append(trimmed) }
            volatileText = ""
        } else {
            volatileText = text
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // A final that merely confirms the last volatile text is not new
        // speech, so it must not extend the silence countdown. A final that
        // adds or changes words is new speech.
        if isFinal {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != previous.trimmingCharacters(in: .whitespacesAndNewlines) { onSpeech() }
        } else if text != previous {
            onSpeech()
        }
    }

    // Called when the result stream ends. Only finalized segments count.
    func processCompletion(failed: Bool, onFailure: () -> Void) {
        if isFinishing {
            guard finalText == nil else { return }
            if failed {
                resolve(.failure(SpeechCaptureError.recognitionFailed))
            } else {
                let text = finalizedSegments.joined(separator: " ")
                finalText = text
                resolve(.success(text))
            }
        } else if finalText == nil {
            // The stream ended before the controller asked to finish. Discard
            // the turn instead of silently leaving the UI in Listening.
            stopAudio()
            resolve(.failure(SpeechCaptureError.recognitionFailed))
            onFailure()
        }
    }

    func finish() async throws -> String {
        if let finalText { return finalText }
        guard let analyzer else { throw SpeechCaptureError.unavailable }
        isFinishing = true
        stopAudio()
        inputContinuation?.finish()
        inputContinuation = nil
        let id = operation
        finalization = Task { @MainActor [weak self] in
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                guard let self, self.operation == id else { return }
                self.processCompletion(failed: true, onFailure: {})
            }
        }
        return try await waitForFinalResult()
    }

    // Also exercises the real finalization continuation without starting audio.
    func waitForFinalResult() async throws -> String {
        isFinishing = true
        if let finalText { return finalText }
        return try await withCheckedThrowingContinuation { continuation in
            completion = continuation
            // Do not submit a partial transcript if Apple never supplies a final.
            let timeout = finalResultTimeout
            finalDeadline = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: timeout) }
                catch { return }
                self?.resolve(.failure(SpeechCaptureError.noFinalResult))
            }
        }
    }

    func cancel() {
        operation = UUID()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        isCapturing = false
        failureHandler = nil
        voiceActivityHandler = nil
        analyzerFormat = nil
        stopAudio()
        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        resultsTask = nil
        finalization?.cancel()
        finalization = nil
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
        analyzer = nil
        finalizedSegments = []
        volatileText = ""
        finalText = nil
        isFinishing = false
        resolve(.failure(CancellationError()))
    }

    private func resolve(_ result: Result<String, Error>) {
        finalDeadline?.cancel()
        finalDeadline = nil
        let continuation = completion
        completion = nil
        continuation?.resume(with: result)
    }

    private func stopAudio() {
        isCapturing = false
        engine.stop()
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
    }
}

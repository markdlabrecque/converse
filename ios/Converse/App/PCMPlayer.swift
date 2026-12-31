import AVFoundation
import ConverseCore

@MainActor
final class PCMPlayer: ConversationPlayer {
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private let lifetime = PCMPlaybackLifetime()
    private var observations: [NSObjectProtocol] = []
    private var queue = PCMPlaybackQueue()
    private var ended = false
    private var streaming = false
    private var onRouteChange: (() -> Void)?
    /// Kept after stop and the end of the stream; reset by beginStream.
    private(set) var sentencesStarted = 0

    /// One engine per reply. Playback starts at 200 ms buffered, or at short-reply EOF.
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws {
        stop()
        sentencesStarted = 0
        let format = try Self.makeBuffer(pcm: Data(count: 2)).format
        // The call owns the audio session. It stays active between turns.
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        self.engine = engine
        self.node = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        let id = lifetime.begin(onStarted: onStarted, onFailure: onFailure)
        self.onRouteChange = onRouteChange
        streaming = true
        observations.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.routeChanged(id) }
        })
        #if os(iOS)
        observations.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.routeChanged(id) }
        })
        observations.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.interrupted(id) }
        })
        #endif
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    /// Schedules one chunk behind those already queued. Never waits for playback.
    func enqueue(pcm: Data, sentence: Int) throws {
        try lifetime.check()
        guard streaming, !ended, let node else { throw ResponseError.invalid }
        // Validate the cap before allocating Float32 storage. Scheduled buffers count
        // until dataPlayedBack, including those waiting for the startup threshold.
        var updated = queue
        try updated.append(bytes: pcm.count, sentence: sentence)
        let buffer = try Self.makeBuffer(pcm: pcm)
        guard let id = lifetime.id else { throw ResponseError.invalid }
        let bytes = pcm.count
        queue = updated
        noteHeard()
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.chunkPlayed(id, bytes: bytes) }
        }
        startIfNeeded()
    }

    /// Returns after every enqueued chunk has played.
    func endStream() async throws {
        try lifetime.check()
        guard streaming, !ended, let id = lifetime.id else { throw ResponseError.invalid }
        ended = true
        try queue.finish()
        noteHeard()
        if queue.drained {
            finishStream(id)
            return
        }
        startIfNeeded()
        try await lifetime.wait()
    }

    private func chunkPlayed(_ id: UUID, bytes: Int) {
        guard lifetime.id == id else { return }
        queue.played(bytes: bytes)
        noteHeard()
        guard queue.drained else { return }
        finishStream(id)
    }

    // An audio-engine change or session interruption fails the stream: later
    // enqueue and endStream calls throw, and a waiting endStream fails now.
    private func interrupted(_ id: UUID) {
        guard lifetime.id == id else { return }
        // Invalidates callbacks and notifies the controller even before endStream.
        lifetime.fail(id)
        teardown()
        streaming = false
    }

    // A route or configuration change ends the stream without failing it: a waiting
    // endStream throws CancellationError and the controller drops the reply.
    private func routeChanged(_ id: UUID) {
        guard lifetime.id == id else { return }
        let callback = onRouteChange
        lifetime.stop()
        teardown()
        streaming = false
        callback?()
    }

    private func finishStream(_ id: UUID) {
        lifetime.succeed(id)
        teardown()
        streaming = false
    }

    private func startIfNeeded() {
        guard queue.started, let node, !node.isPlaying, let id = lifetime.id else { return }
        node.play()
        lifetime.started(id)
    }

    /// The queue is reset on teardown, so its count is copied as it grows.
    private func noteHeard() {
        sentencesStarted = max(sentencesStarted, queue.heardSentences)
    }

    static func makeBuffer(pcm: Data) throws -> AVAudioPCMBuffer {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 8 * 1024 * 1024,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
              let samples = buffer.floatChannelData?[0] else { throw ResponseError.invalid }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            let bytes = bytes.bindMemory(to: UInt8.self)
            for index in 0..<Int(buffer.frameLength) {
                let value = UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8
                samples[index] = Float(Int16(bitPattern: value)) / 32768
            }
        }
        return buffer
    }

    /// Discards queued audio. A pending `endStream()` throws `CancellationError`.
    func stop() {
        lifetime.stop()
        teardown()
        streaming = false
    }

    private func teardown() {
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
        observations.removeAll()
        onRouteChange = nil
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        queue = PCMPlaybackQueue()
        ended = false
    }
}

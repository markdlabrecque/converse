import AVFoundation
import ConverseCore

@MainActor
final class PCMPlayer: ConversationPlayer, TonePlayer {
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var toneNode: AVAudioPlayerNode?
    private let toneBuffers: [ListeningTone: AVAudioPCMBuffer] = {
        var buffers: [ListeningTone: AVAudioPCMBuffer] = [:]
        for tone in [ListeningTone.submitted, .bargeIn, .chime] { buffers[tone] = PCMPlayer.makeToneBuffer(tone) }
        return buffers
    }()
    private let lifetime = PCMPlaybackLifetime()
    private var observations: [NSObjectProtocol] = []
    private var queue = PCMPlaybackQueue()
    private var ended = false
    private var streaming = false
    private var onRouteChange: (() -> Void)?
    /// Kept after stop and the end of the stream; reset by beginStream.
    private(set) var sentencesStarted = 0

    /// Engines created over the player's life. Tests assert one per call.
    private(set) var enginesCreated = 0
    /// True once iOS stopped or reconfigured the engine; the next reply restarts it.
    private var needsRestart = false

    /// Creates and starts the call's one engine. Does nothing if it is already open.
    func open() throws {
        guard engine == nil else { return }
        let engine = AVAudioEngine()
        self.engine = engine
        enginesCreated += 1
        needsRestart = false
        observations.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.configurationChanged() }
        })
        #if os(iOS)
        observations.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.configurationChanged() }
        })
        observations.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.interrupted() }
        })
        #endif
        // A fresh engine has an empty graph; start() raises an uncatchable ObjC exception
        // unless the output chain exists, so touching mainMixerNode connects it to the output.
        _ = engine.mainMixerNode
        if let format = toneBuffers[.submitted]?.format {
            let tone = AVAudioPlayerNode()
            engine.attach(tone)
            engine.connect(tone, to: engine.mainMixerNode, format: format)
            toneNode = tone
        }
        do {
            try engine.start()
        } catch {
            close()
            throw error
        }
    }

    /// Stops the reply and tears the call's engine down.
    func close() {
        stop()
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
        observations.removeAll()
        toneNode?.stop()
        engine?.stop()
        engine = nil
        toneNode = nil
        needsRestart = false
    }

    /// Plays a listening tone on the call's engine. Does nothing without a running engine;
    /// never creates, starts or stops one, and never touches the reply node.
    func play(_ tone: ListeningTone) {
        guard let engine, engine.isRunning, let toneNode, let buffer = toneBuffers[tone] else { return }
        toneNode.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        toneNode.play()
    }

    /// Stops a tone that is playing. Named apart from `stop()`, which stops the reply.
    func stopTones() {
        toneNode?.stop()
    }

    /// Synthesizes a tone in the reply format: submitted is two 70 ms notes (660 then 880 Hz)
    /// with a 20 ms gap; barge-in is one 120 ms note at 440 Hz; the news chime is two bell-like notes
    /// (784 Hz for 120 ms, then 1047 Hz for 180 ms) with a 30 ms gap. 5 ms linear fades, amplitude 0.25.
    static func makeToneBuffer(_ tone: ListeningTone) -> AVAudioPCMBuffer? {
        let rate = 24000.0
        let notes: [(hz: Double, seconds: Double)]
        var gap = 0.020
        switch tone {
        case .submitted: notes = [(660, 0.070), (880, 0.070)]
        case .bargeIn: notes = [(440, 0.120)]
        case .chime:
            notes = [(784, 0.120), (1047, 0.180)]
            gap = 0.030
        }
        var samples: [Float] = []
        for (index, note) in notes.enumerated() {
            if index > 0 { samples += [Float](repeating: 0, count: Int(gap * rate)) }
            let count = Int(note.seconds * rate)
            let fade = Int(0.005 * rate)
            for i in 0..<count {
                let envelope = min(1, Double(min(i, count - 1 - i)) / Double(fade))
                samples.append(Float(0.25 * envelope * sin(2 * .pi * note.hz * Double(i) / rate)))
            }
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let data = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = buffer.frameCapacity
        for (i, v) in samples.enumerated() { data[i] = v }
        return buffer
    }

    /// Playback starts at 200 ms buffered, or at short-reply EOF. Uses the call's engine;
    /// it only restarts it if iOS stopped it since the last reply.
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws {
        stop()
        sentencesStarted = 0
        guard let engine else { throw ResponseError.invalid }
        let format = try Self.makeBuffer(pcm: Data(count: 2)).format
        if needsRestart || !engine.isRunning {
            engine.stop()
            try engine.start()
            needsRestart = false
        }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        self.node = node
        _ = lifetime.begin(onStarted: onStarted, onFailure: onFailure)
        self.onRouteChange = onRouteChange
        streaming = true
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

    // A session interruption fails the stream: later enqueue and endStream calls
    // throw, and a waiting endStream fails now. Between replies it marks a restart.
    private func interrupted() {
        needsRestart = true
        guard streaming, let id = lifetime.id else { return }
        // Invalidates callbacks and notifies the controller even before endStream.
        lifetime.fail(id)
        teardown()
        streaming = false
    }

    // A route or configuration change ends the stream without failing it: a waiting
    // endStream throws CancellationError and the controller drops the reply. The call
    // keeps its engine; the next reply restarts it if iOS stopped it.
    private func configurationChanged() {
        needsRestart = true
        guard streaming, lifetime.id != nil else { return }
        let callback = onRouteChange
        lifetime.stop()
        teardown()
        streaming = false
        callback?()
    }

    /// Test seam: behaves as an engine configuration change.
    func simulateConfigurationChange() { configurationChanged() }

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

    /// Stops only the reply node. The call's engine keeps running.
    private func teardown() {
        onRouteChange = nil
        if let node {
            node.stop()
            engine?.detach(node)
        }
        node = nil
        queue = PCMPlaybackQueue()
        ended = false
    }
}

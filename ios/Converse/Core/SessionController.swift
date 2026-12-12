import Combine
import Foundation

@MainActor
public protocol ConversationTransport: AnyObject {
    var onDisconnect: (() -> Void)? { get set }
    func connect(to url: URL) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func send(text: String) async throws
    func disconnect()
}

@MainActor
public protocol SpeechCapture: AnyObject {
    /// Requests microphone access, prepares the on-device speech model, and
    /// starts capture. `onSpeech` is called whenever the transcript changes
    /// (the controller derives silence from it). `onFailure` is called if
    /// recognition ends before `finish()`. Never log recognized text.
    func start(onSpeech: @escaping () -> Void, onFailure: @escaping () -> Void) async throws
    /// Ends audio input and waits for the recognizer's final result.
    func finish() async throws -> String
    func cancel()
}

/// Visible, content-free reasons that on-device capture could not run.
public enum SpeechCaptureError: Error, Equatable {
    case microphoneDenied, unsupportedOS, unsupportedLocale, modelUnavailable
    case modelPreparationFailed, unavailable, noFinalResult, recognitionFailed

    public var message: String {
        switch self {
        case .microphoneDenied: return "Microphone access is denied. Enable it in Settings."
        case .unsupportedOS: return "On-device speech recognition requires iOS 26 or later."
        case .unsupportedLocale: return "On-device speech recognition does not support this language."
        case .modelUnavailable: return "On-device speech recognition is not available on this device."
        case .modelPreparationFailed:
            return "The speech model could not be prepared. Check your network connection and try again."
        case .unavailable: return "The microphone or speech recognizer is unavailable."
        case .noFinalResult: return "Speech recognition did not finish in time."
        case .recognitionFailed: return "Speech recognition failed."
        }
    }
}

@MainActor
public protocol CaptureTimer: AnyObject {
    func schedule(after seconds: TimeInterval, action: @escaping () -> Void)
    func cancel()
}

/// Plays 24 kHz mono signed 16-bit little-endian PCM as it arrives.
/// `beginStream(onStarted:onFailure:)` once, `enqueue(pcm:)` for each chunk, then `endStream()`, which returns only
/// after every enqueued chunk has played. `beginStream` and `enqueue` throw if playback cannot
/// run or has been interrupted. `stop()` discards queued audio and makes a pending
/// `endStream()` throw `CancellationError`.
@MainActor
public protocol ConversationPlayer: AnyObject {
    /// Start means the node started, not first enqueue. Failure is delivered even before EOF.
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void) throws
    func enqueue(pcm: Data) throws
    func endStream() async throws
    func stop()
}

/// The system call that carries a conversation (CallKit on iPhone). Callbacks carry the
/// call id so the controller can ignore ones for a call it no longer owns.
@MainActor
public protocol ConversationCall: AnyObject {
    /// Called with the call id and whether Converse was in the background when iOS ended the call.
    var onEnded: ((UUID, Bool) -> Void)? { get set }
    var onMuteChanged: ((UUID, Bool) -> Void)? { get set }
    /// Starts one outgoing call named "Converse" and returns once iOS has started it and activated its audio
    /// session. Throws if iOS refuses it or the system does not finish within its limit.
    func start(id: UUID) async throws
    /// Ends the call. `failed` reports it to iOS as failed.
    func end(id: UUID, failed: Bool)
}

@MainActor
public final class SessionController: ObservableObject {
    public enum State: String {
        case disconnected, connecting, ready, recording, waiting, playing
    }

    public static let exampleURL = "ws://<Mac Tailscale IP>:8080/conversation"
    public static let urlDefaultsKey = "conversationURL"
    /// Silence after speech that ends a turn.
    public static let silenceSeconds: TimeInterval = 2.5
    /// Hard limit for one captured turn.
    public static let captureLimitSeconds: TimeInterval = 300
    private static let maxTextBytes = 16384

    @Published public var serverURL: String {
        didSet { defaults.set(serverURL, forKey: Self.urlDefaultsKey) }
    }
    /// True when `serverURL` holds something other than the placeholder or blank text.
    public var hasServerAddress: Bool {
        let v = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return !v.isEmpty && v != Self.exampleURL
    }

    /// `host` or `host:port` for a ws/wss `serverURL`; nil when it is not a valid one.
    public var serverDisplayName: String? {
        let v = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: v), let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host, !host.isEmpty else { return nil }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }
    @Published public private(set) var state: State = .disconnected
    @Published public private(set) var isFinalizing = false
    /// True from Start conversation (once iOS has started the call) until End conversation,
    /// the call ending, a capture failure or disconnect.
    @Published public private(set) var isConversationActive = false
    /// When the current conversation became active; nil whenever `isConversationActive` is false.
    @Published public private(set) var conversationStartedAt: Date?
    /// True while permissions and the speech model are being prepared.
    @Published public private(set) var isPreparing = false
    /// Latest user-visible error. Never contains transcript text.
    @Published public private(set) var errorMessage: String?
    /// True while the user has muted the call. Listening stays off until unmuted.
    @Published public private(set) var isMuted = false
    /// True from the call request at Start until the call ends.
    public var isCallActive: Bool { callID != nil }

    private let defaults: UserDefaults
    private let transport: ConversationTransport
    private let recognition: SpeechCapture
    private let timer: CaptureTimer
    private let silenceTimer: CaptureTimer
    private let player: ConversationPlayer
    private let call: ConversationCall
    private let log: (String) -> Void
    private var connectionID = UUID()
    private var startRequestID: UUID?
    private var callID: UUID?
    private var captureID: UUID?
    private var overlapCaptureID: UUID?
    private var receiver: Task<Void, Never>?
    private var playback: Task<Void, Never>?
    private var response = ResponseAccumulator()
    private struct Reply {
        let id = UUID()
        var playerBegun = false
        var networkFinished = false
        var playerDrained = false
        /// The user spoke over it: its audio is dropped and nothing new is sent until it finishes arriving.
        var interrupted = false
    }
    private var reply: Reply?
    /// A finalized transcript waiting for the interrupted reply's `agent.done`.
    private var heldText: String?

    public init(defaults: UserDefaults = .standard, transport: ConversationTransport,
                recognition: SpeechCapture, timer: CaptureTimer, silenceTimer: CaptureTimer,
                player: ConversationPlayer, call: ConversationCall,
                log: @escaping (String) -> Void = { _ in }) {
        self.defaults = defaults
        self.transport = transport
        self.recognition = recognition
        self.timer = timer
        self.silenceTimer = silenceTimer
        self.player = player
        self.call = call
        self.log = log
        serverURL = defaults.string(forKey: Self.urlDefaultsKey) ?? Self.exampleURL
        call.onEnded = { [weak self] id, inBackground in
            guard let self, self.callID == id else { return }
            self.callEnded(inBackground: inBackground)
        }
        call.onMuteChanged = { [weak self] id, muted in
            guard let self, self.callID == id else { return }
            self.muteChanged(muted)
        }
    }

    public var statusText: String {
        switch state {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting"
        case .ready:
            guard isConversationActive else { return "Connected" }
            return isMuted ? "Muted" : "Starting to listen"
        case .recording: return isPreparing ? "Preparing speech recognition" : (isFinalizing ? "Finishing speech recognition" : "Listening")
        case .waiting: return "Waiting for reply"
        case .playing: return "Playing reply"
        }
    }

    public func connect() async {
        guard state == .disconnected else { return }
        // A manual connection never inherits a Start waiting for the scene.
        startRequestID = nil
        await connectTransport()
    }

    private func connectTransport() async {
        errorMessage = nil
        let value = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil else {
            log("Invalid WebSocket URL")
            errorMessage = "Enter a valid ws:// or wss:// URL."
            return
        }
        let id = UUID()
        connectionID = id
        transport.onDisconnect = { [weak self] in
            guard let self, self.connectionID == id else { return }
            if self.errorMessage == nil {
                self.errorMessage = self.state == .connecting
                    ? "Could not connect to the server."
                    : "The connection to the server failed. Connect again to start a new conversation."
            }
            self.disconnect(failed: true)
        }
        state = .connecting
        do {
            try await transport.connect(to: url)
            guard connectionID == id else { return }
            state = .ready
            startReceiving(connection: id)
        } catch {
            guard connectionID == id else { return }
            log("WebSocket connection failed")
            errorMessage = "Could not connect to the server."
            disconnect(failed: true)
        }
    }

    public func disconnect() {
        disconnect(failed: false)
    }

    /// `failed` reports the call as failed: the connection or audio broke, not the user.
    private func disconnect(failed: Bool) {
        endCall(failed: failed)
        startRequestID = nil
        connectionID = UUID()
        transport.onDisconnect = nil
        overlapCaptureID = nil
        heldText = nil
        captureID = nil
        isFinalizing = false
        isPreparing = false
        isConversationActive = false
        conversationStartedAt = nil
        state = .disconnected
        clearReply()
        receiver?.cancel()
        receiver = nil
        timer.cancel()
        silenceTimer.cancel()
        recognition.cancel()
        transport.disconnect()
    }

    public enum StartRequest {
        case unavailable, connectionInProgress, alreadyInProgress, accepted(Task<Void, Never>)
    }

    /// Reserves one explicit Start while the scene activates. Once accepted,
    /// the session owns the startup task, not the caller (such as Shortcuts).
    public func requestConversationStart(
        whenActive: @escaping @MainActor (@MainActor () -> Bool) async -> Bool
    ) async -> StartRequest {
        guard !Task.isCancelled else { return .unavailable }
        guard startRequestID == nil, !isConversationActive, callID == nil else { return .alreadyInProgress }
        // A Connect-only handshake has no Start request. Don't report it as one.
        guard state != .connecting else { return .connectionInProgress }
        guard state == .disconnected || state == .ready else { return .unavailable }
        let id = UUID()
        startRequestID = id
        let isCurrent: @MainActor () -> Bool = { [weak self] in self?.startRequestID == id }
        guard await whenActive(isCurrent), isCurrent(), !Task.isCancelled else {
            if isCurrent() { startRequestID = nil }
            return .unavailable
        }

        return .accepted(Task { @MainActor in
            defer { if isCurrent() { self.startRequestID = nil } }
            guard isCurrent(), !Task.isCancelled else { return }
            if self.state == .disconnected { await self.connectTransport() }
            guard isCurrent(), self.state == .ready, !Task.isCancelled else { return }
            // The handshake can finish while a system prompt has the scene inactive.
            guard await whenActive(isCurrent), isCurrent(), !Task.isCancelled else {
                if isCurrent(), !Task.isCancelled {
                    self.errorMessage = "Open Converse and tap Start conversation again."
                }
                return
            }
            // Subsequent requests see either this reservation or an active conversation.
            self.startRequestID = nil
            await self.startConversation()
        })
    }

    /// Starts the hands-free conversation. The connection must be Ready. Requests one
    /// call first; capture starts only once iOS has started it.
    public func startConversation() async {
        guard state == .ready, !isConversationActive, callID == nil else { return }
        errorMessage = nil
        let id = UUID()
        callID = id
        // A Mute while iOS starts the call must hold once the conversation begins.
        isMuted = false
        do {
            try await call.start(id: id)
        } catch {
            // Refused or not started in time. The connection stays as it was.
            if callID == id {
                callID = nil
                // Only the error's domain and code: never its description or user info.
                let failure = error as NSError
                log("Call did not start: \(failure.domain) code \(failure.code)")
                errorMessage = "iOS did not start the call. End any other call and try again."
            }
            return
        }
        // End conversation, Disconnect or iOS may have ended the call meanwhile.
        guard callID == id else { return }
        guard state == .ready else {
            endCall(failed: true)
            return
        }
        isConversationActive = true
        conversationStartedAt = Date()
        await resumeListeningIfActive()
    }

    /// Clearing the id first makes the call's own end callback a stale one.
    private func endCall(failed: Bool) {
        guard let id = callID else { return }
        callID = nil
        isMuted = false
        call.end(id: id, failed: failed)
    }

    /// iOS ended the call (the user, another call, or the system).
    private func callEnded(inBackground: Bool) {
        cancelOverlapCapture()
        callID = nil
        isMuted = false
        if inBackground { disconnect() } else { endConversation() }
    }

    private func muteChanged(_ muted: Bool) {
        isMuted = muted
        if muted {
            cancelOverlapCapture()
            // Discard a transcript held for an interrupted reply. The reply keeps draining.
            if heldText != nil {
                heldText = nil
                state = .ready
                return
            }
            // Discard the turn, including preparation and finalization. Nothing is sent.
            guard state == .recording else { return }
            captureID = nil
            isFinalizing = false
            isPreparing = false
            timer.cancel()
            silenceTimer.cancel()
            recognition.cancel()
            state = .ready
        } else {
            // While a reply is in progress, listening resumes after it finishes.
            if state == .playing { Task { @MainActor [weak self] in await self?.startOverlapCapture() } }
            Task { @MainActor [weak self] in await self?.resumeListeningIfActive() }
        }
    }

    /// Listens during a reply. The first recognized words interrupt it (`bargeIn`).
    /// Until then it changes no state, schedules no timers and sends nothing.
    private func startOverlapCapture() async {
        guard isConversationActive, !isMuted, state == .playing, captureID == nil else { return }
        let id = UUID()
        captureID = id
        overlapCaptureID = id
        do {
            try await recognition.start(onSpeech: { [weak self] in
                guard let self else { return }
                if self.overlapCaptureID == id {
                    self.bargeIn(capture: id)
                } else if self.captureID == id {
                    self.speechDetected(capture: id)
                }
            }, onFailure: { [weak self] in
                guard let self, self.captureID == id else { return }
                self.captureFailed(nil)
            })
        } catch {
            guard captureID == id else { return }
            captureFailed(error)
        }
    }

    /// The user spoke over the reply: stop playing it and make the capture the next turn.
    private func bargeIn(capture id: UUID) {
        guard state == .playing, overlapCaptureID == id, let current = reply else { return }
        overlapCaptureID = nil
        reply?.interrupted = true
        if current.networkFinished {
            // Nothing more will arrive.
            clearReply()
        } else {
            let pending = playback
            playback = nil
            pending?.cancel()
            player.stop()
        }
        state = .recording
        isFinalizing = false
        isPreparing = false
        scheduleCaptureLimit(capture: id)
        speechDetected(capture: id)
    }

    private func scheduleCaptureLimit(capture id: UUID) {
        timer.schedule(after: Self.captureLimitSeconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.captureID == id else { return }
                await self.submitCapture()
            }
        }
    }

    private func cancelOverlapCapture() {
        guard overlapCaptureID != nil else { return }
        captureID = nil
        overlapCaptureID = nil
        recognition.cancel()
    }

    /// Ends the conversation. Capture and playback are cancelled. The
    /// connection stays open unless the server is still sending the reply (waiting, or
    /// playing before `agent.done`): the protocol cannot cancel a turn, so that case
    /// closes the connection.
    public func endConversation() {
        endCall(failed: false)
        guard isConversationActive else { return }
        isConversationActive = false
        conversationStartedAt = nil
        cancelOverlapCapture()
        heldText = nil
        if let reply, !reply.networkFinished {
            disconnect()
            return
        }
        captureID = nil
        isFinalizing = false
        isPreparing = false
        timer.cancel()
        silenceTimer.cancel()
        recognition.cancel()
        clearReply()
        if state == .recording || state == .waiting || state == .playing { state = .ready }
    }

    /// Begins one listening turn. Used by the conversation loop; not exposed in the UI.
    public func startCapture() async {
        guard state == .ready else { return }
        let id = UUID()
        captureID = id
        state = .recording
        // Permissions and model preparation can suspend. Do not allow submit
        // until startup finishes.
        isFinalizing = true
        isPreparing = true
        do {
            try await recognition.start(onSpeech: { [weak self] in
                guard let self, self.captureID == id else { return }
                self.speechDetected(capture: id)
            }, onFailure: { [weak self] in
                guard let self, self.captureID == id else { return }
                self.captureFailed(nil)
            })
            guard captureID == id else { return }
            isFinalizing = false
            isPreparing = false
            scheduleCaptureLimit(capture: id)
        } catch {
            guard captureID == id else { return }
            captureFailed(error)
        }
    }

    // Each transcript change restarts the silence countdown, so it only runs
    // after speech has been heard.
    private func speechDetected(capture id: UUID) {
        guard state == .recording, !isFinalizing else { return }
        silenceTimer.schedule(after: Self.silenceSeconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.captureID == id else { return }
                await self.submitCapture()
            }
        }
    }

    private func captureFailed(_ error: Error?) {
        log("Speech permission or recognition failed")
        errorMessage = (error as? SpeechCaptureError)?.message ?? SpeechCaptureError.recognitionFailed.message
        // A failing recognizer must not retry in a loop.
        endCall(failed: true)
        isConversationActive = false
        conversationStartedAt = nil
        captureID = nil
        overlapCaptureID = nil
        heldText = nil
        isFinalizing = false
        isPreparing = false
        timer.cancel()
        silenceTimer.cancel()
        recognition.cancel()
        state = .ready
        // A reply still arriving can't be cancelled: close the connection.
        if let reply, !reply.networkFinished {
            disconnect(failed: true)
        } else {
            clearReply()
        }
    }

    private func resumeListeningIfActive() async {
        if isConversationActive, !isMuted, state == .ready { await startCapture() }
    }

    public func submitCapture() async {
        guard state == .recording, !isFinalizing, let id = captureID else { return }
        isFinalizing = true
        timer.cancel()
        silenceTimer.cancel()
        let text: String
        do {
            text = try await recognition.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            guard captureID == id else { return }
            captureFailed(error)
            return
        }
        guard captureID == id else { return }
        captureID = nil
        isFinalizing = false
        recognition.cancel()
        guard !text.isEmpty else {
            // Nothing was said before the limit: keep listening.
            state = .ready
            await resumeListeningIfActive()
            return
        }
        guard text.utf8.count <= Self.maxTextBytes else {
            log("Recognized text exceeds \(Self.maxTextBytes) UTF-8 bytes")
            errorMessage = "That was too long to send. Try a shorter turn."
            state = .ready
            await resumeListeningIfActive()
            return
        }
        // An interrupted reply is still arriving: the server would close the socket on a new turn.
        if let current = reply, current.interrupted, !current.networkFinished {
            heldText = text
            state = .waiting
            return
        }
        await send(text)
    }

    private func send(_ text: String) async {
        struct UserText: Encodable {
            let type = "user.text"
            let text: String
        }
        let connection = connectionID
        let pendingReply = Reply()
        do {
            let data = try JSONEncoder().encode(UserText(text: text))
            guard data.count <= 32768 else {
                log("Outgoing frame exceeds 32768 UTF-8 bytes")
                errorMessage = "That was too long to send. Try a shorter turn."
                state = .ready
                await resumeListeningIfActive()
                return
            }
            reply = pendingReply
            response = ResponseAccumulator()
            state = .waiting
            try await transport.send(text: String(decoding: data, as: UTF8.self))
        } catch {
            guard connectionID == connection, reply?.id == pendingReply.id else { return }
            log("WebSocket send failed")
            errorMessage = "Sending to the server failed."
            disconnect(failed: true)
        }
    }

    private func startReceiving(connection: UUID) {
        receiver = Task { @MainActor [weak self, transport] in
            do {
                while !Task.isCancelled {
                    let frame = try await transport.receive()
                    guard let self, self.connectionID == connection, !Task.isCancelled else { return }
                    // Frames are valid while waiting for the reply and while it is still arriving.
                    guard let reply = self.reply, !reply.networkFinished,
                          reply.interrupted || self.state == .waiting || self.state == .playing else {
                        throw ResponseError.invalid
                    }
                    let id = reply.id
                    switch try self.response.consume(frame) {
                    case .text:
                        break
                    case .audio(let pcm):
                        // The user spoke over this reply: validated above, never played.
                        if reply.interrupted { break }
                        // The first chunk prepares the player. Its start callback marks Playing.
                        do {
                            if !reply.playerBegun {
                                self.reply?.playerBegun = true
                                try self.player.beginStream(onStarted: { [weak self] in
                                    guard let self, self.connectionID == connection,
                                          self.reply?.id == id else { return }
                                    self.state = .playing
                                    Task { @MainActor [weak self] in await self?.startOverlapCapture() }
                                }, onFailure: { [weak self] in
                                    guard let self, self.connectionID == connection,
                                          self.reply?.id == id else { return }
                                    self.playbackFailed()
                                })
                            }
                            guard self.reply?.id == id else { return }
                            try self.player.enqueue(pcm: pcm)
                        } catch {
                            guard self.reply?.id == id else { return }
                            self.playbackFailed()
                            return
                        }
                    case .done:
                        if reply.interrupted {
                            self.reply?.networkFinished = true
                            await self.interruptedReplyFinished()
                            break
                        }
                        guard reply.playerBegun else { throw ResponseError.invalid }
                        self.reply?.networkFinished = true
                        self.finishPlayback(connection: connection, reply: id)
                    }
                }
            } catch {
                guard let self, self.connectionID == connection, !Task.isCancelled else { return }
                self.log("WebSocket receive or response validation failed")
                self.errorMessage = "The connection to the server failed."
                self.disconnect(failed: true)
            }
        }
    }

    /// Invalidate before stop/cancel, which may synchronously deliver callbacks.
    private func clearReply() {
        reply = nil
        response = ResponseAccumulator()
        let pending = playback
        playback = nil
        pending?.cancel()
        player.stop()
    }

    private func interruptedReplyFinished() async {
        clearReply()
        if let text = heldText {
            heldText = nil
            await send(text)
        }
    }

    private func playbackFailed() {
        log("Audio playback failed")
        errorMessage = "Audio playback failed."
        disconnect(failed: true)
    }

    // The complete reply has arrived. Listening resumes only after the last chunk has played.
    private func finishPlayback(connection: UUID, reply id: UUID) {
        playback = Task { @MainActor [weak self, player] in
            guard self?.connectionID == connection, self?.reply?.id == id,
                  !Task.isCancelled else { return }
            do {
                try await player.endStream()
                guard let self, self.connectionID == connection, self.reply?.id == id,
                      !Task.isCancelled else { return }
                self.reply?.playerDrained = true
                guard self.reply?.networkFinished == true, self.reply?.playerDrained == true else { return }
                self.playback = nil
                self.clearReply()
                if let capture = self.overlapCaptureID, capture == self.captureID {
                    // The listening already running becomes the next turn, without a restart.
                    self.overlapCaptureID = nil
                    self.state = .recording
                    self.scheduleCaptureLimit(capture: capture)
                    return
                }
                self.state = .ready
                // Automatic listening: resume right after the complete reply.
                await self.resumeListeningIfActive()
            } catch {
                guard let self, self.connectionID == connection, self.reply?.id == id,
                      !Task.isCancelled else { return }
                self.playbackFailed()
            }
        }
    }
}

@MainActor
public final class DeadlineTimer: CaptureTimer {
    private var task: Task<Void, Never>?
    public init() {}
    public func schedule(after seconds: TimeInterval, action: @escaping () -> Void) {
        cancel()
        task = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            catch { return }
            action()
        }
    }
    public func cancel() {
        task?.cancel()
        task = nil
    }
}

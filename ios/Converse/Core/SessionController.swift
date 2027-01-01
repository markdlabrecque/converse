import Combine
import Foundation

/// Why a connection ended. The description is safe to log: codes and names only.
public enum DisconnectReason: Equatable, Sendable, CustomStringConvertible {
    case closeCode(Int)
    case networkError(domain: String, code: Int)
    case heartbeatTimeout
    case receiveBufferFull

    public var description: String {
        switch self {
        case .closeCode(let code): return "server close code \(code)"
        case .networkError(let domain, let code): return "network error \(domain) code \(code)"
        case .heartbeatTimeout: return "heartbeat timeout"
        case .receiveBufferFull: return "receive buffer full"
        }
    }
}

public enum LogLevel: Equatable, Sendable {
    /// Persisted by iOS.
    case notice
    case error
}

@MainActor
public protocol ConversationTransport: AnyObject {
    var onDisconnect: ((DisconnectReason) -> Void)? { get set }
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
    /// recognition ends before `finish()`. `onVoiceActivity` reports that the
    /// microphone level is above a fixed threshold. It carries no words and no
    /// audio. Never log recognized text.
    func start(onSpeech: @escaping () -> Void, onVoiceActivity: @escaping () -> Void, onFailure: @escaping () -> Void) async throws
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
/// `beginStream(onStarted:onFailure:onRouteChange:)` once, `enqueue(pcm:sentence:)` for each chunk, then `endStream()`, which returns only
/// after every enqueued chunk has played. `beginStream` and `enqueue` throw if playback cannot
/// run or has been interrupted. `stop()` discards queued audio and makes a pending
/// `endStream()` throw `CancellationError`. The player owns one engine per call: `open()` when the
/// call starts, `close()` when it ends; replies in between reuse it.
@MainActor
public protocol ConversationPlayer: AnyObject {
    /// Creates and starts the call's playback engine. Throws if it cannot start.
    func open() throws
    /// Stops any reply and tears the call's engine down.
    func close()
    /// Start means the node started, not first enqueue. Failure is delivered even before EOF.
    /// `onRouteChange`: the audio route changed (headphones or Bluetooth on or off). The stream
    /// is over and the player is stopped; the conversation continues with the next reply.
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws
    /// `sentence` is the zero-based reply sentence the chunk speaks.
    func enqueue(pcm: Data, sentence: Int) throws
    /// Sentences of the current stream whose first chunk began playing. Kept after `stop()`
    /// and the end of the stream; reset by `beginStream`.
    var sentencesStarted: Int { get }
    func endStream() async throws
    /// Stops the reply and clears the stream. The call's engine keeps running.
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
    /// Tells the call (and its Live Activity) whether the conversation is trying to reconnect.
    func setReconnecting(id: UUID, _ reconnecting: Bool)
}

/// The only words Converse ever speaks itself. Never log them.
public enum FixedPhrase: String {
    case reconnecting = "Reconnecting"
    case connectionLost = "Connection lost"
    case historyFull = "Conversation history is full"
    case replyCutShort = "The reply was cut short"
}

/// Speaks a fixed phrase. After `stop()` returns, a pending completion is never called.
@MainActor
public protocol PhraseSpeaker: AnyObject {
    func speak(_ phrase: FixedPhrase, completion: @escaping @MainActor () -> Void)
    /// Speaks an agent status line with the built-in voice. Its text is never logged.
    func speak(text: String, completion: @escaping @MainActor () -> Void)
    /// Speaks a news headline with the built-in voice after a short pause that leaves room for
    /// the chime. Its text is never logged.
    func speak(headline: String, completion: @escaping @MainActor () -> Void)
    /// Speaks the fixed grouped phrase "N things finished" with the built-in voice, after the same
    /// pause as a headline.
    func speak(finished count: Int, completion: @escaping @MainActor () -> Void)
    func stop()
}

/// The short listening tones and the news chime. They are fixed, never logged and never sent to the server.
public enum ListeningTone: Hashable { case submitted, bargeIn, chime }

/// Plays a listening tone. Playing never blocks and a failure never ends the call.
@MainActor
public protocol TonePlayer: AnyObject {
    func play(_ tone: ListeningTone)
    /// Stops a tone that is playing.
    func stopTones()
}

@MainActor
public final class SessionController: ObservableObject {
    public enum State: String {
        case disconnected, connecting, ready, recording, waiting, playing, reconnecting
    }

    public static let exampleURL = "ws://<Mac Tailscale IP>:8080/conversation"
    public static let urlDefaultsKey = "conversationURL"
    public static let phoneIdentifierDefaultsKey = "phoneIdentifier"
    /// Silence after speech that ends a turn.
    public static let silenceSeconds: TimeInterval = 4.0
    /// Microphone voice activity restarts the silence countdown only this long
    /// after the last transcript change, so a turn submits within about 14 s of it.
    public static let voiceActivityWindowSeconds: TimeInterval = 10
    /// Hard limit for one captured turn.
    public static let captureLimitSeconds: TimeInterval = 300
    /// How long a dropped conversation connection is retried before the conversation ends.
    public static let reconnectWindowSeconds: TimeInterval = 60
    /// How long a first connection may take before Converse gives up.
    public static let connectTimeoutSeconds: TimeInterval = 15
    /// Seconds before each reconnect attempt; the last one repeats.
    public static let reconnectDelays: [TimeInterval] = [1, 2, 4, 8]
    /// The longest the "Connection lost" phrase may delay ending the call.
    public static let connectionLostPhraseLimitSeconds: TimeInterval = 5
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
    @Published public private(set) var isConversationActive = false {
        // The start-screen choice lasts one conversation: End, call ended, failures and drops.
        didSet { if oldValue, !isConversationActive { choice = nil } }
    }
    /// The agent's start-screen list; nil leaves the start screen as it was.
    @Published public private(set) var startChoices: StartChoices?
    /// The picked choice id, sent as `choice` on the WebSocket URL and kept across reconnects.
    @Published public private(set) var choice: String?
    /// The choice the current connection's URL carries.
    private var connectedChoice: String?

    public func showChoices(_ choices: StartChoices?) { startChoices = choices }
    /// Picks the choice for the next Start; nil starts without one.
    public func pick(_ id: String?) { choice = id }
    /// When the current conversation became active; nil whenever `isConversationActive` is false.
    @Published public private(set) var conversationStartedAt: Date?
    /// True while permissions and the speech model are being prepared.
    @Published public private(set) var isPreparing = false
    /// Latest user-visible error. Never contains transcript text.
    @Published public private(set) var error: SessionError?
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
    private let retryTimer: CaptureTimer
    private let windowTimer: CaptureTimer
    private let connectTimer: CaptureTimer
    private let speaker: PhraseSpeaker
    private let tones: TonePlayer
    private let logLine: (LogLevel, String) -> Void
    private let now: () -> Date
    /// When the current reconnect window began, and the numbered attempt in flight.
    private var droppedAt: Date?
    private var connectionID = UUID()
    /// The URL of the current connection, reused when it drops.
    private var connectedURL: URL?
    private var reconnectWindowID: UUID?
    private var connectionLostID: UUID?
    private var startRequestID: UUID?
    private var callID: UUID?
    private var captureID: UUID?
    private var overlapCaptureID: UUID?
    private var lastSpeechAt: Date?
    private var voiceActivityRestarts = 0
    private var receiver: Task<Void, Never>?
    private var playback: Task<Void, Never>?
    private var response = ResponseAccumulator()
    /// `history.full` followed `agent.done`: end the conversation when the reply has played.
    private var historyFullPending = false
    private struct Reply {
        let id = UUID()
        var playerBegun = false
        var networkFinished = false
        var playerDrained = false
        /// The user spoke over it (or the route changed): its audio is dropped and nothing new is sent
        /// until `agent.cancelled` or `agent.done` ends it.
        var interrupted = false
        /// `user.heard` was sent for it. It is sent once per turn.
        var reported = false
        /// It answers `news.details`. Urgent news waits for it.
        var details = false
    }
    private var reply: Reply?
    /// A finalized transcript waiting for the interrupted reply's `agent.cancelled` or `agent.done`.
    private var heldText: String?
    /// The `user.heard` send in flight. The next `user.text` waits for it.
    private var pendingHeard: Task<Void, Never>?
    /// An agent status line is being spoken while the reply is awaited.
    private var statusSpeaking = false
    /// The newest status that arrived while another was spoken; it replaces any older one.
    private var pendingStatus: String?
    /// Unheard `news.item`s of this connection, in arrival order. The server drops its pending
    /// news when the connection closes and sends it again later, so they go with it.
    private var news: [ResponseAccumulator.NewsItem] = []
    /// The items whose chime and headline, or grouped phrase, are playing.
    private var announcing: [ResponseAccumulator.NewsItem] = []
    /// The items last heard, in arrival order. Only the first utterance after them may answer
    /// `details` or `later`.
    private var answerIDs: [String] = []
    /// Grouped items whose `news.details` is still to be sent, one after each details reply.
    private var detailsQueue: [String] = []
    /// Items heard while a reply was in flight. Their `news.heard` follows that reply's `user.heard`.
    private var heardLater: [String] = []
    /// Reply audio (and its sentence) that arrived while an urgent headline played during the wait.
    private var holdingAudio = false
    private var heldAudio: [(Data, Int)] = []

    public init(defaults: UserDefaults = .standard, transport: ConversationTransport,
                recognition: SpeechCapture, timer: CaptureTimer, silenceTimer: CaptureTimer,
                player: ConversationPlayer, call: ConversationCall,
                retryTimer: CaptureTimer, windowTimer: CaptureTimer, connectTimer: CaptureTimer,
                speaker: PhraseSpeaker,
                tones: TonePlayer,
                log: @escaping (LogLevel, String) -> Void = { _, _ in },
                now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.transport = transport
        self.recognition = recognition
        self.timer = timer
        self.silenceTimer = silenceTimer
        self.player = player
        self.call = call
        self.retryTimer = retryTimer
        self.windowTimer = windowTimer
        self.connectTimer = connectTimer
        self.speaker = speaker
        self.tones = tones
        self.logLine = log
        self.now = now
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

    /// Random per-phone identifier, created on first use and kept in UserDefaults.
    /// Sent as the `phone` query item; never shown.
    public var phoneIdentifier: String {
        if let existing = defaults.string(forKey: Self.phoneIdentifierDefaultsKey),
           UUID(uuidString: existing) != nil { return existing }
        let created = UUID().uuidString
        defaults.set(created, forKey: Self.phoneIdentifierDefaultsKey)
        return created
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
        case .reconnecting: return "Reconnecting"
        }
    }

    public func connect() async {
        guard state == .disconnected else { return }
        // A manual connection never inherits a Start waiting for the scene.
        startRequestID = nil
        await connectTransport()
    }

    private func connectTransport() async {
        self.error = nil
        let value = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil else {
            log("Invalid WebSocket URL")
            self.error = .invalidURL
            return
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            log("Invalid WebSocket URL")
            self.error = .invalidURL
            return
        }
        var items = (components.queryItems ?? []).filter { $0.name != "phone" && $0.name != "choice" }
        items.append(URLQueryItem(name: "phone", value: phoneIdentifier))
        components.queryItems = items
        // Fully encoded, so `+`, `&` or `=` in an id reach the server unchanged.
        if let value = choice?.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            components.percentEncodedQueryItems = (components.percentEncodedQueryItems ?? [])
                + [URLQueryItem(name: "choice", value: value)]
        }
        guard let url = components.url else {
            log("Invalid WebSocket URL")
            self.error = .invalidURL
            return
        }
        let id = UUID()
        connectionID = id
        installDisconnectHandler(connection: id)
        connectedURL = url
        connectedChoice = choice
        state = .connecting
        connectTimer.schedule(after: Self.connectTimeoutSeconds) { [weak self] in
            Task { @MainActor in self?.connectTimedOut(id) }
        }
        do {
            try await transport.connect(to: url)
            guard connectionID == id else { return }
            connectTimer.cancel()
            state = .ready
            startReceiving(connection: id)
            sendNewsReady()
        } catch {
            guard connectionID == id else { return }
            connectTimer.cancel()
            log("WebSocket connection failed")
            self.error = .couldNotConnect
            disconnect(failed: true)
        }
    }

    private func connectTimedOut(_ id: UUID) {
        guard connectionID == id, state == .connecting else { return }
        log("WebSocket connection timed out")
        error = .couldNotConnect
        disconnect(failed: true)
    }

    private func installDisconnectHandler(connection id: UUID) {
        transport.onDisconnect = { [weak self] reason in
            guard let self, self.connectionID == id else { return }
            // An attempt's own failure is handled by its connect call.
            guard self.state != .reconnecting else { return }
            self.connectionDropped(reason: reason.description) {
                if self.error == nil {
                    self.error = self.state == .connecting
                        ? .couldNotConnect
                        : .connectionLost
                }
                self.disconnect(failed: true)
            }
        }
    }

    private func log(_ message: String) { logLine(.error, message) }
    private func notice(_ message: String) { logLine(.notice, message) }

    private func secondsSinceDrop() -> String {
        guard let droppedAt else { return "0.0" }
        return String(format: "%.1f", max(0, now().timeIntervalSince(droppedAt)))
    }

    public func disconnect() {
        disconnect(failed: false)
    }

    /// `failed` reports the call as failed: the connection or audio broke, not the user.
    private func disconnect(failed: Bool) {
        if reconnectWindowID != nil {
            notice("Reconnect window ended by the user after \(secondsSinceDrop()) seconds")
        }
        endCall(failed: failed)
        retryTimer.cancel()
        windowTimer.cancel()
        connectTimer.cancel()
        speaker.stop()
        dropNews()
        reconnectWindowID = nil
        connectionLostID = nil
        startRequestID = nil
        connectionID = UUID()
        transport.onDisconnect = nil
        overlapCaptureID = nil
        heldText = nil
        pendingHeard = nil
        captureID = nil
        lastSpeechAt = nil
        voiceActivityRestarts = 0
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
            // An idle connection opened for another choice is replaced, keeping this Start.
            if self.state == .ready, self.connectedChoice != self.choice {
                self.disconnect()
                self.startRequestID = id
            }
            if self.state == .disconnected { await self.connectTransport() }
            guard isCurrent(), self.state == .ready, !Task.isCancelled else { return }
            // The handshake can finish while a system prompt has the scene inactive.
            guard await whenActive(isCurrent), isCurrent(), !Task.isCancelled else {
                if isCurrent(), !Task.isCancelled {
                    self.error = .startInterrupted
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
        self.error = nil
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
                self.error = .callRefused
            }
            return
        }
        // End conversation, Disconnect or iOS may have ended the call meanwhile.
        guard callID == id else { return }
        guard state == .ready else {
            endCall(failed: true)
            return
        }
        do {
            try player.open()
        } catch {
            let failure = error as NSError
            log("Playback did not start: \(failure.domain) code \(failure.code)")
            self.error = .callRefused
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
        player.close()
        call.end(id: id, failed: failed)
    }

    /// iOS ended the call (the user, another call, or the system).
    private func callEnded(inBackground: Bool) {
        cancelOverlapCapture()
        if callID != nil { player.close() }
        callID = nil
        isMuted = false
        if inBackground { disconnect() } else { endConversation() }
    }

    private func muteChanged(_ muted: Bool) {
        isMuted = muted
        if muted {
            stopStatus()
            stopHeadline()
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
            lastSpeechAt = nil
            voiceActivityRestarts = 0
            isFinalizing = false
            isPreparing = false
            timer.cancel()
            silenceTimer.cancel()
            recognition.cancel()
            state = .ready
        } else {
            playUrgentIfDue()
            // While a reply is in progress, listening resumes after it finishes.
            if state == .playing { Task { @MainActor [weak self] in await self?.startOverlapCapture() } }
            Task { @MainActor [weak self] in await self?.resumeListeningIfActive() }
        }
    }

    /// Listens during a reply. The first recognized words interrupt it (`bargeIn`).
    /// Until then it changes no state, schedules no timers and sends nothing.
    private func startOverlapCapture() async {
        guard isConversationActive, !isMuted, state == .playing || (state == .waiting && statusSpeaking),
              captureID == nil else { return }
        let id = UUID()
        captureID = id
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        overlapCaptureID = id
        do {
            try await recognition.start(onSpeech: { [weak self] in
                guard let self else { return }
                if self.overlapCaptureID == id {
                    self.bargeIn(capture: id)
                } else if self.captureID == id {
                    self.speechDetected(capture: id)
                }
            }, onVoiceActivity: { [weak self] in
                guard let self, self.overlapCaptureID != id else { return }
                self.voiceActivityDetected(capture: id)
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
        // While waiting, only a status capture runs: speaking over a status interrupts the turn.
        guard state == .playing || state == .waiting, overlapCaptureID == id, let current = reply else { return }
        if historyFullPending { return historyFull() }
        overlapCaptureID = nil
        stopStatus()
        detailsQueue = []
        reportHeard(heardCount())
        reply?.interrupted = true
        if current.networkFinished {
            // Nothing more will arrive.
            clearReply()
            sendHeardLater()
        } else {
            let pending = playback
            playback = nil
            pending?.cancel()
            player.stop()
        }
        tones.play(.bargeIn)
        state = .recording
        isFinalizing = false
        isPreparing = false
        scheduleCaptureLimit(capture: id)
        speechDetected(capture: id)
    }

    /// The audio route changed during a reply: drop the rest of it like a barge-in and keep
    /// the call. Nothing is spoken and no error is shown.
    /// Everything but resuming listening happens synchronously, so frames and player
    /// completions that run next already see the reply as interrupted.
    private func playbackRouteChanged(connection: UUID) {
        guard state == .waiting || state == .playing, let current = reply, !current.interrupted else { return }
        if historyFullPending { return historyFull() }
        log("Audio route changed during a reply")
        cutReply(current, connection: connection)
    }

    /// Drops the rest of a playing reply with the cut-off rules: the route changed or urgent news came.
    private func cutReply(_ current: Reply, connection: UUID) {
        detailsQueue = []
        reportHeard(heardCount())
        reply?.interrupted = true
        let pending = playback
        playback = nil
        pending?.cancel()
        if current.networkFinished {
            clearReply()
            sendHeardLater()
        } else {
            player.stop()
        }
        if let id = overlapCaptureID, captureID == id {
            overlapCaptureID = nil
            state = .recording
            isFinalizing = false
            isPreparing = false
            scheduleCaptureLimit(capture: id)
        } else {
            state = .ready
            Task { @MainActor [weak self] in
                guard let self, self.connectionID == connection else { return }
                await self.resumeListeningIfActive()
            }
        }
    }

    private func scheduleCaptureLimit(capture id: UUID) {
        timer.schedule(after: Self.captureLimitSeconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.captureID == id else { return }
                await self.submitCapture(reason: .captureLimit)
            }
        }
    }

    private func cancelOverlapCapture() {
        guard overlapCaptureID != nil else { return }
        captureID = nil
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        overlapCaptureID = nil
        recognition.cancel()
    }

    /// Ends the conversation. Capture and playback are cancelled. The connection stays
    /// open, and a reply that has fully arrived is reported as heard up to what played.
    /// While the server is still sending the reply (waiting, or playing before `agent.done`),
    /// ending closes the connection instead, with no report.
    public func endConversation() {
        endCall(failed: false)
        if state == .reconnecting {
            disconnect()
            return
        }
        guard isConversationActive else { return }
        isConversationActive = false
        dropHeldAudio()
        stopHeadline()
        answerIDs = []
        detailsQueue = []
        conversationStartedAt = nil
        cancelOverlapCapture()
        heldText = nil
        if let reply, !reply.networkFinished {
            disconnect()
            return
        }
        captureID = nil
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        isFinalizing = false
        isPreparing = false
        timer.cancel()
        silenceTimer.cancel()
        recognition.cancel()
        if reply != nil, !historyFullPending {
            reportHeard(heardCount())
            sendHeardLater()
        }
        clearReply()
        if state == .recording || state == .waiting || state == .playing { state = .ready }
    }

    /// Begins one listening turn. Used by the conversation loop; not exposed in the UI.
    public func startCapture() async {
        guard state == .ready else { return }
        let id = UUID()
        captureID = id
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        state = .recording
        // Permissions and model preparation can suspend. Do not allow submit
        // until startup finishes.
        isFinalizing = true
        isPreparing = true
        do {
            try await recognition.start(onSpeech: { [weak self] in
                guard let self, self.captureID == id else { return }
                self.speechDetected(capture: id)
            }, onVoiceActivity: { [weak self] in
                self?.voiceActivityDetected(capture: id)
            }, onFailure: { [weak self] in
                guard let self, self.captureID == id else { return }
                self.captureFailed(nil)
            })
            guard captureID == id else { return }
            isFinalizing = false
            isPreparing = false
            scheduleCaptureLimit(capture: id)
            playNewsIfQuiet()
        } catch {
            guard captureID == id else { return }
            captureFailed(error)
        }
    }

    // Each transcript change restarts the silence countdown, so it only runs
    // after speech has been heard.
    private func speechDetected(capture id: UUID) {
        guard state == .recording, !isFinalizing else { return }
        stopHeadline()
        lastSpeechAt = now()
        scheduleSilence(capture: id)
    }

    // Microphone level above the threshold keeps a running countdown from
    // cutting off a long sentence the recognizer has not yet reported. It never
    // starts a countdown, and stops helping 10 s after the last transcript change.
    private func voiceActivityDetected(capture id: UUID) {
        guard state == .recording, !isFinalizing, captureID == id, overlapCaptureID != id,
              let last = lastSpeechAt,
              now().timeIntervalSince(last) < Self.voiceActivityWindowSeconds else { return }
        voiceActivityRestarts += 1
        scheduleSilence(capture: id)
    }

    private func scheduleSilence(capture id: UUID) {
        silenceTimer.schedule(after: Self.silenceSeconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.captureID == id else { return }
                await self.submitCapture(reason: .silence)
            }
        }
    }

    private func captureFailed(_ error: Error?) {
        log("Speech permission or recognition failed")
        self.error = .capture((error as? SpeechCaptureError) ?? .recognitionFailed)
        dropHeldAudio()
        stopHeadline()
        answerIDs = []
        detailsQueue = []
        // A failing recognizer must not retry in a loop.
        endCall(failed: true)
        isConversationActive = false
        conversationStartedAt = nil
        captureID = nil
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        overlapCaptureID = nil
        heldText = nil
        isFinalizing = false
        isPreparing = false
        timer.cancel()
        silenceTimer.cancel()
        recognition.cancel()
        state = .ready
        // A reply still arriving closes the connection. One that has arrived is reported
        // like End conversation, so the open connection can take the next turn.
        if let reply, !reply.networkFinished {
            disconnect(failed: true)
        } else {
            if reply != nil, !historyFullPending {
                reportHeard(heardCount())
                sendHeardLater()
            }
            clearReply()
        }
    }

    private func resumeListeningIfActive() async {
        if isConversationActive, !isMuted, state == .ready { await startCapture() }
    }

    private enum SubmitReason: CustomStringConvertible {
        case silence, captureLimit
        var description: String { self == .silence ? "silence" : "capture limit" }
    }

    public func submitCapture() async { await submitCapture(reason: .silence) }

    private func submitCapture(reason: SubmitReason) async {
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
        let restarts = voiceActivityRestarts
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        isFinalizing = false
        recognition.cancel()
        notice("Capture submitted: \(reason), \(text.utf8.count) UTF-8 bytes, \(restarts) voice-activity restarts")
        guard !text.isEmpty else {
            // Nothing was said before the limit: keep listening.
            state = .ready
            await resumeListeningIfActive()
            return
        }
        // Only the first utterance after a headline or group may answer it, as the whole utterance.
        let answers = answerIDs
        answerIDs = []
        let word = String(text.lowercased().filter { $0.isLetter || $0.isNumber })
        guard text.utf8.count <= Self.maxTextBytes else {
            log("Recognized text exceeds \(Self.maxTextBytes) UTF-8 bytes")
            self.error = .tooLong
            state = .ready
            await resumeListeningIfActive()
            return
        }
        tones.play(.submitted)
        // An interrupted reply is still arriving: the server would close the socket on a new turn.
        if let current = reply, current.interrupted, !current.networkFinished {
            heldText = text
            state = .waiting
            return
        }
        if let first = answers.first, word == "details" {
            // A group's details follow one another, in arrival order.
            detailsQueue = Array(answers.dropFirst())
            return await send(NewsFrame(type: "news.details", id: first))
        }
        if !answers.isEmpty, word == "later" {
            state = .ready
            return await resumeListeningIfActive()
        }
        await send(UserText(text: text))
    }

    private struct UserText: Encodable {
        let type = "user.text"
        let text: String
    }
    private struct NewsFrame: Encodable {
        let type: String
        let id: String
    }

    /// Starts a turn with `user.text` or `news.details`.
    private func send<Frame: Encodable>(_ frame: Frame) async {
        let connection = connectionID
        // The heard report for the previous turn always goes first.
        if let heard = pendingHeard {
            pendingHeard = nil
            await heard.value
            guard connectionID == connection else { return }
        }
        var pendingReply = Reply()
        pendingReply.details = (frame as? NewsFrame)?.type == "news.details"
        do {
            let data = try JSONEncoder().encode(frame)
            guard data.count <= 32768 else {
                log("Outgoing frame exceeds 32768 UTF-8 bytes")
                self.error = .tooLong
                state = .ready
                await resumeListeningIfActive()
                return
            }
            reply = pendingReply
            response = ResponseAccumulator()
            historyFullPending = false
            state = .waiting
            try await transport.send(text: String(decoding: data, as: UTF8.self))
            // Urgent news held behind the utterance plays now, before the reply.
            if connectionID == connection, reply?.id == pendingReply.id { playUrgentIfDue() }
        } catch {
            guard connectionID == connection, reply?.id == pendingReply.id else { return }
            let failure = error as NSError
            connectionDropped(reason: "send failed: \(failure.domain) code \(failure.code)") {
                self.log("WebSocket send failed")
                self.error = .sendFailed
                self.disconnect(failed: true)
            }
        }
    }

    private func startReceiving(connection: UUID) {
        receiver = Task { @MainActor [weak self, transport] in
            do {
                while !Task.isCancelled {
                    let frame = try await transport.receive()
                    guard let self, self.connectionID == connection, !Task.isCancelled else { return }
                    // News may arrive at any time, also during a turn; it is held until a quiet moment.
                    if let item = try ResponseAccumulator.news(frame) {
                        self.news.append(item)
                        self.playNewsIfQuiet()
                        self.playUrgentIfDue()
                        continue
                    }
                    // The server answers `news.heard` this way when history is full.
                    if self.reply == nil, ResponseAccumulator.isHistoryFull(frame) {
                        self.transport.onDisconnect = nil
                        self.historyFull()
                        return
                    }
                    // A spoken reply that could not be stored: no reconnect when the server closes,
                    // and the conversation ends once the reply has finished playing.
                    if self.response.finishedReply, (try? self.response.consume(frame)) == .historyFull {
                        self.transport.onDisconnect = nil
                        if let reply = self.reply, !reply.interrupted { self.historyFullPending = true } else { self.historyFull() }
                        return
                    }
                    // Frames are valid while waiting for the reply and while it is still arriving.
                    guard let reply = self.reply, !reply.networkFinished,
                          reply.interrupted || self.state == .waiting || self.state == .playing else {
                        throw ResponseError.invalid
                    }
                    let id = reply.id
                    // Anything the accumulator rejects (including malformed JSON) is a protocol failure.
                    let event: ResponseEvent
                    do { event = try self.response.consume(frame) } catch { throw ResponseError.invalid }
                    switch event {
                    case .status(let text):
                        self.statusReceived(text)
                    case .sentence:
                        break
                    case .audio(let pcm):
                        // The user spoke over this reply: validated above, never played.
                        if reply.interrupted { break }
                        // An urgent headline is playing: the reply follows it.
                        if self.holdingAudio {
                            self.heldAudio.append((pcm, self.response.sentences - 1))
                            break
                        }
                        guard self.playAudio(pcm, sentence: self.response.sentences - 1,
                                             connection: connection, reply: id) else { return }
                    case .historyFull:
                        self.historyFull()
                        return
                    case .failed:
                        if !reply.reported {
                            // The server closes once it has the report: no Reconnecting.
                            self.transport.onDisconnect = nil
                            self.reportHeard(self.heardCount())
                            let pending = self.playback
                            self.playback = nil
                            pending?.cancel()
                            self.player.stop()
                            await self.pendingHeard?.value
                            guard self.connectionID == connection, self.reply?.id == id else { return }
                        }
                        self.replyCutShort()
                        return
                    case .cancelled:
                        // Answers the heard report of an interrupted reply, like its `agent.done`.
                        self.reply?.networkFinished = true
                        await self.interruptedReplyFinished()
                    case .done:
                        if reply.interrupted {
                            self.reply?.networkFinished = true
                            await self.interruptedReplyFinished()
                            break
                        }
                        guard reply.playerBegun || (self.holdingAudio && !self.heldAudio.isEmpty) else {
                            throw ResponseError.invalid
                        }
                        self.reply?.networkFinished = true
                        // Held audio finishes playback once the urgent headline ends.
                        if !self.holdingAudio { self.finishPlayback(connection: connection, reply: id) }
                    }
                }
            } catch {
                guard let self, self.connectionID == connection, !Task.isCancelled else { return }
                let fallback = {
                    self.log("WebSocket receive or response validation failed")
                    self.error = .receiveFailed
                    self.disconnect(failed: true)
                }
                // A protocol violation is the server's fault, not the network's.
                if error is ResponseError {
                    fallback()
                } else {
                    let failure = error as NSError
                    self.connectionDropped(reason: "receive failed: \(failure.domain) code \(failure.code)", fallback)
                }
            }
        }
    }

    // MARK: News

    /// Opts this connection in to news. Not awaited: a failed send surfaces like any other.
    private func sendNewsReady() {
        Task { [transport] in try? await transport.send(text: #"{"type":"news.ready"}"#) }
    }

    /// Announces unheard news at a quiet moment: listening with no words yet in the utterance,
    /// no turn, reply or phrase running, and not muted. An urgent item plays alone; two or more
    /// others are grouped as "N things finished"; one plays its headline.
    private func playNewsIfQuiet() {
        guard isConversationActive, !isMuted, state == .recording, captureID != nil,
              !isFinalizing, !isPreparing, overlapCaptureID == nil, lastSpeechAt == nil,
              reply == nil, heldText == nil, !statusSpeaking, announcing.isEmpty,
              connectionLostID == nil, let first = news.first else { return }
        if let urgent = news.first(where: \.urgent) { return announce([urgent]) }
        announce(news.count > 1 ? news : [first])
    }

    /// Urgent news does not wait for a quiet moment. It cuts off an ordinary reply that is
    /// playing, and plays while a reply is awaited, holding its audio. It waits for words in the
    /// utterance (until they are sent), an announcement, a details reply and mute.
    private func playUrgentIfDue() {
        guard isConversationActive, !isMuted, announcing.isEmpty, connectionLostID == nil,
              let urgent = news.first(where: \.urgent),
              let current = reply, !current.interrupted, !current.details, !historyFullPending else { return }
        if current.playerBegun {
            cutReply(current, connection: connectionID)
        } else if state == .waiting {
            stopStatus()
            cancelOverlapCapture()
            holdingAudio = true
        } else { return }
        announce([urgent])
    }

    private func announce(_ items: [ResponseAccumulator.NewsItem]) {
        announcing = items
        let ids = items.map(\.id)
        let done: @MainActor () -> Void = { [weak self] in
            guard let self, self.announcing.map(\.id) == ids else { return }
            self.announced(ids)
        }
        tones.play(.chime)
        if items.count > 1 {
            speaker.speak(finished: items.count, completion: done)
        } else {
            speaker.speak(headline: items[0].headline, completion: done)
        }
    }

    /// The announcement finished: each item is heard and joins history.
    private func announced(_ ids: [String]) {
        announcing = []
        news.removeAll { ids.contains($0.id) }
        answerIDs = ids
        // The server closes on `news.heard` during a turn: it follows the reply's `user.heard`.
        if reply != nil { heardLater += ids } else { ids.forEach(sendHeard) }
        flushHeldAudio()
        playNewsIfQuiet()
        playUrgentIfDue()
    }

    /// Chained after any earlier report; the next turn waits for this one.
    private func sendHeard(_ id: String) {
        let earlier = pendingHeard
        let frame = (try? JSONEncoder().encode(NewsFrame(type: "news.heard", id: id))) ?? Data()
        pendingHeard = Task { @MainActor [transport] in
            await earlier?.value
            try? await transport.send(text: String(decoding: frame, as: UTF8.self))
        }
    }

    /// Call right after a reply's `user.heard`.
    private func sendHeardLater() {
        let ids = heardLater
        heardLater = []
        ids.forEach(sendHeard)
    }

    /// Stops a chime, headline or grouped phrase that is playing. Its items stay in line, unheard.
    private func stopHeadline() {
        guard !announcing.isEmpty else { return }
        announcing = []
        speaker.stop()
        tones.stopTones()
        flushHeldAudio()
    }

    /// Plays the reply audio held during an urgent headline, then finishes it if it has all arrived.
    private func flushHeldAudio() {
        guard holdingAudio else { return }
        let held = heldAudio
        dropHeldAudio()
        guard let current = reply, !current.interrupted else { return }
        let connection = connectionID
        for (pcm, sentence) in held {
            guard playAudio(pcm, sentence: sentence, connection: connection, reply: current.id) else { return }
        }
        if current.networkFinished, reply?.playerBegun == true { finishPlayback(connection: connection, reply: current.id) }
    }

    private func dropHeldAudio() {
        holdingAudio = false
        heldAudio = []
    }

    /// The connection is closing: the server drops its pending news and sends it again later.
    private func dropNews() {
        detailsQueue = []
        heardLater = []
        dropHeldAudio()
        stopHeadline()
        news = []
        answerIDs = []
    }

    /// Plays one chunk of reply audio. The first chunk prepares the player; its start callback
    /// marks Playing. False when playback failed or the reply changed.
    private func playAudio(_ pcm: Data, sentence: Int, connection: UUID, reply id: UUID) -> Bool {
        do {
            if reply?.playerBegun == false {
                // No status is spoken once reply audio starts.
                stopStatus()
                reply?.playerBegun = true
                try player.beginStream(onStarted: { [weak self] in
                    guard let self, self.connectionID == connection, self.reply?.id == id else { return }
                    self.state = .playing
                    Task { @MainActor [weak self] in await self?.startOverlapCapture() }
                }, onFailure: { [weak self] in
                    guard let self, self.connectionID == connection, self.reply?.id == id else { return }
                    self.playbackFailed()
                }, onRouteChange: { [weak self] in
                    guard let self, self.connectionID == connection, self.reply?.id == id else { return }
                    self.playbackRouteChanged(connection: connection)
                })
            }
            guard reply?.id == id else { return false }
            try player.enqueue(pcm: pcm, sentence: sentence)
            return true
        } catch {
            guard reply?.id == id else { return false }
            playbackFailed()
            return false
        }
    }

    // MARK: Reconnecting

    /// A drop during an active conversation is retried; anything else takes `fallback`.
    private func connectionDropped(reason: String, _ fallback: () -> Void) {
        if isConversationActive, callID != nil, state != .connecting, state != .reconnecting {
            notice("Connection dropped during conversation: \(reason)")
            beginReconnecting()
        } else if state != .reconnecting {
            fallback()
        }
    }

    private func beginReconnecting() {
        guard let id = callID else { return }
        let window = UUID()
        reconnectWindowID = window
        droppedAt = now()
        connectionID = UUID()
        transport.onDisconnect = nil
        receiver?.cancel()
        receiver = nil
        transport.disconnect()
        cancelOverlapCapture()
        captureID = nil
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        isFinalizing = false
        isPreparing = false
        timer.cancel()
        silenceTimer.cancel()
        dropNews()
        recognition.cancel()
        heldText = nil
        pendingHeard = nil
        clearReply()
        error = nil
        state = .reconnecting
        call.setReconnecting(id: id, true)
        speaker.speak(.reconnecting) {}
        windowTimer.schedule(after: Self.reconnectWindowSeconds) { [weak self] in
            Task { @MainActor in self?.windowExpired(window) }
        }
        scheduleAttempt(0, window: window)
    }

    private func scheduleAttempt(_ n: Int, window: UUID) {
        let delays = Self.reconnectDelays
        retryTimer.schedule(after: delays[min(n, delays.count - 1)]) { [weak self] in
            Task { @MainActor in
                guard let self, self.reconnectWindowID == window else { return }
                await self.attemptReconnect(n, window: window)
            }
        }
    }

    private func attemptReconnect(_ n: Int, window: UUID) async {
        guard reconnectWindowID == window, state == .reconnecting, let url = connectedURL else { return }
        let id = UUID()
        connectionID = id
        installDisconnectHandler(connection: id)
        do {
            try await transport.connect(to: url)
            guard reconnectWindowID == window, connectionID == id else {
                // The window ended or the user left meanwhile: drop the late connection.
                if state == .disconnected { transport.disconnect() }
                return
            }
            notice("Reconnect attempt \(n + 1) at \(secondsSinceDrop()) seconds: connected")
            notice("Reconnect window ended: reconnected after \(secondsSinceDrop()) seconds")
            reconnectWindowID = nil
            windowTimer.cancel()
            retryTimer.cancel()
            speaker.stop()
            state = .ready
            startReceiving(connection: id)
            sendNewsReady()
            if let call = callID { self.call.setReconnecting(id: call, false) }
            await resumeListeningIfActive()
        } catch {
            guard reconnectWindowID == window, connectionID == id else { return }
            let failure = error as NSError
            notice("Reconnect attempt \(n + 1) at \(secondsSinceDrop()) seconds: failed \(failure.domain) code \(failure.code)")
            log("WebSocket reconnect failed")
            scheduleAttempt(n + 1, window: window)
        }
    }

    /// The server has no room left for this phone's history. No reconnect: speak, then end failed.
    private func historyFull() {
        endWithPhrase(.historyFull, error: .historyFull, notice: "Conversation ended: history full")
    }

    /// Speech failed on the server after part of the reply was sent. The server closes the
    /// connection, so the receiver is cancelled first: no Reconnecting. Speak, then end failed.
    private func replyCutShort() {
        endWithPhrase(.replyCutShort, error: .replyCutShort, notice: "Conversation ended: reply cut short")
    }

    private func endWithPhrase(_ phrase: FixedPhrase, error failure: SessionError, notice text: String) {
        notice(text)
        connectionID = UUID()
        transport.onDisconnect = nil
        receiver?.cancel()
        receiver = nil
        transport.disconnect()
        cancelOverlapCapture()
        captureID = nil
        lastSpeechAt = nil
        voiceActivityRestarts = 0
        isFinalizing = false
        isPreparing = false
        timer.cancel()
        silenceTimer.cancel()
        dropNews()
        recognition.cancel()
        heldText = nil
        pendingHeard = nil
        clearReply()
        historyFullPending = false
        retryTimer.cancel()
        reconnectWindowID = nil
        isConversationActive = false
        conversationStartedAt = nil
        state = .disconnected
        error = failure
        guard let id = callID else { return }
        let token = UUID()
        connectionLostID = token
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.connectionLostID == token else { return }
            self.connectionLostID = nil
            if self.callID == id { self.endCall(failed: true) }
        }
        speaker.speak(phrase, completion: finish)
        windowTimer.schedule(after: Self.connectionLostPhraseLimitSeconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.connectionLostID == token else { return }
                self.speaker.stop()
                finish()
            }
        }
    }

    private func windowExpired(_ window: UUID) {
        guard reconnectWindowID == window, state == .reconnecting else { return }
        notice("Reconnect window ended: gave up after \(secondsSinceDrop()) seconds")
        reconnectWindowID = nil
        connectionID = UUID()
        transport.onDisconnect = nil
        retryTimer.cancel()
        // Also cancels an attempt whose connect never returns.
        transport.disconnect()
        isConversationActive = false
        conversationStartedAt = nil
        state = .disconnected
        error = .connectionLost
        guard let id = callID else { return }
        call.setReconnecting(id: id, false)
        let token = UUID()
        connectionLostID = token
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.connectionLostID == token else { return }
            self.connectionLostID = nil
            if self.callID == id { self.endCall(failed: true) }
        }
        speaker.speak(.connectionLost, completion: finish)
        windowTimer.schedule(after: Self.connectionLostPhraseLimitSeconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.connectionLostID == token else { return }
                self.speaker.stop()
                finish()
            }
        }
    }

    /// Sentences of the current reply that started playing, for a reply stopped early.
    private func heardCount() -> Int {
        guard let reply, reply.playerBegun else { return 0 }
        return min(player.sentencesStarted, response.sentences)
    }

    /// Sends `user.heard` once per turn. A send failure surfaces through the receive
    /// or disconnect paths, like any other lost connection.
    private func reportHeard(_ sentences: Int) {
        guard let current = reply, !current.reported else { return }
        reply?.reported = true
        response.heardReported()
        let frame = #"{"type":"user.heard","sentences":\#(sentences)}"#
        pendingHeard = Task { @MainActor [transport] in
            try? await transport.send(text: frame)
        }
    }

    /// A status may be spoken only while the reply is awaited: not after its audio starts,
    /// not once it is interrupted and not while muted.
    private var statusAllowed: Bool {
        guard let reply, !reply.interrupted, !reply.playerBegun else { return false }
        return !isMuted && state == .waiting && announcing.isEmpty
    }

    /// A newer status replaces one not yet spoken. Listening runs while a status is spoken.
    private func statusReceived(_ text: String) {
        guard statusAllowed else { return }
        if statusSpeaking {
            pendingStatus = text
            return
        }
        speakStatus(text)
        Task { @MainActor [weak self] in await self?.startOverlapCapture() }
    }

    private func speakStatus(_ text: String) {
        statusSpeaking = true
        let id = reply?.id
        speaker.speak(text: text) { [weak self] in
            guard let self, self.statusSpeaking, self.reply?.id == id else { return }
            self.statusSpeaking = false
            if let next = self.pendingStatus, self.statusAllowed {
                self.pendingStatus = nil
                return self.speakStatus(next)
            }
            self.pendingStatus = nil
            // Still waiting: stop the listening that ran for the status.
            if self.state == .waiting { self.cancelOverlapCapture() }
        }
    }

    /// Stops a status being spoken and drops the one waiting. Fixed phrases are left alone.
    private func stopStatus() {
        pendingStatus = nil
        guard statusSpeaking else { return }
        statusSpeaking = false
        speaker.stop()
    }

    /// Invalidate before stop/cancel, which may synchronously deliver callbacks.
    private func clearReply() {
        stopStatus()
        reply = nil
        dropHeldAudio()
        let pending = playback
        playback = nil
        pending?.cancel()
        player.stop()
    }

    private func interruptedReplyFinished() async {
        clearReply()
        sendHeardLater()
        if let text = heldText {
            heldText = nil
            await send(UserText(text: text))
        }
    }

    private func playbackFailed() {
        log("Audio playback failed")
        self.error = .playbackFailed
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
                if self.historyFullPending {
                    self.clearReply()
                    return self.historyFull()
                }
                // Every sentence played.
                self.reportHeard(self.response.sentences)
                let details = self.reply?.details == true
                self.clearReply()
                self.sendHeardLater()
                if details, !self.detailsQueue.isEmpty {
                    // The next grouped item's details follow at once; talking over one stops the rest.
                    self.cancelOverlapCapture()
                    return await self.send(NewsFrame(type: "news.details", id: self.detailsQueue.removeFirst()))
                }
                if let capture = self.overlapCaptureID, capture == self.captureID {
                    // The listening already running becomes the next turn, without a restart.
                    self.overlapCaptureID = nil
                    self.state = .recording
                    self.scheduleCaptureLimit(capture: capture)
                    self.playNewsIfQuiet()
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

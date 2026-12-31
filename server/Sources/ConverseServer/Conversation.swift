import Foundation
import Vapor
import NIOCore

enum ConversationError: Error {
    case invalidMessage, invalidAudio, audioLimit, synthesisFailed, noSynthesizer
}

struct ConversationConfig: Sendable {
    let bindHost: String
    let turnTimeout: TimeAmount

    init(environment: [String: String], turnTimeout: TimeAmount? = nil) throws {
        let host = environment["CONVERSE_BIND_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        bindHost = host.flatMap { $0.isEmpty ? nil : $0 } ?? "127.0.0.1"
        if let turnTimeout {
            self.turnTimeout = turnTimeout
        } else if let value = environment["CONVERSE_TURN_TIMEOUT_SECONDS"] {
            guard let seconds = Int64(value), (10...3600).contains(seconds) else {
                throw Abort(.internalServerError, reason: "CONVERSE_TURN_TIMEOUT_SECONDS must be an integer from 10 to 3600")
            }
            self.turnTimeout = .seconds(seconds)
        } else {
            self.turnTimeout = .seconds(120)
        }
    }
}

enum ConversationProtocol {
    static let maxFrameBytes = 32_768
    static let maxTextBytes = 16_384
    static let maxChunkBytes = 16_384
    static let maxAudioBytes = 8 * 1_024 * 1_024

    /// Validates a `user.text` frame and returns its trimmed text.
    static func userText(from frame: String) throws -> String {
        guard frame.utf8.count <= maxFrameBytes,
              let object = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any],
              Set(object.keys) == ["type", "text"],
              object["type"] as? String == "user.text",
              let text = object["text"] as? String else {
            throw ConversationError.invalidMessage
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxTextBytes else {
            throw ConversationError.invalidMessage
        }
        return trimmed
    }

    static func json(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard data.count <= maxFrameBytes else { throw ConversationError.invalidMessage }
        return String(decoding: data, as: UTF8.self)
    }

    static func validateAudio(_ data: Data) throws {
        guard data.count <= maxAudioBytes else { throw ConversationError.audioLimit }
        guard !data.isEmpty, data.count.isMultiple(of: 2) else { throw ConversationError.invalidAudio }
    }
}

/// Turns arbitrarily sized PCM pieces into whole-sample frames of at most `maxChunkBytes`, and
/// enforces the per-turn cap as audio arrives rather than after synthesis ends. An HTTP body
/// part can split a 16-bit sample, so a single odd byte is carried to the next piece.
/// One framer covers a whole reply, so the cap applies to all of its sentences together.
struct AudioFramer {
    private var carry = Data()
    private(set) var totalBytes = 0
    private var sentenceStart = 0

    mutating func push(_ piece: Data) throws -> [Data] {
        // Count the pending half-sample too, and reject before copying source storage.
        guard piece.count <= ConversationProtocol.maxAudioBytes - totalBytes - carry.count else {
            throw ConversationError.audioLimit
        }
        var data = carry + piece
        carry = Data()
        if !data.count.isMultiple(of: 2) {
            carry = Data([data[data.endIndex - 1]])
            data = Data(data.dropLast())
        }
        guard data.count <= ConversationProtocol.maxAudioBytes - totalBytes else { throw ConversationError.audioLimit }
        totalBytes += data.count
        var chunks: [Data] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + ConversationProtocol.maxChunkBytes, data.endIndex)
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }

    /// One sentence's stream ended: it must have produced audio and no half sample.
    mutating func endSentence() throws {
        guard carry.isEmpty, totalBytes > sentenceStart else { throw ConversationError.invalidAudio }
        sentenceStart = totalBytes
    }

    /// The stream ended: it must have produced audio and no half sample.
    func finish() throws {
        guard carry.isEmpty, totalBytes > 0 else { throw ConversationError.invalidAudio }
    }
}

// All connection state and writes run on the socket's event loop. Synthesis runs
// on the main actor because AVSpeechSynthesizer requires a running main run loop.
final class Conversation: @unchecked Sendable {
    typealias Synthesize = @MainActor (String) async throws -> Data
    /// PCM pieces of any size, in order. The sender pulls the next piece only after the
    /// previous frame is written, and cancels the task that pulls when the turn ends.
    typealias SynthesizeStream = @MainActor (String) async throws -> AsyncThrowingStream<Data, Error>
    private enum State { case idle, active, closed }
    private var state = State.idle
    private let socket: WebSocket
    /// Optional write boundary for deterministic slow/failing transport tests.
    private let sendFrame: ((String) -> EventLoopFuture<Void>)?
    typealias ConsumePCM = @MainActor (String, @escaping PCMConsumer) async throws -> Void
    private let synthesize: ConsumePCM
    private let agent: any Agent
    private let logger: Logger
    private let timeout: TimeAmount
    /// The phone's lowercased UUID; its history lives in `history`, not in this object.
    private let phone: String
    private let history: HistoryStore

    private let openedAt = Date()
    private var turnsCompleted = 0
    private var failureType: String?
    private var closeLogged = false

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Reads the agent's reply and speaks it; cancelled when the turn closes.
    private var turn: Task<Void, Never>?
    private var deadline: Scheduled<Void>?

    init(
        socket: WebSocket, timeout: TimeAmount, agent: any Agent,
        phone: String, history: HistoryStore,
        logger: Logger = Logger(label: "converse.conversation"),
        synthesize: @escaping SynthesizeStream,
        consume: ConsumePCM? = nil,
        sendFrame: ((String) -> EventLoopFuture<Void>)? = nil
    ) {
        self.socket = socket
        self.sendFrame = sendFrame
        self.logger = logger
        self.timeout = timeout
        self.agent = agent
        self.phone = phone
        self.history = history
        self.synthesize = consume ?? { text, consumer in
            for try await piece in try await synthesize(text) {
                try Task.checkCancellation()
                try await consumer(piece)
            }
        }
        socket.onText { [weak self] _, text in self?.receive(text) }
        socket.onBinary { [weak self] _, _ in self?.close() }
        // Retain the conversation until the channel closes, not through the
        // socket's permanent message callbacks.
        socket.onClose.whenComplete { _ in
            self.disconnected()
            self.history.release(phone: self.phone, owner: self)
            self.logClosed()
        }
        logger.info("Connection opened", metadata: ["at": "\(Self.timestamp(openedAt))"])
        // The newest connection for a phone takes over; the older one closes normally and its
        // unfinished turn stores nothing, because only the owner may append.
        if let previous = history.claim(phone: phone, owner: self) as? Conversation {
            previous.socket.eventLoop.execute { previous.replaced() }
        }
    }

    private func replaced() {
        guard state != .closed else { return }
        logger.info("Connection replaced by a newer connection from the same phone")
        disconnected()
        socket.close(code: .normalClosure, promise: nil)
    }

    /// Logs the close once, however it happened. Metadata carries no message text or audio.
    private func logClosed() {
        guard !closeLogged else { return }
        closeLogged = true
        let now = Date()
        var metadata: Logger.Metadata = [
            "at": "\(Self.timestamp(now))",
            "code": "\(socket.closeCode.map { "\($0)" } ?? "none")",
            "durationSeconds": "\(String(format: "%.1f", now.timeIntervalSince(openedAt)))",
            "turns": "\(turnsCompleted)",
        ]
        if let failureType { metadata["error"] = "\(failureType)" }
        logger.info("Connection closed", metadata: metadata)
    }

    func receive(_ frame: String) {
        socket.eventLoop.preconditionInEventLoop()
        guard state == .idle else { close(); return }
        do {
            let userText = try ConversationProtocol.userText(from: frame)
            state = .active
            // The deadline covers the whole turn: the agent's reply, its speech and agent.done.
            deadline = socket.eventLoop.scheduleTask(in: timeout) { self.close() }
            let userBytes = userText.utf8.count
            let speaker = Speaker(self)
            // File access runs off the event loop. The file is re-read every turn. One task
            // reads the reply and speaks it, so cancelling it closes the upstream request too.
            turn = Task { [agent, history, phone, logger] in
                do {
                    let stored = try history.load(phone: phone)
                    let storedBytes = HistoryStore.bytes(stored)
                    guard storedBytes + userBytes <= history.maxBytes else {
                        self.socket.eventLoop.execute { self.historyFull(bytes: storedBytes, messages: stored.count) }
                        return
                    }
                    logger.info("Turn started", metadata: [
                        "userBytes": "\(userBytes)",
                        "historyMessages": "\(stored.count)", "historyBytes": "\(storedBytes)",
                    ])
                    var reply = ""
                    var splitter = SentenceSplitter()
                    // Speech hears a cleaned copy of each sentence; history stores `reply` as written.
                    var speech = SpeechText()
                    // Each sentence is spoken as soon as it is complete, before more of the reply is read.
                    try await agent.reply(to: stored + [ChatMessage(role: .user, content: userText)]) { piece in
                        reply += piece
                        for sentence in splitter.push(piece) {
                            if let text = speech.clean(sentence) { try await speaker.speak(text) }
                        }
                    }
                    for sentence in splitter.finish() {
                        if let text = speech.clean(sentence) { try await speaker.speak(text) }
                    }
                    let rawHadText = !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    for text in speech.finish(rawHadText: rawHadText) { try await speaker.speak(text) }
                    try Task.checkCancellation()
                    let (sentences, chunks) = try await speaker.finish()
                    reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                    let check = try history.fits(phone: phone, adding: userBytes + reply.utf8.count)
                    logger.info("Agent replied", metadata: [
                        "replyBytes": "\(reply.utf8.count)", "sentences": "\(sentences)",
                        "historyMessages": "\(check.count)", "historyBytes": "\(check.bytes)",
                    ])
                    let done = try ConversationProtocol.json(["type": "agent.done", "sentences": sentences, "chunks": chunks])
                    guard check.fits else {
                        // Spoken but not stored: the phone hears the reply, then why the conversation ends.
                        try await self.write(done)
                        self.socket.eventLoop.execute { self.historyFull(bytes: check.bytes, messages: check.count) }
                        return
                    }
                    // Only the phone's current connection stores; one replaced meanwhile closes.
                    guard try history.append(phone: phone, user: userText, reply: reply, owner: self) else {
                        throw CancellationError()
                    }
                    try await self.write(done, completesTurn: true)
                } catch {
                    await self.turnFailed(error, audioSent: speaker.audioSent)
                }
            }
        } catch { close() }
    }

    /// Speaks a reply one sentence at a time: a sentence's text and audio are all written before
    /// the next sentence is synthesized. One framer covers the whole reply.
    @MainActor private final class Speaker {
        private let conversation: Conversation
        private var index = 0
        private var sequence = 0
        private var framer = AudioFramer()
        nonisolated init(_ conversation: Conversation) { self.conversation = conversation }

        var audioSent: Bool { sequence > 0 }

        func speak(_ sentence: String) async throws {
            let index = self.index
            try await conversation.write(ConversationProtocol.json(["type": "agent.sentence", "index": index, "text": sentence]))
            // A single async consumer awaits every socket write before the producer
            // reads again. No per-chunk tasks or unbounded hand-off queue.
            try await conversation.synthesize(sentence) { piece in
                try Task.checkCancellation()
                for chunk in try self.framer.push(piece) {
                    let frame = try ConversationProtocol.json([
                        "type": "agent.audio", "sequence": self.sequence, "sentence": index,
                        "data": chunk.base64EncodedString(),
                    ])
                    try await self.conversation.write(frame)
                    self.sequence += 1
                }
            }
            try Task.checkCancellation()
            try framer.endSentence()
            self.index += 1
        }

        /// The reply ended: returns its sentence and audio frame counts.
        func finish() throws -> (sentences: Int, chunks: Int) {
            guard index > 0 else { throw AgentError.badResponse("empty reply") }
            try framer.finish()
            return (index, sequence)
        }
    }

    private func turnFailed(_ error: Error, audioSent: Bool) async {
        let cancelled = error is CancellationError || Task.isCancelled
        let writeFailed = error is WriteFailed
        if !cancelled && !writeFailed {
            // Reasons carry status codes, types and sizes only, never text or audio.
            switch error {
            case is HistoryError:
                logger.error("Conversation history unavailable", metadata: ["reason": "\(error)"])
            case is SpeechError, is ConversationError:
                let reason = (error as? SpeechError)?.description ?? "\(type(of: error))"
                logger.error("Speech synthesis failed", metadata: ["reason": "\(reason)"])
            default:
                logger.error("Agent request failed", metadata: ["reason": "\(error)"])
            }
            // The phone already has some of this reply's audio: say it was cut short.
            if audioSent { try? await write(ConversationProtocol.json(["type": "agent.failed"])) }
        }
        socket.eventLoop.execute {
            // Already closed by a disconnect, timeout or overlapping turn: nothing to add.
            guard self.state == .active else { return }
            if cancelled || writeFailed { self.close() } else { self.fail(error) }
        }
    }

    /// Storing this turn would pass the cap, so nothing is stored. Either the agent was not
    /// asked, or its reply was spoken and `agent.done` sent. The phone hears why, then the
    /// connection closes.
    private func historyFull(bytes: Int, messages: Int) {
        guard state == .active else { return }
        turn = nil
        logger.error("Conversation history is full", metadata: [
            "cap": "\(history.maxBytes)", "historyBytes": "\(bytes)", "historyMessages": "\(messages)",
        ])
        failureType = "historyFull"
        disconnected()
        let frame = (try? ConversationProtocol.json(["type": "history.full"])) ?? #"{"type":"history.full"}"#
        send(frame).whenComplete { _ in self.socket.close(code: .normalClosure, promise: nil) }
    }

    // Tell the client the server failed (close code 1011), not that it broke a rule.
    private func fail(_ error: Error) {
        failureType = "\(type(of: error))"
        disconnected()
        socket.close(code: .unexpectedServerError, promise: nil)
    }

    private struct WriteFailed: Error {}

    /// Writes one frame from the turn task and returns when the socket has accepted it.
    private func write(_ frame: String, completesTurn: Bool = false) async throws {
        let loop = socket.eventLoop
        do {
            try await CancellableWrite.run(on: loop) {
                guard self.state == .active else { return loop.makeFailedFuture(CancellationError()) }
                return self.send(frame).map {
                    if completesTurn, self.state == .active { self.finishTurn() }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WriteFailed()
        }
    }

    private func finishTurn() {
        deadline?.cancel()
        deadline = nil
        turn = nil
        turnsCompleted += 1
        state = .idle
    }

    private func send(_ frame: String) -> EventLoopFuture<Void> {
        if let sendFrame { return sendFrame(frame) }
        let promise = socket.eventLoop.makePromise(of: Void.self)
        socket.send(frame, promise: promise)
        return promise.futureResult
    }

    func disconnected() {
        socket.eventLoop.preconditionInEventLoop()
        state = .closed
        deadline?.cancel()
        deadline = nil
        turn?.cancel()
        turn = nil
    }

    func close() {
        disconnected()
        socket.close(code: .policyViolation, promise: nil)
    }
}

func configure(
    _ app: Application,
    turnTimeout: TimeAmount? = nil,
    synthesize: Conversation.Synthesize? = nil,
    stream: Conversation.SynthesizeStream? = nil,
    agent: (any Agent)? = nil,
    history: HistoryStore? = nil
) throws {
    // Validate configuration at startup, before the HTTP client is created.
    let environment = ProcessInfo.processInfo.environment
    let config = try ConversationConfig(environment: environment, turnTimeout: turnTimeout)
    let kokoro = try KokoroConfig(environment: environment)
    let historyStore = try history ?? HistoryStore(config: HistoryConfig(environment: environment))
    // AsyncHTTPClient has no default read timeout, but its connection timeout defaults to 10s.
    if agent == nil {
        app.http.client.configuration.timeout.connect = config.turnTimeout
    }
    let client = app.client
    let http = app.http.client.shared
    let agent = try agent ?? OpenAIChatAgent(
        http: http, config: AgentConfig(environment: environment), requestTimeout: config.turnTimeout
    )
    let streamAudio: Conversation.SynthesizeStream = stream
        ?? synthesize.map(SpeechAudio.stream(wrapping:))
        ?? { try await makeSpeechSynthesizer(kokoro: kokoro, client: client, http: http).stream($0) }
    app.http.server.configuration.hostname = config.bindHost
    if let value = Environment.get("PORT") {
        guard let port = Int(value), (1...65535).contains(port) else {
            throw Abort(.internalServerError, reason: "PORT must be an integer from 1 to 65535")
        }
        app.http.server.configuration.port = port
    } else {
        app.http.server.configuration.port = 8080
    }
    let consumeAudio: Conversation.ConsumePCM?
    if stream == nil && synthesize == nil {
        consumeAudio = { text, consumer in
            let synthesizer = makeSpeechSynthesizer(kokoro: kokoro, client: client, http: http)
            try await synthesizer.consume(text, consumer: consumer)
        }
    } else {
        consumeAudio = nil
    }
    app.get("conversation") { req -> Response in
        // Refused before the upgrade: every connection names its phone.
        guard let value = req.query[String.self, at: "phone"], let phone = HistoryStore.phoneKey(value) else {
            throw Abort(.badRequest, reason: "query item phone must be a UUID")
        }
        let response = Response(status: .switchingProtocols)
        response.upgrader = ConversationUpgrader { socket in
            _ = Conversation(
                socket: socket, timeout: config.turnTimeout, agent: agent,
                phone: phone, history: historyStore, logger: app.logger,
                synthesize: streamAudio,
                consume: consumeAudio
            )
        }
        return response
    }
}

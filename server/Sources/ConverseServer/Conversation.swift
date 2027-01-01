import Foundation
import Vapor
import NIOCore

enum ConversationError: Error {
    case invalidMessage, invalidAudio, audioLimit, synthesisFailed, noSynthesizer
}

struct ConversationConfig: Sendable {
    let bindHost: String
    /// The longest silent wait in a turn; a status or reply text from upstream restarts it.
    let turnTimeout: TimeAmount
    /// The longest a turn may run, and the upstream request's own timeout.
    let turnMax: TimeAmount

    /// Overrides skip the check that the maximum is not below the silent wait.
    init(environment: [String: String], turnTimeout: TimeAmount? = nil, turnMax: TimeAmount? = nil) throws {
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
        if let turnMax {
            self.turnMax = turnMax
        } else if let value = environment["CONVERSE_TURN_MAX_SECONDS"] {
            guard let seconds = Int64(value), (10...3600).contains(seconds) else {
                throw Abort(.internalServerError, reason: "CONVERSE_TURN_MAX_SECONDS must be an integer from 10 to 3600")
            }
            guard TimeAmount.seconds(seconds) >= self.turnTimeout else {
                throw Abort(.internalServerError,
                            reason: "CONVERSE_TURN_MAX_SECONDS must not be below CONVERSE_TURN_TIMEOUT_SECONDS")
            }
            self.turnMax = .seconds(seconds)
        } else {
            self.turnMax = max(.seconds(600), self.turnTimeout)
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

    /// Validates a `user.heard` frame and returns how many sentences the phone played.
    static func heard(from frame: String) throws -> Int {
        struct Heard: Decodable { let type: String; let sentences: Int }
        let data = Data(frame.utf8)
        // JSONDecoder rejects booleans and fractions where an Int is expected.
        guard frame.utf8.count <= maxFrameBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["type", "sentences"],
              let heard = try? JSONDecoder().decode(Heard.self, from: data),
              heard.type == "user.heard", heard.sentences >= 0 else {
            throw ConversationError.invalidMessage
        }
        return heard.sentences
    }

    enum NewsFrame: Equatable { case ready, heard(String), details(String) }

    /// Validates `news.ready {}`, `news.heard {id}` or `news.details {id}`, exact keys only; nil otherwise.
    static func news(from frame: String) -> NewsFrame? {
        guard frame.utf8.count <= maxFrameBytes,
              let object = (try? JSONSerialization.jsonObject(with: Data(frame.utf8))) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        if type == "news.ready" { return object.count == 1 ? .ready : nil }
        guard Set(object.keys) == ["type", "id"], let id = object["id"] as? String, AgentChoices.validChoiceID(id) else {
            return nil
        }
        switch type {
        case "news.heard": return .heard(id)
        case "news.details": return .details(id)
        default: return nil
        }
    }

    /// What history keeps of a reply: the agent's text when every sentence of a complete reply
    /// was heard, otherwise the heard sentences as spoken, marked as cut off.
    static func storedReply(reply: String, spoken: [String], heard: Int, complete: Bool) -> String {
        if complete && heard == spoken.count { return reply }
        if heard == 0 { return "[cut off]" }
        return spoken.prefix(heard).joined(separator: " ") + " [cut off]"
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
    /// `awaitingHeard`: the reply was sent (or cut short by `agent.failed`) and the turn waits
    /// for `user.heard`. `storing`: history is being written from that report.
    private enum State { case idle, active, awaitingHeard, storing, closed }
    private var state = State.idle
    /// A reply waiting for the phone to say how much of it was heard.
    private struct PendingStore {
        /// Nil for news details, which store only the assistant message.
        let user: String?
        let reply: String
        let spoken: [String]
        let complete: Bool
        var failure: Error?
    }
    private var pending: PendingStore?
    /// `user.heard` arrived while the reply was still being generated.
    private var heardWhileActive: Int?
    /// `agent.failed` was sent, so a report that arrives now answers it and cancels nothing.
    private var failureSent = false
    /// Frames that arrived while history was being stored (such as several `news.heard` in a row),
    /// handled one at a time after it. At most `NewsBook.maxPending + 1`; one more closes.
    private var queuedFrames: [String] = []
    private let socket: WebSocket
    /// Optional write boundary for deterministic slow/failing transport tests.
    private let sendFrame: ((String) -> EventLoopFuture<Void>)?
    typealias ConsumePCM = @MainActor (String, @escaping PCMConsumer) async throws -> Void
    private let synthesize: ConsumePCM
    private let agent: any Agent
    private let logger: Logger
    private let timeout: TimeAmount
    private let maxTurn: TimeAmount
    /// Whether the agent endpoint speaks the Converse extension; asked once per connection.
    private var discovery: Task<Bool, Never>?
    /// The phone's lowercased UUID; its history lives in `history`, not in this object.
    private let phone: String
    private let history: HistoryStore
    /// The start-screen choice; sent on every chat request of this connection.
    private let choice: String?
    /// News relayed on this connection; dropped when it closes.
    private var newsBook = NewsBook()
    /// Reads the agent's news stream after `news.ready`; cancelled when the connection closes.
    private var newsTask: Task<Void, Never>?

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
    private lazy var deadline = TurnDeadline(
        eventLoop: socket.eventLoop, silent: timeout, max: maxTurn, onExpire: { [weak self] in self?.close() })

    init(
        socket: WebSocket, timeout: TimeAmount, max: TimeAmount? = nil, agent: any Agent,
        phone: String, history: HistoryStore, choice: String? = nil,
        logger: Logger = Logger(label: "converse.conversation"),
        synthesize: @escaping SynthesizeStream,
        consume: ConsumePCM? = nil,
        sendFrame: ((String) -> EventLoopFuture<Void>)? = nil
    ) {
        self.socket = socket
        self.sendFrame = sendFrame
        self.logger = logger
        self.timeout = timeout
        self.maxTurn = max ?? Swift.max(.seconds(600), timeout)
        self.agent = agent
        self.phone = phone
        self.history = history
        self.choice = choice
        self.synthesize = consume ?? { text, consumer in
            for try await piece in try await synthesize(text) {
                try Task.checkCancellation()
                try await consumer(piece)
            }
        }
        // Bounded by the agent's own 5 s limit; a turn waits for the answer before asking the agent.
        discovery = Task { [agent] in await agent.discover() }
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
        if let heard = try? ConversationProtocol.heard(from: frame) { return heardReceived(heard) }
        let news = ConversationProtocol.news(from: frame)
        if news == .ready { return newsReady() }
        // The next turn may follow the heard report before its history is written.
        if state == .storing {
            guard queuedFrames.count <= NewsBook.maxPending else { return close() }
            queuedFrames.append(frame)
            return
        }
        guard state == .idle else { close(); return }
        switch news {
        case .heard(let id): return newsHeard(id)
        case .details(let id): return newsDetails(id)
        default: break
        }
        do {
            let userText = try ConversationProtocol.userText(from: frame)
            let userBytes = userText.utf8.count
            let speaker = startTurn()
            // File access runs off the event loop. The file is re-read every turn. One task
            // reads the reply and speaks it, so cancelling it closes the upstream request too.
            turn = Task { [agent, history, phone, logger, discovery, choice] in
                await self.speak(user: userText, speaker: speaker) { onText in
                    let stored = try history.load(phone: phone)
                    let storedBytes = HistoryStore.bytes(stored)
                    guard storedBytes + userBytes <= history.maxBytes else {
                        self.socket.eventLoop.execute { self.historyFull(bytes: storedBytes, messages: stored.count) }
                        return false
                    }
                    logger.info("Turn started", metadata: [
                        "userBytes": "\(userBytes)",
                        "historyMessages": "\(stored.count)", "historyBytes": "\(storedBytes)",
                    ])
                    let statuses = await discovery?.value ?? false
                    try await agent.reply(
                        to: stored + [ChatMessage(role: .user, content: userText)], statuses: statuses,
                        // Only an endpoint that answered discovery sees the field.
                        choice: statuses ? choice : nil,
                        onText: onText,
                        onStatus: { text in
                            // Written in order with the reply's frames; never logged.
                            try await self.write(ConversationProtocol.json(["type": "agent.status", "text": text]),
                                                 before: { self.upstreamActivity() })
                        })
                    return true
                }
            }
        } catch { close() }
    }

    /// Starts a turn: the deadline covers the whole turn, the reply, its speech and agent.done.
    /// A status or reply text from upstream restarts its silent wait, up to the maximum.
    private func startTurn() -> Speaker {
        state = .active
        heardWhileActive = nil
        failureSent = false
        deadline.start()
        return Speaker(self)
    }

    /// Speaks the text `produce` passes to its callback, a sentence as soon as it is complete,
    /// then sends agent.done and waits for the heard report. `produce` returns false when it
    /// has ended the turn itself. `user` is nil when only the reply is stored (news details).
    private func speak(
        user: String?, speaker: Speaker,
        produce: (_ onText: (String) async throws -> Void) async throws -> Bool
    ) async {
        var reply = ""
        do {
            var splitter = SentenceSplitter()
            // Speech hears a cleaned copy of each sentence; history stores `reply` as written.
            var speech = SpeechText()
            guard try await produce({ piece in
                self.socket.eventLoop.execute { self.upstreamActivity() }
                reply += piece
                for sentence in splitter.push(piece) {
                    if let text = speech.clean(sentence) { try await speaker.speak(text) }
                }
            }) else { return }
            for sentence in splitter.finish() {
                if let text = speech.clean(sentence) { try await speaker.speak(text) }
            }
            let rawHadText = !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            for text in speech.finish(rawHadText: rawHadText) { try await speaker.speak(text) }
            try Task.checkCancellation()
            let (sentences, chunks, spoken) = try await speaker.finish()
            reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            let check = try history.fits(phone: phone, adding: (user?.utf8.count ?? 0) + reply.utf8.count)
            logger.info("Agent replied", metadata: [
                "replyBytes": "\(reply.utf8.count)", "sentences": "\(sentences)",
                "historyMessages": "\(check.count)", "historyBytes": "\(check.bytes)",
            ])
            let done = try ConversationProtocol.json(["type": "agent.done", "sentences": sentences, "chunks": chunks])
            guard check.fits else {
                // Spoken but not stored: the phone hears the reply, then why the conversation ends.
                try await write(done)
                socket.eventLoop.execute { self.historyFull(bytes: check.bytes, messages: check.count) }
                return
            }
            // History is written when the phone reports how much it heard.
            let finished = PendingStore(user: user, reply: reply, spoken: spoken, complete: true)
            // The deadline stays active until the phone's socket has accepted agent.done.
            try await write(done, before: { self.awaitHeard(finished) }, sent: {
                self.turnsCompleted += 1
                if self.state == .awaitingHeard { self.stopDeadline() }
            })
        } catch {
            let cut = PendingStore(user: user, reply: reply, spoken: await speaker.spoken, complete: false)
            await turnFailed(error, audioSent: speaker.audioSent, cut: cut)
        }
    }

    // MARK: News

    /// Opts this connection in: reads the agent's news stream while it is open. A repeat is ignored.
    private func newsReady() {
        guard newsTask == nil, state != .closed else { return }
        newsTask = Task { [agent, discovery] in
            guard await discovery?.value == true else { return }
            await agent.news { item in
                try? await self.socket.eventLoop.submit { self.relay(item) }.get()
            }
        }
    }

    private func relay(_ item: NewsItem) {
        guard state != .closed, newsBook.add(item), let frame = try? ConversationProtocol.json([
            "type": "news.item", "id": item.id, "headline": item.headline, "source": "agent", "urgent": item.urgent,
        ]) else { return }
        logger.info("News relayed", metadata: ["headlineBytes": "\(item.headline.utf8.count)"])
        send(frame).whenFailure { _ in self.close() }
    }

    /// Stores the headline as one assistant message, then acknowledges it upstream; with history
    /// full it stores nothing, still acknowledges, and the phone hears `history.full`.
    private func newsHeard(_ id: String) {
        guard let item = newsBook.heard(id) else { return close() }
        state = .storing
        logger.info("News heard", metadata: ["headlineBytes": "\(item.headline.utf8.count)"])
        Task { [history, phone, agent] in
            let result = Result {
                try history.append(phone: phone, messages: [ChatMessage(role: .assistant, content: item.headline)], owner: self)
            }
            self.socket.eventLoop.execute {
                guard self.state == .storing else { return }
                switch result {
                case .success(true): self.resumeIdle()
                case .success(false): self.disconnected()
                case .failure(HistoryError.full(let bytes, let messages)): self.historyFull(bytes: bytes, messages: messages)
                case .failure(let error): self.fail(error)
                }
            }
            switch result {
            case .success(true), .failure(HistoryError.full): await agent.acknowledge(news: item.id)
            default: break
            }
        }
    }

    /// Speaks the item's headline, then its result, as a reply without the agent. The newline keeps
    /// the headline its own sentence.
    private func newsDetails(_ id: String) {
        guard let item = newsBook.item(id) else { return close() }
        let speaker = startTurn()
        logger.info("News details", metadata: ["resultBytes": "\(item.result.utf8.count)"])
        turn = Task {
            await self.speak(user: nil, speaker: speaker) { onText in
                try await onText(item.result.isEmpty ? item.headline : item.headline + "\n" + item.result)
                return true
            }
        }
    }

    /// Speaks a reply one sentence at a time: a sentence's text and audio are all written before
    /// the next sentence is synthesized. One framer covers the whole reply.
    @MainActor private final class Speaker {
        private let conversation: Conversation
        private var index = 0
        private var sequence = 0
        private var framer = AudioFramer()
        /// Each sentence's text as spoken, in order, once its `agent.sentence` is written.
        private(set) var spoken: [String] = []
        nonisolated init(_ conversation: Conversation) { self.conversation = conversation }

        var audioSent: Bool { sequence > 0 }

        func speak(_ sentence: String) async throws {
            let index = self.index
            try await conversation.write(ConversationProtocol.json(["type": "agent.sentence", "index": index, "text": sentence]))
            spoken.append(sentence)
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

        /// The reply ended: returns its sentence and audio frame counts and the spoken sentences.
        func finish() throws -> (sentences: Int, chunks: Int, spoken: [String]) {
            guard index > 0 else { throw AgentError.badResponse("empty reply") }
            try framer.finish()
            return (index, sequence, spoken)
        }
    }

    private func turnFailed(_ error: Error, audioSent: Bool, cut: PendingStore) async {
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
        }
        // The phone already has some of this reply's audio: say it was cut short, then wait
        // for its heard report before storing and closing.
        if !cancelled && !writeFailed && audioSent {
            try? await write(ConversationProtocol.json(["type": "agent.failed"]), before: { self.failureSent = true })
        }
        socket.eventLoop.execute {
            // Already closed by a disconnect, timeout or overlapping turn: nothing to add.
            // A failed agent.done write leaves the turn waiting for a report that cannot come.
            if self.state == .awaitingHeard && writeFailed { return self.close() }
            guard self.state == .active else { return }
            if self.failureSent {
                var cut = cut
                cut.failure = error
                if let heard = self.heardWhileActive {
                    self.store(cut, heard: heard, cancelled: false)
                } else {
                    self.stopDeadline()
                    self.awaitHeard(cut)
                }
            } else if let heard = self.heardWhileActive {
                self.store(cut, heard: heard, cancelled: true)
            } else if cancelled || writeFailed { self.close() } else { self.fail(error) }
        }
    }

    /// A status or reply text arrived from upstream while the turn runs.
    private func upstreamActivity() {
        if state == .active { deadline.activity() }
    }

    private func stopDeadline() {
        deadline.stop()
    }

    private func awaitHeard(_ store: PendingStore) {
        pending = store
        state = .awaitingHeard
    }

    private func heardReceived(_ heard: Int) {
        switch state {
        case .active where heardWhileActive == nil:
            // Stop generating; the task's end stores what was heard and answers agent.cancelled.
            heardWhileActive = heard
            turn?.cancel()
        case .awaitingHeard:
            guard let pending, heard <= pending.spoken.count else { return close() }
            store(pending, heard: heard, cancelled: false)
        default:
            close()
        }
    }

    /// Stores the turn from the phone's heard report, off the event loop. Only the phone's
    /// current connection stores. A reply cancelled while generating then answers
    /// `agent.cancelled` (storing nothing if the count is too large or history is full);
    /// a reply cut short by `agent.failed` then closes with 1011.
    private func store(_ store: PendingStore, heard: Int, cancelled: Bool) {
        pending = nil
        state = .storing
        stopDeadline()
        let valid = heard <= store.spoken.count
        let reply = ConversationProtocol.storedReply(
            reply: store.reply, spoken: store.spoken, heard: min(heard, store.spoken.count), complete: store.complete)
        logger.info("Reply heard", metadata: [
            "heard": "\(heard)", "sentences": "\(store.spoken.count)", "cutOff": "\(reply != store.reply)",
        ])
        Task { [history, phone] in
            let messages = (store.user.map { [ChatMessage(role: .user, content: $0)] } ?? [])
                + [ChatMessage(role: .assistant, content: reply)]
            let result = Result { valid ? try history.append(phone: phone, messages: messages, owner: self) : true }
            self.socket.eventLoop.execute {
                guard self.state == .storing else { return }
                switch result {
                case .failure(HistoryError.full(let bytes, let messages)) where !cancelled:
                    self.historyFull(bytes: bytes, messages: messages)
                case .failure(let error) where !cancelled || !(error is HistoryError):
                    self.fail(error)
                case .success(false):
                    // Replaced by a newer connection meanwhile, which closes this one.
                    self.disconnected()
                default:
                    if let failure = store.failure { return self.fail(failure) }
                    if cancelled {
                        let frame = (try? ConversationProtocol.json(["type": "agent.cancelled"])) ?? #"{"type":"agent.cancelled"}"#
                        self.send(frame).whenFailure { _ in self.close() }
                    }
                    self.resumeIdle()
                }
            }
        }
    }

    /// History was written: the connection is idle again and handles a frame that arrived meanwhile.
    private func resumeIdle() {
        turn = nil
        state = .idle
        if !queuedFrames.isEmpty { receive(queuedFrames.removeFirst()) }
    }

    /// Storing this turn would pass the cap, so nothing is stored. Either the agent was not
    /// asked, or its reply was spoken and `agent.done` sent. The phone hears why, then the
    /// connection closes.
    private func historyFull(bytes: Int, messages: Int) {
        guard state == .active || state == .storing else { return }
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
    /// `before` runs on the event loop just before the frame is sent, `sent` once it has been.
    private func write(_ frame: String, before: (() -> Void)? = nil, sent: (() -> Void)? = nil) async throws {
        let loop = socket.eventLoop
        do {
            try await CancellableWrite.run(on: loop) {
                guard self.state == .active, self.heardWhileActive == nil else {
                    return loop.makeFailedFuture(CancellationError())
                }
                before?()
                return self.send(frame).map { sent?() }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WriteFailed()
        }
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
        // A lost or replaced connection stores nothing.
        pending = nil
        queuedFrames = []
        deadline.stop()
        turn?.cancel()
        turn = nil
        // Closes the upstream news stream; pending news is dropped.
        newsTask?.cancel()
        newsTask = nil
        newsBook = NewsBook()
    }

    func close() {
        disconnected()
        socket.close(code: .policyViolation, promise: nil)
    }
}

func configure(
    _ app: Application,
    turnTimeout: TimeAmount? = nil,
    turnMax: TimeAmount? = nil,
    synthesize: Conversation.Synthesize? = nil,
    stream: Conversation.SynthesizeStream? = nil,
    agent: (any Agent)? = nil,
    history: HistoryStore? = nil
) throws {
    // Validate configuration at startup, before the HTTP client is created.
    let environment = ProcessInfo.processInfo.environment
    let config = try ConversationConfig(environment: environment, turnTimeout: turnTimeout, turnMax: turnMax)
    let kokoro = try KokoroConfig(environment: environment)
    let historyStore = try history ?? HistoryStore(config: HistoryConfig(environment: environment))
    // AsyncHTTPClient has no default read timeout, but its connection timeout defaults to 10s.
    if agent == nil {
        app.http.client.configuration.timeout.connect = config.turnTimeout
    }
    let client = app.client
    let http = app.http.client.shared
    let agent = try agent ?? OpenAIChatAgent(
        http: http, config: AgentConfig(environment: environment), requestTimeout: config.turnMax,
        logger: app.logger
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
        // An invalid choice is dropped and the connection still starts.
        var choice = req.query[String.self, at: "choice"]
        if let value = choice, !AgentChoices.validChoiceID(value) {
            req.logger.info("Choice dropped", metadata: ["bytes": "\(value.utf8.count)"])
            choice = nil
        }
        let response = Response(status: .switchingProtocols)
        response.upgrader = ConversationUpgrader { [choice] socket in
            _ = Conversation(
                socket: socket, timeout: config.turnTimeout, max: config.turnMax, agent: agent,
                phone: phone, history: historyStore, choice: choice, logger: app.logger,
                synthesize: streamAudio,
                consume: consumeAudio
            )
        }
        return response
    }
    // The agent's start-screen list for the app; an empty list when it offers none.
    app.get("v1", "choices") { _ -> Response in
        let list = await agent.choices() ?? .empty
        var headers = HTTPHeaders()
        headers.contentType = .json
        return Response(status: .ok, headers: headers, body: .init(data: try JSONEncoder().encode(list)))
    }
}

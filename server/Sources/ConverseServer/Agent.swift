import Foundation
import NIOCore
import AsyncHTTPClient
import Vapor

struct ChatMessage: Sendable, Equatable {
    enum Role: String, Sendable { case system, user, assistant }
    var role: Role
    var content: String
}

/// Produces the agent's reply to a conversation. `history` ends with the new user message.
protocol Agent: Sendable {
    func reply(to history: [ChatMessage]) async throws -> String
    /// Passes the reply's text to `onText` piece by piece as it arrives; the pieces joined are the reply.
    func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws
    /// Whether the endpoint speaks the Converse extension (`converse.status` events).
    func discover() async -> Bool
    /// As `reply(to:onText:)`; with `statuses` on, also passes each valid status line to `onStatus`.
    func reply(
        to history: [ChatMessage], statuses: Bool,
        onText: (String) async throws -> Void, onStatus: (String) async throws -> Void
    ) async throws
    /// As `reply(to:statuses:onText:onStatus:)`; a non-nil `choice` goes to the agent as `converse_choice`.
    func reply(
        to history: [ChatMessage], statuses: Bool, choice: String?,
        onText: (String) async throws -> Void, onStatus: (String) async throws -> Void
    ) async throws
    /// The choices the agent offers before a conversation starts; nil when it offers none.
    func choices() async -> AgentChoices?
    /// Reads the adapter's news stream until cancelled, passing each valid agent item to `onItem`.
    func news(onItem: @escaping @Sendable (NewsItem) async -> Void) async
    /// Tells the adapter a news item was handled, so it is not sent again.
    func acknowledge(news id: String) async
}

extension Agent {
    /// An agent that cannot stream passes its whole reply at once.
    func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws {
        try await onText(reply(to: history))
    }

    func discover() async -> Bool { false }

    /// A plain agent sends no statuses.
    func reply(
        to history: [ChatMessage], statuses: Bool,
        onText: (String) async throws -> Void, onStatus: (String) async throws -> Void
    ) async throws {
        try await reply(to: history, onText: onText)
    }

    /// An agent without choices ignores the choice.
    func reply(
        to history: [ChatMessage], statuses: Bool, choice: String?,
        onText: (String) async throws -> Void, onStatus: (String) async throws -> Void
    ) async throws {
        try await reply(to: history, statuses: statuses, onText: onText, onStatus: onStatus)
    }

    func choices() async -> AgentChoices? { nil }

    /// A plain agent has no news.
    func news(onItem: @escaping @Sendable (NewsItem) async -> Void) async {}
    func acknowledge(news id: String) async {}
}

/// `GET <base>/converse/choices` as protocol/README.md describes it.
struct AgentChoices: Codable, Equatable, Sendable {
    struct Choice: Codable, Equatable, Sendable { var id: String; var label: String }
    var choices: [Choice]
    var omitted: Int

    static let empty = AgentChoices(choices: [], omitted: 0)

    /// At most 12 choices, valid ids, labels of 1 to 40 Unicode scalars and not blank, `omitted` 0 or more.
    var valid: Bool {
        choices.count <= 12 && omitted >= 0 && choices.allSatisfy { choice in
            Self.validChoiceID(choice.id) && (1...40).contains(choice.label.unicodeScalars.count)
                && !choice.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 1 to 64 printable ASCII characters without spaces (`^[!-~]{1,64}$`).
    static func validChoiceID(_ id: String) -> Bool {
        (1...64).contains(id.unicodeScalars.count) && id.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
    }
}

/// Errors carry status codes and reasons only, never message text, so they are safe to log.
enum AgentError: Error, CustomStringConvertible {
    case config(String)
    case http(status: UInt)
    case badResponse(String)

    var description: String {
        switch self {
        case .config(let reason): return "agent configuration: \(reason)"
        case .http(let status): return "agent endpoint returned HTTP \(status)"
        case .badResponse(let reason): return "agent endpoint sent an unusable response: \(reason)"
        }
    }
}

struct AgentConfig: Sendable {
    static let systemPrompt = """
        You are a voice assistant. Your reply is spoken aloud. Answer briefly, in plain \
        conversational sentences. Do not use markdown, lists, code blocks, or emoji.
        """

    let baseURL: String
    let model: String
    let apiKey: String?

    /// Reads `CONVERSE_AGENT_BASE_URL` (up to and including `/v1`), `CONVERSE_AGENT_MODEL`
    /// and the optional `CONVERSE_AGENT_API_KEY`.
    init(environment: [String: String]) throws {
        func value(_ name: String) -> String? {
            let trimmed = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        guard let base = value("CONVERSE_AGENT_BASE_URL"), let model = value("CONVERSE_AGENT_MODEL") else {
            throw AgentError.config(
                "set CONVERSE_AGENT_BASE_URL (for example http://localhost:11434/v1) and CONVERSE_AGENT_MODEL; CONVERSE_AGENT_API_KEY is optional"
            )
        }
        guard let url = URL(string: base), ["http", "https"].contains(url.scheme), url.host != nil else {
            throw AgentError.config("CONVERSE_AGENT_BASE_URL must be an http or https URL")
        }
        self.baseURL = base.hasSuffix("/") ? String(base.dropLast()) : base
        self.model = model
        self.apiKey = value("CONVERSE_AGENT_API_KEY")
    }
}

/// OpenAI-compatible `POST {base}/chat/completions` (Ollama, llama.cpp, and others). Asks for a
/// streamed reply (`text/event-stream`) and also accepts a plain JSON completion. Cancelling the
/// task cancels the request.
struct OpenAIChatAgent: Agent {
    static let maxLineBytes = 1 << 20
    static let maxBodyBytes = 4 << 20
    let http: HTTPClient
    let config: AgentConfig
    /// Covers the whole request, body included.
    let requestTimeout: TimeAmount
    var logger = Logger(label: "converse.agent")

    private struct Request: Encodable {
        struct Message: Encodable { var role: String; var content: String }
        var model: String
        var messages: [Message]
        var stream: Bool
        /// Left out of the body when nil.
        var converse_choice: String?
    }

    func reply(to history: [ChatMessage]) async throws -> String {
        var text = ""
        try await reply(to: history) { text += $0 }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `GET {base}/converse`: true only for 200 with `{"version":1}`. Logs a status code or error
    /// type when discovery fails other than with 404, never the body.
    func discover() async -> Bool {
        struct Version: Decodable { let version: Int }
        var request = HTTPClientRequest(url: config.baseURL + "/converse")
        if let key = config.apiKey { request.headers.add(name: "authorization", value: "Bearer \(key)") }
        do {
            let response = try await http.execute(request, timeout: .seconds(5))
            if response.status == .notFound { return false }
            guard response.status == .ok else {
                logger.warning("Converse extension discovery failed", metadata: ["status": "\(response.status.code)"])
                return false
            }
            let body = try await response.body.collect(upTo: 4096)
            guard (try? JSONDecoder().decode(Version.self, from: Data(body.readableBytesView)))?.version == 1 else {
                logger.warning("Converse extension discovery failed", metadata: ["status": "200", "reason": "unsupported version"])
                return false
            }
            return true
        } catch {
            logger.warning("Converse extension discovery failed", metadata: ["error": "\(type(of: error))"])
            return false
        }
    }

    /// `GET {base}/converse/choices` after discovery: nil on 404, a failure or an invalid list.
    /// Logs a status code, error type or byte size only, never the content.
    func choices() async -> AgentChoices? {
        guard await discover() else { return nil }
        var request = HTTPClientRequest(url: config.baseURL + "/converse/choices")
        if let key = config.apiKey { request.headers.add(name: "authorization", value: "Bearer \(key)") }
        do {
            let response = try await http.execute(request, timeout: .seconds(5))
            if response.status == .notFound { return nil }
            guard response.status == .ok else {
                logger.warning("Agent choices failed", metadata: ["status": "\(response.status.code)"])
                return nil
            }
            let body = try await response.body.collect(upTo: 16 << 10)
            guard let list = try? JSONDecoder().decode(AgentChoices.self, from: Data(body.readableBytesView)), list.valid else {
                logger.warning("Agent choices dropped", metadata: ["bytes": "\(body.readableBytes)"])
                return nil
            }
            return list
        } catch {
            logger.warning("Agent choices failed", metadata: ["error": "\(type(of: error))"])
            return nil
        }
    }

    /// `GET {base}/converse/events`, reconnecting with `NewsBackoff` until cancelled. An outside or
    /// malformed item is dropped. Logs status codes, error types and byte sizes only, never content.
    func news(onItem: @escaping @Sendable (NewsItem) async -> Void) async {
        var wait: TimeAmount?
        while !Task.isCancelled {
            var request = HTTPClientRequest(url: config.baseURL + "/converse/events")
            if let key = config.apiKey { request.headers.add(name: "authorization", value: "Bearer \(key)") }
            do {
                // A long-lived stream: no request timeout.
                let response = try await http.execute(request, deadline: .distantFuture)
                if response.status == .ok {
                    wait = nil
                    try await readNews(response.body, onItem: onItem)
                    logger.info("Agent news stream ended")
                } else {
                    logger.warning("Agent news stream failed", metadata: ["status": "\(response.status.code)"])
                }
            } catch {
                if Task.isCancelled { return }
                logger.warning("Agent news stream failed", metadata: ["error": "\(type(of: error))"])
            }
            let delay = NewsBackoff.next(wait)
            wait = delay
            try? await Task.sleep(nanoseconds: UInt64(delay.nanoseconds))
        }
    }

    private func readNews(_ body: HTTPClientResponse.Body, onItem: @Sendable (NewsItem) async -> Void) async throws {
        var field = ""
        func handle(_ raw: ArraySlice<UInt8>) async {
            var line = raw
            if line.last == 13 { line.removeLast() }
            if line.isEmpty { field = ""; return }
            if line.starts(with: "event:".utf8) {
                field = String(decoding: line.dropFirst(6), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                return
            }
            // Comments (keepalives), other fields and other events are ignored.
            guard field == "converse.news", line.starts(with: "data:".utf8) else { return }
            var data = line.dropFirst(5)
            if data.first == 32 { data.removeFirst() }
            if case .item(let item) = NewsItem.parse(data) {
                await onItem(item)
            } else {
                logger.info("Agent news dropped", metadata: ["bytes": "\(data.count)"])
            }
        }
        var pending: [UInt8] = []
        for try await part in body {
            pending += part.readableBytesView
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                await handle(line)
            }
            guard pending.count <= Self.maxLineBytes else { throw AgentError.badResponse("line too long") }
        }
        await handle(pending[...])
    }

    /// `POST {base}/converse/events/{id}/ack` with an empty body; anything but 204 is logged, not retried.
    func acknowledge(news id: String) async {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let path = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
        var request = HTTPClientRequest(url: config.baseURL + "/converse/events/\(path)/ack")
        request.method = .POST
        if let key = config.apiKey { request.headers.add(name: "authorization", value: "Bearer \(key)") }
        do {
            let response = try await http.execute(request, timeout: .seconds(5))
            if response.status != .noContent {
                logger.warning("Agent news acknowledgement failed", metadata: ["status": "\(response.status.code)"])
            }
        } catch {
            logger.warning("Agent news acknowledgement failed", metadata: ["error": "\(type(of: error))"])
        }
    }

    func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws {
        try await reply(to: history, statuses: false, onText: onText, onStatus: { _ in })
    }

    func reply(
        to history: [ChatMessage], statuses: Bool,
        onText: (String) async throws -> Void, onStatus: (String) async throws -> Void
    ) async throws {
        try await reply(to: history, statuses: statuses, choice: nil, onText: onText, onStatus: onStatus)
    }

    func reply(
        to history: [ChatMessage], statuses: Bool, choice: String?,
        onText: (String) async throws -> Void, onStatus: (String) async throws -> Void
    ) async throws {
        let messages = [ChatMessage(role: .system, content: AgentConfig.systemPrompt)] + history
        var request = HTTPClientRequest(url: config.baseURL + "/chat/completions")
        request.method = .POST
        request.headers.add(name: "content-type", value: "application/json")
        if let key = config.apiKey { request.headers.add(name: "authorization", value: "Bearer \(key)") }
        request.body = .bytes(try JSONEncoder().encode(Request(
            model: config.model,
            messages: messages.map { .init(role: $0.role.rawValue, content: $0.content) },
            stream: true,
            converse_choice: choice
        )))
        let response = try await http.execute(request, timeout: requestTimeout)
        guard response.status == .ok else { throw AgentError.http(status: response.status.code) }
        let type = response.headers.first(name: "content-type")?.lowercased().split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var spoken = false
        func deliver(_ text: String) async throws {
            if !spoken { spoken = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !text.isEmpty { try await onText(text) }
        }
        // The current event's `event:` field; a blank line ends the event.
        var field = ""
        /// Handles one line; false at `[DONE]`.
        func handle(_ raw: ArraySlice<UInt8>) async throws -> Bool {
            guard raw.count <= Self.maxLineBytes else { throw AgentError.badResponse("line too long") }
            var line = raw
            if line.last == 13 { line.removeLast() }
            if line.isEmpty { field = ""; return true }
            if line.starts(with: "event:".utf8) {
                field = String(decoding: line.dropFirst(6), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                return true
            }
            // A status is never a chat chunk: it adds no text and is not checked for errors.
            if field == "converse.status" {
                guard line.starts(with: "data:".utf8) else { return true }
                if statuses, let text = Self.status(line.dropFirst(5)) {
                    try await onStatus(text)
                } else {
                    logger.info("Agent status dropped", metadata: ["bytes": "\(line.count - 5)"])
                }
                return true
            }
            guard let text = try Self.event(line) else { return false }
            try await deliver(text)
            return true
        }
        if type == "text/event-stream" {
            var pending: [UInt8] = []
            body: for try await part in response.body {
                pending += part.readableBytesView
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline]
                    pending.removeSubrange(...newline)
                    guard try await handle(line) else { break body }
                }
                guard pending.count <= Self.maxLineBytes else { throw AgentError.badResponse("line too long") }
            }
            _ = try await handle(pending[...])
        } else {
            let body: ByteBuffer
            do { body = try await response.body.collect(upTo: Self.maxBodyBytes) }
            catch is NIOTooManyBytesError { throw AgentError.badResponse("reply too large") }
            let object = try? JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any]
            guard let choices = object?["choices"] as? [[String: Any]] else { throw AgentError.badResponse("not a chat completion") }
            let message = choices.first?["message"] as? [String: Any]
            try await deliver((message?["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        }
        guard spoken else { throw AgentError.badResponse("empty reply") }
    }

    /// A `converse.status` event's text: 1 to 80 Unicode scalars, not blank; nil otherwise.
    static func status(_ data: ArraySlice<UInt8>) -> String? {
        struct Status: Decodable { let text: String }
        guard let text = try? JSONDecoder().decode(Status.self, from: Data(data)).text,
              (1...80).contains(text.unicodeScalars.count),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// One server-sent event line: the delta's text, "" when it carries none, nil at `[DONE]`.
    private static func event(_ raw: ArraySlice<UInt8>) throws -> String? {
        guard raw.count <= maxLineBytes else { throw AgentError.badResponse("line too long") }
        var line = raw
        if line.last == 13 { line.removeLast() }
        let prefix = Array("data:".utf8)
        guard line.starts(with: prefix) else { return "" }  // Comments, other fields, blank lines.
        line.removeFirst(prefix.count)
        if line.first == 32 { line.removeFirst() }
        if line.isEmpty { return "" }
        if line.elementsEqual("[DONE]".utf8) { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
            throw AgentError.badResponse("not a chat completion chunk")
        }
        if let error = object["error"], !(error is NSNull) { throw AgentError.badResponse("error event") }
        let delta = (object["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]
        return delta?["content"] as? String ?? ""
    }
}

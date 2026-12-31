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
}

extension Agent {
    /// An agent that cannot stream passes its whole reply at once.
    func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws {
        try await onText(reply(to: history))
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

    private struct Request: Encodable {
        struct Message: Encodable { var role: String; var content: String }
        var model: String
        var messages: [Message]
        var stream: Bool
    }

    func reply(to history: [ChatMessage]) async throws -> String {
        var text = ""
        try await reply(to: history) { text += $0 }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws {
        let messages = [ChatMessage(role: .system, content: AgentConfig.systemPrompt)] + history
        var request = HTTPClientRequest(url: config.baseURL + "/chat/completions")
        request.method = .POST
        request.headers.add(name: "content-type", value: "application/json")
        if let key = config.apiKey { request.headers.add(name: "authorization", value: "Bearer \(key)") }
        request.body = .bytes(try JSONEncoder().encode(Request(
            model: config.model,
            messages: messages.map { .init(role: $0.role.rawValue, content: $0.content) },
            stream: true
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
        if type == "text/event-stream" {
            var pending: [UInt8] = []
            body: for try await part in response.body {
                pending += part.readableBytesView
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline]
                    pending.removeSubrange(...newline)
                    guard let text = try Self.event(line) else { break body }
                    try await deliver(text)
                }
                guard pending.count <= Self.maxLineBytes else { throw AgentError.badResponse("line too long") }
            }
            if let text = try Self.event(pending[...]) { try await deliver(text) }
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

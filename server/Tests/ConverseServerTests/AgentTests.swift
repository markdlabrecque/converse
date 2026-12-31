import XCTest
import Vapor
@testable import ConverseServer

final class AgentTests: XCTestCase {
    func testConfigFromEnvironment() throws {
        XCTAssertThrowsError(try AgentConfig(environment: [:]))
        XCTAssertThrowsError(try AgentConfig(environment: ["CONVERSE_AGENT_BASE_URL": "http://x/v1"]))
        XCTAssertThrowsError(try AgentConfig(environment: ["CONVERSE_AGENT_BASE_URL": "ftp://x", "CONVERSE_AGENT_MODEL": "m"]))
        let config = try AgentConfig(environment: [
            "CONVERSE_AGENT_BASE_URL": "http://localhost:11434/v1/", "CONVERSE_AGENT_MODEL": "m", "CONVERSE_AGENT_API_KEY": " ",
        ])
        XCTAssertEqual(config.baseURL, "http://localhost:11434/v1")
        XCTAssertNil(config.apiKey)
    }

    func testRequestShapeAndNonStreamingReply() async throws {
        let stub = Stub()
        try await withStub(stub, body: #"{"choices":[{"message":{"content":" Hi there. "}}]}"#) { agent in
            let reply = try await agent.reply(to: [
                ChatMessage(role: .user, content: "a"), ChatMessage(role: .assistant, content: "b"),
                ChatMessage(role: .user, content: "c"),
            ])
            XCTAssertEqual(reply, "Hi there.")
        }
        XCTAssertEqual(stub.path, "/v1/chat/completions")
        XCTAssertEqual(stub.auth, "Bearer secret")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stub.body.utf8)) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "test-model")
        XCTAssertEqual(object["stream"] as? Bool, true)
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user", "assistant", "user"])
        XCTAssertEqual(messages.dropFirst().map { $0["content"] }, ["a", "b", "c"])
    }

    func testStreamedReplyPassesPiecesInOrder() async throws {
        // Hand-written to the OpenAI streaming format; not taken from a real endpoint.
        let body = [
            ": keep-alive comment",
            #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#, "",
            "event: message", "id: 1",
            #"data: {"choices":[{"delta":{"content":"Hel"}}]}"#, "",
            #"data: {"choices":[{"delta":{"content":null}}]}"#, "",
            #"data:{"choices":[{"delta":{"content":"lo 🌍"}}]}"#, "",
            #"data: {"choices":[{"delta":{"content":" there."}}]}"#, "",
            "data: [DONE]", "",
            #"data: {"choices":[{"delta":{"content":"after done"}}]}"#, "",
        ].joined(separator: "\r\n")
        // Seven-byte body parts split the emoji and the CR LF pairs.
        try await withStub(type: "text/event-stream", body: body, partBytes: 7) { agent in
            var pieces: [String] = []
            try await agent.reply(to: [ChatMessage(role: .user, content: "x")]) { pieces.append($0) }
            XCTAssertEqual(pieces, ["Hel", "lo 🌍", " there."])
        }
    }

    func testErrorsAreThrownNotSwallowed() async throws {
        let json: [(HTTPStatus, String)] = [(.internalServerError, "{}"), (.ok, #"{"choices":[]}"#), (.ok, "not json"),
                                            (.ok, #"{"choices":[{"message":{"content":"  "}}]}"#)]
        let events = [
            #"data: {"error":{"message":"overloaded"}}"# + "\n\n", "data: [DONE]\n\n", "", "data: nope\n\n",
            #"data: {"choices":[{"delta":{"content":" \n "}}]}"# + "\n\ndata: [DONE]\n\n",
            "data: " + String(repeating: "x", count: OpenAIChatAgent.maxLineBytes + 1),
        ]
        let cases = json.map { ($0.0, "application/json", $0.1) } + events.map { (HTTPStatus.ok, "text/event-stream", $0) }
        for (status, type, body) in cases {
            try await withStub(status: status, type: type, body: body) { agent in
                do {
                    _ = try await agent.reply(to: [ChatMessage(role: .user, content: "x")])
                    XCTFail("Expected an error for \(status) \(body.prefix(60))")
                } catch is AgentError {}
            }
        }
    }

    final class Stub: @unchecked Sendable { var path = "", auth = "", body = "" }

    private func withStub(
        _ stub: Stub = Stub(), status: HTTPStatus = .ok, type: String = "application/json", body: String,
        partBytes: Int? = nil, _ run: (OpenAIChatAgent) async throws -> Void
    ) async throws {
        try await withChatStub({ request in
            stub.path = request.url.path
            stub.auth = request.headers.first(name: .authorization) ?? ""
            stub.body = request.body.string ?? ""
            guard let partBytes else {
                return Response(status: status, headers: ["content-type": type], body: .init(string: body))
            }
            let bytes = Array(body.utf8)
            return Response(status: status, headers: ["content-type": type], body: .init(asyncStream: { writer in
                do {
                    for start in stride(from: 0, to: bytes.count, by: partBytes) {
                        try await writer.write(.buffer(ByteBuffer(bytes: bytes[start..<min(start + partBytes, bytes.count)])))
                    }
                    try await writer.write(.end)
                } catch {
                    // The agent may stop reading at [DONE] and close the request.
                    try? await writer.write(.error(error))
                }
            }))
        }, run)
    }
}

extension XCTestCase {
    /// Serves `handler` as a chat endpoint on its own local server and runs `body` with an
    /// agent pointed at it.
    func withChatStub(
        _ handler: @escaping @Sendable (Request) async throws -> Response,
        routes: (Application) -> Void = { _ in },
        _ body: (OpenAIChatAgent) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            app.post("v1", "chat", "completions", use: handler)
            routes(app)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let config = try AgentConfig(environment: [
                "CONVERSE_AGENT_BASE_URL": "http://127.0.0.1:\(port)/v1", "CONVERSE_AGENT_MODEL": "test-model",
                "CONVERSE_AGENT_API_KEY": "secret",
            ])
            try await body(OpenAIChatAgent(http: app.http.client.shared, config: config, requestTimeout: .seconds(120)))
            await app.server.shutdown()
            try await app.asyncShutdown()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
    }
}

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import Vapor
import XCTest
@testable import ConverseServer

final class StreamingReplyTests: XCTestCase {
    /// Sends `pieces` as its reply, waiting on `gate` after the first, then fails if asked to.
    private struct ScriptedAgent: Agent {
        var pieces: [String]
        var gate: AsyncStream<Void>?
        var fails = false

        func reply(to history: [ChatMessage]) async throws -> String { throw AgentError.badResponse("unused") }

        func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws {
            for (index, piece) in pieces.enumerated() {
                try await onText(piece)
                if index == 0, let gate { for await _ in gate { break } }
            }
            if fails { throw AgentError.http(status: 500) }
        }
    }

    private static let hi = #"{"type":"user.text","text":"hi"}"#

    func testSentenceOneAudioIsSentBeforeTheReplyHasFinished() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        try await withServer(agent: { _ in ScriptedAgent(pieces: ["One.\nTw", "o."], gate: gate) }) { wire in
            try await wire.send(Self.hi)
            let sentence = try await wire.next()
            XCTAssertEqual(sentence as NSDictionary, ["type": "agent.sentence", "index": 0, "text": "One."])
            let audio = try await wire.next()
            XCTAssertEqual(audio["type"] as? String, "agent.audio")
            XCTAssertEqual(audio["sentence"] as? Int, 0)
            // Only now may the agent finish its reply.
            open.yield()
            let second = try await wire.next()
            XCTAssertEqual(second as NSDictionary, ["type": "agent.sentence", "index": 1, "text": "Two."])
            let audio2 = try await wire.next()
            XCTAssertEqual(audio2["sentence"] as? Int, 1)
            let done = try await wire.next()
            XCTAssertEqual(done as NSDictionary, ["type": "agent.done", "sentences": 2, "chunks": 2])
        }
    }

    func testNonStreamingEndpointStillProducesASpokenReply() async throws {
        try await withChatStub({ _ in
            Response(status: .ok, headers: ["content-type": "application/json"],
                     body: .init(string: #"{"choices":[{"message":{"content":"Hi there. Bye now."}}]}"#))
        }) { agent in
            try await withServer(agent: { _ in agent }) { wire in
                try await wire.send(Self.hi)
                var frames: [[String: Any]] = []
                while frames.last?["type"] as? String != "agent.done" { frames.append(try await wire.next()) }
                XCTAssertEqual(frames.compactMap { $0["type"] as? String },
                               ["agent.sentence", "agent.audio", "agent.sentence", "agent.audio", "agent.done"])
                XCTAssertEqual(frames.compactMap { $0["text"] as? String }, ["Hi there.", "Bye now."])
                XCTAssertEqual(frames.last?["sentences"] as? Int, 2)
            }
        }
    }

    func testClosingTheTurnCancelsTheUpstreamRequest() async throws {
        for timesOut in [false, true] {
            try await withSSEFixture { port, closed in
                let history = try temporaryHistory()
                let config = try AgentConfig(environment: [
                    "CONVERSE_AGENT_BASE_URL": "http://127.0.0.1:\(port)/v1", "CONVERSE_AGENT_MODEL": "m",
                ])
                try await withServer(timeout: .seconds(timesOut ? 1 : 10), history: history, agent: { app in
                    OpenAIChatAgent(http: app.http.client.shared, config: config, requestTimeout: .seconds(120))
                }) { wire in
                    try await wire.send(Self.hi)
                    let sentence = try await wire.next()
                    XCTAssertEqual(sentence["text"] as? String, "One.")
                    let audio = try await wire.next()
                    XCTAssertEqual(audio["type"] as? String, "agent.audio")
                    // The upstream reply never ends: the client leaves, or the turn deadline passes.
                    if !timesOut { wire.close() }
                    await self.fulfillment(of: [closed], timeout: 5)
                    if timesOut {
                        let rest = await Self.types(wire)
                        XCTAssertEqual(rest, [], "The deadline closed the turn")
                        XCTAssertEqual(wire.closeCode, .policyViolation)
                    }
                }
                XCTAssertEqual(try history.load(phone: testPhone), [], "A turn cut short stores nothing")
            }
        }
    }

    func testAgentFailureAfterAudioSendsAgentFailed() async throws {
        try await withServer(agent: { _ in ScriptedAgent(pieces: ["One.\n", "Tw"], fails: true) }) { wire in
            try await wire.send(Self.hi)
            var types: [String] = []
            while types.last != "agent.failed" { types.append(try await wire.next()["type"] as? String ?? "?") }
            XCTAssertEqual(types, ["agent.sentence", "agent.audio", "agent.failed"])
            // The connection closes once the phone has said how much it heard.
            try await wire.heard(1)
            let rest = await Self.types(wire)
            XCTAssertEqual(rest, [])
            XCTAssertEqual(wire.closeCode, .unexpectedServerError)
        }
    }

    func testFailureOrEmptyReplyBeforeAudioClosesWithoutAgentFailed() async throws {
        let agents = [
            ScriptedAgent(pieces: [], fails: true),
            ScriptedAgent(pieces: ["One."], fails: true),  // Not yet a whole sentence.
            ScriptedAgent(pieces: [" ", "\n ", "\t"]),
        ]
        for agent in agents {
            try await withServer(agent: { _ in agent }) { wire in
                try await wire.send(Self.hi)
                let types = await Self.types(wire)
                XCTAssertEqual(types, [], "\(agent.pieces)")
                XCTAssertEqual(wire.closeCode, .unexpectedServerError)
            }
        }
    }

    func testSpokenTextIsCleanedWhileHistoryKeepsTheReplyAsWritten() async throws {
        let pieces = ["## Setup\nSee [the docs](https://exa", "mple.com) or https://example.org. Run `make`.\n",
                      "```sh\nmake all\n```\n| a | b |\n|---|", "---|\n- **Done**"]
        let history = try temporaryHistory()
        try await withServer(history: history, agent: { _ in ScriptedAgent(pieces: pieces) }) { wire in
            try await wire.send(Self.hi)
            var frames: [[String: Any]] = []
            while frames.last?["type"] as? String != "agent.done" { frames.append(try await wire.next()) }
            XCTAssertEqual(frames.filter { $0["type"] as? String == "agent.sentence" }.compactMap { $0["text"] as? String },
                           ["Setup", "See the docs or link.", "Run make.", "code omitted", "table omitted", "Done"])
            XCTAssertEqual(frames.last?["sentences"] as? Int, 6)
            try await wire.heard(6)
            _ = try await self.history(history, reaching: 2)
        }
        XCTAssertEqual(try history.load(phone: testPhone), [
            ChatMessage(role: .user, content: "hi"), ChatMessage(role: .assistant, content: pieces.joined()),
        ])
    }

    func testCodeOnlyReplyIsSpokenAsCodeOmittedAndStored() async throws {
        let reply = "```\nprint(1)\n```"
        let history = try temporaryHistory()
        try await withServer(history: history, agent: { _ in ScriptedAgent(pieces: [reply]) }) { wire in
            try await wire.send(Self.hi)
            let sentence = try await wire.next()
            XCTAssertEqual(sentence as NSDictionary, ["type": "agent.sentence", "index": 0, "text": "code omitted"])
            let audio = try await wire.next()
            XCTAssertEqual(audio["type"] as? String, "agent.audio")
            let done = try await wire.next()
            XCTAssertEqual(done as NSDictionary, ["type": "agent.done", "sentences": 1, "chunks": 1])
            try await wire.heard(1)
            _ = try await self.history(history, reaching: 2)
        }
        XCTAssertEqual(try history.load(phone: testPhone).last, ChatMessage(role: .assistant, content: reply))
    }

    // MARK: Helpers

    /// Every frame type until the connection closes.
    private static func types(_ wire: WireClient) async -> [String] {
        var types: [String] = []
        while let frame = try? await wire.next() { types.append(frame["type"] as? String ?? "?") }
        return types
    }

    private func withServer(
        timeout: TimeAmount = .seconds(10), history: HistoryStore? = nil,
        agent: (Application) throws -> any Agent, body: (WireClient) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            try configure(app, turnTimeout: timeout, synthesize: { _ in Data([1, 2]) }, agent: agent(app),
                          history: history ?? temporaryHistory())
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let wire = try await WireClient.connect(to: "ws://127.0.0.1:\(port)/conversation?phone=\(testPhone)")
            let watchdog = Task {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                wire.close()
            }
            defer { watchdog.cancel() }
            try await body(wire)
            wire.close()
            await app.server.shutdown()
            try await app.asyncShutdown()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
    }

    /// A chat endpoint that streams one sentence and then never ends its reply. `closed` is
    /// fulfilled when the request's connection closes.
    private func withSSEFixture(_ run: (Int, XCTestExpectation) async throws -> Void) async throws {
        let closed = expectation(description: "upstream request closed")
        closed.assertForOverFulfill = false
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                // Reads stay enabled so the client's close is seen while the response is unfinished.
                channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                    channel.pipeline.addHandler(SSEFixture(closed: closed))
                }
            }.bind(host: "127.0.0.1", port: 0).get()
        do {
            try await run(try XCTUnwrap(server.localAddress?.port), closed)
        } catch {
            try? await server.close().get()
            throw error
        }
        try await server.close().get()
    }

    private final class SSEFixture: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart
        let closed: XCTestExpectation
        init(closed: XCTestExpectation) { self.closed = closed }
        private var post = false, servedPost = false

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let part = unwrapInboundIn(data)
            if case .head(let head) = part { post = head.method == .POST }
            guard case .end = part else { return }
            // Like a plain chat endpoint, it has no Converse extension to discover.
            guard post else {
                let head = HTTPResponseHead(version: .http1_1, status: .notFound, headers: ["content-length": "0"])
                context.write(wrapOutboundOut(.head(head)), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                return
            }
            servedPost = true
            let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: ["content-type": "text/event-stream"])
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            let event = #"data: {"choices":[{"delta":{"content":"One.\n"}}]}"# + "\n\n"
            context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: event)))), promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            if servedPost { closed.fulfill() }
            context.fireChannelInactive()
        }
    }
}

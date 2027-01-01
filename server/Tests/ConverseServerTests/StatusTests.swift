import Foundation
import NIOCore
import NIOEmbedded
import Vapor
import XCTest
@testable import ConverseServer

/// Status lines from an agent with the Converse extension, and the turn deadlines.
final class StatusTests: XCTestCase {
    // MARK: Fake clock

    func testSilentWaitRestartsOnActivityAndTheMaximumClosesTheTurn() {
        let loop = EmbeddedEventLoop()
        var fired: [UInt64] = []
        let start = loop.now
        let deadline = TurnDeadline(eventLoop: loop, silent: .seconds(10), max: .seconds(25)) {
            fired.append((loop.now.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000)
        }
        deadline.start()
        loop.advanceTime(by: .seconds(9))
        XCTAssertEqual(fired, [])
        deadline.activity()
        loop.advanceTime(by: .seconds(9))
        XCTAssertEqual(fired, [], "18 s is quiet after activity at 9 s")
        loop.advanceTime(by: .seconds(1))
        XCTAssertEqual(fired, [19])

        fired = []
        let again = loop.now
        deadline.start()
        for _ in 0..<6 {
            loop.advanceTime(by: .seconds(5))
            deadline.activity()
        }
        XCTAssertEqual(fired.count, 1, "The maximum closes the turn despite activity")
        XCTAssertEqual(fired.first.map { $0 - (again.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000 }, 25, "Exactly 25 s after the start")

        fired = []
        deadline.start()
        loop.advanceTime(by: .seconds(5))
        deadline.stop()
        deadline.activity()
        loop.advanceTime(by: .seconds(60))
        XCTAssertEqual(fired, [], "A stopped deadline never fires")
    }

    // MARK: Agent

    /// Made up by hand to the OpenAI streaming format with `converse.status` events as planned
    /// in pi-voice-mode#2; not taken from a real endpoint and still needs checking against one.
    static let madeUpStatusStream = [
        "event: converse.status", #"data: {"text":"Reading the file"}"#, "",
        #"data: {"choices":[{"delta":{"content":"Done "}}]}"#, "",
        "event: converse.status", #"data: {"text":"\#(String(repeating: "x", count: 81))"}"#, "",
        "event: converse.status", #"data: {"text":"  "}"#, "",
        "event: converse.status", #"data: {"error":{"message":"not a chunk"}}"#, "",
        "event: converse.status", #"data: {"text":"Running tests"}"#, "",
        #"data: {"choices":[{"delta":{"content":"now."}}]}"#, "",
        "data: [DONE]", "",
    ].joined(separator: "\n")

    func testAgentPassesValidStatusesAndKeepsTheTextUnchanged() async throws {
        for statuses in [true, false] {
            try await withChatStub({ _ in
                Response(status: .ok, headers: ["content-type": "text/event-stream"], body: .init(string: Self.madeUpStatusStream))
            }, routes: { $0.get("v1", "converse") { _ in #"{"version":1}"# } }) { agent in
                let found = await agent.discover()
                XCTAssertTrue(found)
                var pieces: [String] = [], lines: [String] = []
                try await agent.reply(to: [ChatMessage(role: .user, content: "x")], statuses: statuses,
                                      onText: { pieces.append($0) }, onStatus: { lines.append($0) })
                XCTAssertEqual(pieces, ["Done ", "now."])
                XCTAssertEqual(lines, statuses ? ["Reading the file", "Running tests"] : [])
            }
        }
    }

    func testDiscoveryIsFalseUnlessTheEndpointAnswersVersionOne() async throws {
        let answers: [(HTTPStatus, String)] = [(.notFound, "{}"), (.internalServerError, "{}"), (.ok, #"{"version":2}"#),
                                               (.ok, "nope")]
        for (status, body) in answers {
            try await withChatStub({ _ in Response(status: .ok) }, routes: { app in
                app.get("v1", "converse") { request in
                    XCTAssertEqual(request.headers.first(name: .authorization), "Bearer secret")
                    return Response(status: status, body: .init(string: body))
                }
            }) { agent in
                let found = await agent.discover()
                XCTAssertFalse(found, "\(status) \(body)")
            }
        }
        try await withChatStub({ _ in Response(status: .ok) }) { agent in
            let found = await agent.discover()
            XCTAssertFalse(found, "No route")
        }
    }

    // MARK: End to end

    /// Discovers the extension; sends `count` statuses `gap` apart, then its reply.
    private struct StatusAgent: Agent {
        var count = 2
        var gap: UInt64 = 0
        func reply(to history: [ChatMessage]) async throws -> String { throw AgentError.badResponse("unused") }
        func discover() async -> Bool { true }
        func reply(to history: [ChatMessage], statuses: Bool, onText: (String) async throws -> Void,
                   onStatus: (String) async throws -> Void) async throws {
            XCTAssertTrue(statuses)
            for index in 0..<count {
                try await onStatus("Step \(index)")
                if gap > 0 { try await Task.sleep(nanoseconds: gap) }
            }
            try await onText("All done.")
        }
    }

    private static let hi = #"{"type":"user.text","text":"hi"}"#

    func testStatusesReachTheAppBeforeTheReply() async throws {
        try await withServer(agent: { _ in StatusAgent() }) { wire in
            try await wire.send(Self.hi)
            let frames = try await Self.frames(wire)
            XCTAssertEqual(frames.map { $0["type"] as? String },
                           ["agent.status", "agent.status", "agent.sentence", "agent.audio", "agent.done"])
            XCTAssertEqual(frames[0] as NSDictionary, ["type": "agent.status", "text": "Step 0"])
        }
    }

    func testStatusesKeepTheTurnOpenUntilTheMaximum() async throws {
        // The hosted macOS runner stretches short sleeps by hundreds of milliseconds, so the silent
        // wait is far longer than a gap, and still shorter than the 2 s the statuses take together.
        let agent = StatusAgent(count: 10, gap: 200_000_000)
        try await withServer(silent: .milliseconds(1500), max: .seconds(15), agent: { _ in agent }) { wire in
            try await wire.send(Self.hi)
            let frames = try await Self.frames(wire)
            XCTAssertEqual(frames.last?["type"] as? String, "agent.done", "Not closed before its reply")
        }
        try await withServer(silent: .milliseconds(1500), max: .milliseconds(1700), agent: { _ in agent }) { wire in
            try await wire.send(Self.hi)
            var types: [String] = []
            while let frame = try? await wire.next() { types.append(frame["type"] as? String ?? "?") }
            XCTAssertFalse(types.contains("agent.sentence"))
            XCTAssertEqual(wire.closeCode, .policyViolation)
        }
    }

    func testPlainEndpointForwardsNoStatuses() async throws {
        try await withChatStub({ _ in
            Response(status: .ok, headers: ["content-type": "text/event-stream"], body: .init(string: Self.madeUpStatusStream))
        }) { agent in
            try await withServer(agent: { _ in agent }) { wire in
                try await wire.send(Self.hi)
                let frames = try await Self.frames(wire)
                XCTAssertEqual(frames.map { $0["type"] as? String }, ["agent.sentence", "agent.audio", "agent.done"])
                XCTAssertEqual(frames[0]["text"] as? String, "Done now.")
            }
        }
    }

    // MARK: Helpers

    private static func frames(_ wire: WireClient) async throws -> [[String: Any]] {
        var frames: [[String: Any]] = []
        while frames.last?["type"] as? String != "agent.done" { frames.append(try await wire.next()) }
        return frames
    }

    private func withServer(
        silent: TimeAmount = .seconds(10), max: TimeAmount? = nil,
        agent: (Application) throws -> any Agent, body: (WireClient) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            try configure(app, turnTimeout: silent, turnMax: max, synthesize: { _ in Data([1, 2]) }, agent: agent(app),
                          history: temporaryHistory())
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
}

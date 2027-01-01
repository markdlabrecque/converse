import Foundation
import NIOCore
import NIOWebSocket
import Vapor
import XCTest
@testable import ConverseServer

/// History keeps only the part of a reply the phone reports having heard (`user.heard`).
final class HeardTests: XCTestCase {
    /// Replies with `pieces`. A user text of "wait" sends "One.\n" and then waits until the turn
    /// is cancelled, fulfilling `cancelled`. `fails` throws after the pieces.
    private struct ScriptedAgent: Agent {
        var pieces = ["One. Two. ", "Three. Four."]
        var fails = false
        var cancelled: XCTestExpectation?

        func reply(to history: [ChatMessage]) async throws -> String { throw AgentError.badResponse("unused") }

        func reply(to history: [ChatMessage], onText: (String) async throws -> Void) async throws {
            if history.last?.content == "wait" {
                // The phone can report before `onText` returns, so the cancellation can surface from either call.
                do {
                    try await onText("One.\n")
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch { cancelled?.fulfill(); throw error }
            }
            for piece in pieces { try await onText(piece) }
            if fails { throw AgentError.http(status: 500) }
        }
    }

    private static func text(_ text: String) -> String { #"{"type":"user.text","text":"\#(text)"}"# }

    private static let turn = [ChatMessage(role: .user, content: "hi")]

    func testAllSentencesHeardStoresTheOriginalReply() async throws {
        let history = try temporaryHistory()
        try await withServer(history: history, agent: ScriptedAgent()) { wire, _ in
            let done = try await self.reply(wire)
            XCTAssertEqual(done["sentences"] as? Int, 4)
            try await wire.heard(4)
            let stored = try await self.history(history, reaching: 2)
            XCTAssertEqual(stored, Self.turn + [ChatMessage(role: .assistant, content: "One. Two. Three. Four.")])
            // The next turn is accepted.
            try await wire.send(Self.text("again"))
            let next = try await wire.next()
            XCTAssertEqual(next["type"] as? String, "agent.sentence")
        }
    }

    func testTwoOfFourHeardStoresThoseSentencesAsSpoken() async throws {
        let history = try temporaryHistory()
        let agent = ScriptedAgent(pieces: ["Run `make`. Two. ", "Three. Four."])
        try await withServer(history: history, agent: agent) { wire, _ in
            let done = try await self.reply(wire)
            XCTAssertEqual(done["sentences"] as? Int, 4)
            try await wire.heard(2)
            let stored = try await self.history(history, reaching: 2)
            XCTAssertEqual(stored, Self.turn + [ChatMessage(role: .assistant, content: "Run make. Two. [cut off]")])
        }
    }

    func testNothingHeardStoresTheUserTextAndCutOff() async throws {
        let history = try temporaryHistory()
        try await withServer(history: history, agent: ScriptedAgent()) { wire, _ in
            _ = try await self.reply(wire)
            try await wire.heard(0)
            let stored = try await self.history(history, reaching: 2)
            XCTAssertEqual(stored, Self.turn + [ChatMessage(role: .assistant, content: "[cut off]")])
        }
    }

    func testAgentFailureMidReplyStoresTheHeardSentencesThenCloses() async throws {
        let history = try temporaryHistory()
        try await withServer(history: history, agent: ScriptedAgent(pieces: ["One.\n", "Tw"], fails: true)) { wire, _ in
            try await wire.send(Self.text("hi"))
            var types: [String] = []
            while types.last != "agent.failed" { types.append(try await wire.next()["type"] as? String ?? "?") }
            XCTAssertEqual(types, ["agent.sentence", "agent.audio", "agent.failed"])
            try await wire.heard(1)
            let rest = try? await wire.next()
            XCTAssertNil(rest)
            XCTAssertEqual(wire.closeCode, .unexpectedServerError)
        }
        XCTAssertEqual(try history.load(phone: testPhone), Self.turn + [ChatMessage(role: .assistant, content: "One. [cut off]")])
    }

    func testHeardWhileGeneratingCancelsTheAgentAndStores() async throws {
        let history = try temporaryHistory()
        let cancelled = expectation(description: "agent request cancelled")
        try await withServer(history: history, agent: ScriptedAgent(cancelled: cancelled)) { wire, _ in
            try await wire.send(Self.text("wait"))
            let sentence = try await wire.next()
            XCTAssertEqual(sentence["text"] as? String, "One.")
            let audio = try await wire.next()
            XCTAssertEqual(audio["type"] as? String, "agent.audio")
            try await wire.heard(1)
            let answer = try await wire.next()
            XCTAssertEqual(answer as NSDictionary, ["type": "agent.cancelled"])
            await self.fulfillment(of: [cancelled], timeout: 3)
            XCTAssertEqual(try history.load(phone: testPhone), [
                ChatMessage(role: .user, content: "wait"), ChatMessage(role: .assistant, content: "One. [cut off]"),
            ])
            // The next turn works.
            let done = try await self.reply(wire)
            XCTAssertEqual(done["sentences"] as? Int, 4)
        }
    }

    func testLostOrReplacedConnectionBeforeHeardStoresNothing() async throws {
        let history = try temporaryHistory()
        try await withServer(history: history, agent: ScriptedAgent()) { wire, _ in
            _ = try await self.reply(wire)
            wire.close()
        }
        try await withServer(history: history, agent: ScriptedAgent()) { first, url in
            _ = try await self.reply(first)
            let second = try await WireClient.connect(to: url)
            try? await first.heard(4)
            let rest = try? await first.next()
            XCTAssertNil(rest, "The older connection closes")
            XCTAssertEqual(first.closeCode, .normalClosure)
            _ = second
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(try history.load(phone: testPhone), [])
    }

    func testOutOfTurnHeardReportsCloseWithPolicyViolation() async throws {
        // A count above the sentences sent, user.text before the heard report, heard while idle.
        let cases: [(reply: Bool, frame: String)] = [(true, heardFrame(5)), (true, Self.text("next")), (false, heardFrame(0))]
        for (reply, frame) in cases {
            let history = try temporaryHistory()
            try await withServer(history: history, agent: ScriptedAgent()) { wire, _ in
                if reply { _ = try await self.reply(wire) }
                try await wire.send(frame)
                let rest = try? await wire.next()
                XCTAssertNil(rest, frame)
                XCTAssertEqual(wire.closeCode, .policyViolation, frame)
            }
            XCTAssertEqual(try history.load(phone: testPhone), [], frame)
        }
    }

    /// The phone's report can reach the server before the `agent.failed` write has completed.
    func testReportCrossingAgentFailedStoresAndClosesWithoutCancelled() async throws {
        let history = try temporaryHistory()
        let app = try await Application.make(.testing)
        app.get("conversation") { _ -> Response in
            let response = Response(status: .switchingProtocols)
            response.upgrader = ConversationUpgrader { socket in
                var conversation: Conversation?
                conversation = Conversation(
                    socket: socket, timeout: .seconds(10), agent: ScriptedAgent(pieces: ["One.\n", "Tw"], fails: true),
                    phone: testPhone, history: history, synthesize: SpeechAudio.stream(wrapping: { _ in Data([1, 2]) }),
                    sendFrame: { frame in
                        let promise = socket.eventLoop.makePromise(of: Void.self)
                        socket.send(frame, promise: promise)
                        if frame.contains("agent.failed") { conversation?.receive(heardFrame(1)) }
                        return promise.futureResult
                    })
                socket.onClose.whenComplete { _ in conversation = nil }
            }
            return response
        }
        do {
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let wire = try await WireClient.connect(to: "ws://127.0.0.1:\(port)/conversation?phone=\(testPhone)")
            try await wire.send(Self.text("hi"))
            for type in ["agent.sentence", "agent.audio", "agent.failed"] {
                let frame = try await wire.next()
                XCTAssertEqual(frame["type"] as? String, type)
            }
            let rest = try? await wire.next()
            XCTAssertNil(rest)
            XCTAssertEqual(wire.closeCode, .unexpectedServerError)
            XCTAssertEqual(try history.load(phone: testPhone),
                           [ChatMessage(role: .user, content: "hi"), ChatMessage(role: .assistant, content: "One. [cut off]")])
            wire.close()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    func testHeardFrameValidation() throws {
        XCTAssertEqual(try ConversationProtocol.heard(from: #"{"type":"user.heard","sentences":3}"#), 3)
        XCTAssertEqual(try ConversationProtocol.heard(from: #"{"sentences":0,"type":"user.heard"}"#), 0)
        let invalid = [
            "", "[]", "{}", #"{"type":"user.heard"}"#, #"{"type":"user.heard","sentences":-1}"#,
            #"{"type":"user.heard","sentences":true}"#, #"{"type":"user.heard","sentences":1.5}"#,
            #"{"type":"user.heard","sentences":"1"}"#, #"{"type":"user.heard","sentences":1,"x":1}"#,
            #"{"type":"user.text","sentences":1}"#,
            #"{"type":"user.heard","sentences":1,"pad":""#
                + String(repeating: " ", count: ConversationProtocol.maxFrameBytes) + #""}"#,
        ]
        for frame in invalid {
            XCTAssertThrowsError(try ConversationProtocol.heard(from: frame), String(frame.prefix(60)))
        }
    }

    func testStoredReply() {
        let spoken = ["One.", "Two.", "Three.", "Four."]
        let reply = "**One.** Two. Three. Four."
        XCTAssertEqual(ConversationProtocol.storedReply(reply: reply, spoken: spoken, heard: 4, complete: true), reply)
        XCTAssertEqual(ConversationProtocol.storedReply(reply: reply, spoken: spoken, heard: 4, complete: false),
                       "One. Two. Three. Four. [cut off]")
        XCTAssertEqual(ConversationProtocol.storedReply(reply: reply, spoken: spoken, heard: 2, complete: true),
                       "One. Two. [cut off]")
        XCTAssertEqual(ConversationProtocol.storedReply(reply: reply, spoken: spoken, heard: 0, complete: true), "[cut off]")
    }

    // MARK: Helpers

    /// Sends "hi" and reads the whole reply; returns `agent.done`.
    private func reply(_ wire: WireClient) async throws -> [String: Any] {
        try await wire.send(Self.text("hi"))
        var frame = try await wire.next()
        while frame["type"] as? String != "agent.done" { frame = try await wire.next() }
        return frame
    }

    private func withServer(
        history: HistoryStore, agent: any Agent, body: (WireClient, String) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            try configure(app, turnTimeout: .seconds(10), synthesize: { _ in Data([1, 2]) }, agent: agent, history: history)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let url = "ws://127.0.0.1:\(port)/conversation?phone=\(testPhone)"
            let wire = try await WireClient.connect(to: url)
            let watchdog = Task {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                wire.close()
            }
            defer { watchdog.cancel() }
            try await body(wire, url)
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

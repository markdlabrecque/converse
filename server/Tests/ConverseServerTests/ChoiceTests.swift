import Foundation
import NIOCore
import Vapor
import XCTest
@testable import ConverseServer

/// The start-screen choice list and `converse_choice`. The adapter bodies here are made up by
/// hand from protocol/README.md, not taken from a real adapter, and still need checking against
/// the one from markdlabrecque/pi-voice-mode#4.
final class ChoiceTests: XCTestCase {
    static let madeUpChoices = #"{"choices":[{"id":"c1","label":"Converse"},{"id":"c2","label":"Pi voice mode"}],"omitted":3}"#
    static let reply = #"{"choices":[{"message":{"content":"Okay."}}]}"#

    private final class Bodies: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [[String: Any]] = []
        func add(_ body: String?) {
            let object = body.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            lock.withLock { list.append(object) }
        }
        var all: [[String: Any]] { lock.withLock { list } }
    }

    private func chat(_ bodies: Bodies) -> @Sendable (Request) async throws -> Response {
        { request in
            bodies.add(request.body.string)
            return Response(status: .ok, headers: ["content-type": "application/json"], body: .init(string: Self.reply))
        }
    }

    private static let discovery: (Application) -> Void = { $0.get("v1", "converse") { _ in #"{"version":1}"# } }

    func testReplySendsConverseChoiceOnlyWhenSet() async throws {
        let bodies = Bodies()
        try await withChatStub(chat(bodies)) { agent in
            try await agent.reply(to: [ChatMessage(role: .user, content: "x")], statuses: true, choice: "c2",
                                  onText: { _ in }, onStatus: { _ in })
            try await agent.reply(to: [ChatMessage(role: .user, content: "x")], statuses: true, choice: nil,
                                  onText: { _ in }, onStatus: { _ in })
        }
        XCTAssertEqual(bodies.all.count, 2)
        XCTAssertEqual(bodies.all.first?["converse_choice"] as? String, "c2")
        XCTAssertNil(bodies.all.last?["converse_choice"], "Left out when nil")
    }

    func testConversationChoiceReachesTheChatRequest() async throws {
        let cases: [(query: String, discovery: Bool, expected: String?)] = [
            ("&choice=c2", true, "c2"),
            ("&choice=c2", false, nil),  // A plain endpoint never sees the field.
            ("&choice=c%202", true, nil),  // Invalid: dropped, the connection still starts.
            ("", true, nil),
        ]
        for item in cases {
            let bodies = Bodies()
            try await withChatStub(chat(bodies), routes: item.discovery ? Self.discovery : { _ in }) { agent in
                try await withServer(agent: agent) { _, port in
                    let wire = try await WireClient.connect(to: "ws://127.0.0.1:\(port)/conversation?phone=\(testPhone)\(item.query)")
                    defer { wire.close() }
                    try await wire.send(#"{"type":"user.text","text":"hi"}"#)
                    while try await wire.next()["type"] as? String != "agent.done" {}
                    try await wire.heard(1)
                    try await wire.send(#"{"type":"user.text","text":"again"}"#)
                    while try await wire.next()["type"] as? String != "agent.done" {}
                    try await wire.heard(1)
                }
            }
            XCTAssertEqual(bodies.all.count, 2, item.query)
            for body in bodies.all {
                XCTAssertEqual(body["converse_choice"] as? String, item.expected, "\(item)")
            }
        }
    }

    func testAgentChoicesAreCheckedAgainstTheProtocol() async throws {
        let list = AgentChoices(choices: [.init(id: "c1", label: "Converse"), .init(id: "c2", label: "Pi voice mode")], omitted: 3)
        let found = try await choices(status: .ok, body: Self.madeUpChoices)
        XCTAssertEqual(found, list)
        let thirteen = (1...13).map { #"{"id":"c\#($0)","label":"Option \#($0)"}"# }.joined(separator: ",")
        let bad: [(HTTPStatus, String)] = [
            (.notFound, "{}"), (.internalServerError, Self.madeUpChoices),
            (.ok, #"{"choices":[\#(thirteen)],"omitted":0}"#),
            (.ok, #"{"choices":[{"id":"a","label":"\#(String(repeating: "L", count: 41))"}],"omitted":0}"#),
            (.ok, #"{"choices":[{"id":"a b","label":"Yes"}],"omitted":0}"#),
            (.ok, #"{"choices":[{"id":"a","label":"  "}],"omitted":0}"#),
            (.ok, #"{"choices":[{"id":"c1","label":"Option 1"}],"omitted":-1}"#),
            (.ok, #"{"choices":[{"id":"c1","label":"Option 1"}]}"#),
        ]
        for (status, body) in bad {
            let found = try await choices(status: status, body: body)
            XCTAssertNil(found, "\(status) \(body.prefix(60))")
        }
        let plain = try await choices(status: .ok, body: Self.madeUpChoices, discovery: false)
        XCTAssertNil(plain, "A plain endpoint offers no choices")
    }

    func testChoicesRoutePassesTheListOn() async throws {
        struct ListAgent: Agent {
            let list: AgentChoices?
            func reply(to history: [ChatMessage]) async throws -> String { "" }
            func choices() async -> AgentChoices? { list }
        }
        let list = AgentChoices(choices: [.init(id: "c1", label: "Converse")], omitted: 2)
        for (agent, expected) in [(ListAgent(list: list), list), (ListAgent(list: nil), AgentChoices.empty)] {
            try await withServer(agent: agent) { app, port in
                let response = try await app.client.get("http://127.0.0.1:\(port)/v1/choices")
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.headers.contentType, .json)
                XCTAssertEqual(try response.content.decode(AgentChoices.self), expected)
            }
        }
    }

    // MARK: Helpers

    private func choices(status: HTTPStatus, body: String, discovery: Bool = true) async throws -> AgentChoices? {
        var found: AgentChoices?
        try await withChatStub({ _ in Response(status: .ok) }, routes: { app in
            if discovery { Self.discovery(app) }
            app.get("v1", "converse", "choices") { request in
                XCTAssertEqual(request.headers.first(name: .authorization), "Bearer secret")
                return Response(status: status, body: .init(string: body))
            }
        }) { agent in found = await agent.choices() }
        return found
    }

    private func withServer(agent: any Agent, body: (Application, Int) async throws -> Void) async throws {
        let app = try await Application.make(.testing)
        do {
            try configure(app, synthesize: { _ in Data([1, 2]) }, agent: agent, history: temporaryHistory())
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            try await body(app, try XCTUnwrap(app.http.server.shared.localAddress?.port))
            await app.server.shutdown()
            try await app.asyncShutdown()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
    }
}
